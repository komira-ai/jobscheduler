# =============================================================================
# sizes_stored.mojo: the learned sizes a server keeps in its store, so that a
# start changes nothing about how jobs are booked (`docs/design/sizing.md`,
# "Where the history lives"): what a server holds of its rows and what changed
# since its last write (`Stored`), the write it takes (`Taken`), what a start
# loaded (`LoadedSizes`), the names of the rows, and what the rows hold read page
# by page (`Rows`).
#
# A row is named by its kind, `s` for a summary, `b` for the lower bounds beside
# it (a key whose recent runs were cancelled or lost after their memory was
# measured, `encode_bounds`; written with the summary, and deleted once it has
# none), `c` for a class's profiles, `m` for what its memory checks measured, `t`
# for what its memory runs held span by span after 128 s and `r` for the series
# its CPU runs and its memory runs recorded, and the hex of its key's stored form
# (`Key.encode`). A `b` row is given to its key's summary once every row is read;
# one whose key has no summary, or that does not decode, is left out and deleted
# by the next write. A row that does not decode is left out of the history (its
# key is cold) and deleted by the next write, and so is a memory checks, spans or
# series row of a class with no row. A
# class with no memory checks row starts its memory checks' windows empty, and one
# with no spans row reads each of its memory runs at its peak after 128 s in
# every span it reached, until its runs are learned again. A class with no `r`
# row, or whose row holds fewer runs than its profiles keep, has the missing
# series converted from its profiles when the rows are loaded (`settle_curves`).
# The functions that write and load them are in `sizes_stored_on`.
#
# The port of crates/js-sched-placer/src/sizes_stored.rs: the types, the row
# names and `Rows`.
#
# Differences from Rust:
# - `impl JobSizes` and `impl SchedPlacer` are free functions of
#   `sizes_stored_on` (a Mojo module cannot add methods to a struct of another).
#   `JobSizes::sizing`, `take_write`, `written`, `unwritten`, `all_changed`,
#   `heard`, `hold`, `changed_rows`, `load_sizes`, `read_rows` and `write_sizes`
#   are there.
# - A `BTreeSet<Key>` and a `BTreeSet<String>` are sorted lists kept with
#   `set_insert`; a `BTreeMap<Key, _>` is a `js_sched.ordered.OrderedMap`; the
#   `live` map is the `js_jobs._ordered.OrderedMap` of `SizesHead.live`.
# - The row kinds are one-letter `String` constants, and `parse_name` answers
#   the kind as a `String`.
# - `Rows::take` and `Rows::settle` are methods; `Rows` is `Movable` only (it
#   holds `Summaries`).
# - The one-line `Default` of `Rows` and `Stored` is `__init__`.
# =============================================================================

from js_jobs import Booked
from js_jobs._ordered import OrderedMap as JobsMap
from js_jobs.store.sizes import SizesWrite
from js_sched.ordered import OrderedMap, set_insert
from js_sizing import (
    Key,
    StoredClass,
    StoredMemoryChecks,
    StoredRunCurves,
    StoredTailSpans,
    Summaries,
)
from js_state import StoreTime, Version
from js_types import JobId

from .sizes_class import ClassProfile
from .sizes_profile import Profiles
from .sizes_profile_curves import settle_curves

# How many times a start reads the head again when another server wrote it
# between the read and the start's take-over (a server writes once a pass, so
# twice is already rare); past it, the start loads what the head holds then and
# writes nothing.
comptime TAKE_TRIES: Int = 8

# The first letter of a summary's row name.
comptime SUMMARY: String = "s"

# The first letter of the row name of a summary's lower bounds.
comptime BOUNDS: String = "b"

# The first letter of a class's row name.
comptime CLASS: String = "c"

# The first letter of the row name of what a class's memory checks measured.
comptime MEMORY_CHECKS: String = "m"

# The first letter of the row name of what a class's memory runs held span by
# span after 128 s.
comptime TAIL_SPANS: String = "t"

# The first letter of the row name of the series a class's CPU runs and memory
# runs recorded.
comptime RUN_CURVES: String = "r"


@fieldwise_init
struct Writer(Copyable, Movable):
    """A server that writes its sizes."""

    # When it started, on the store's clock.
    var started: StoreTime
    # The version of the head it last wrote or read; `None` while the store
    # holds none.
    var after: Optional[Version]


struct Stored(Copyable, Movable):
    """What the store holds of the learned sizes, as far as this server wrote or
    read it, and what changed since its last write."""

    # The server's start and the version of the head it last wrote or read:
    # `Some` while it writes; `None` for sizes no server set up to write, and
    # once another server took them over.
    var writer: Optional[Writer]
    # The keys whose summary has a row.
    var summaries: List[Key]
    # The keys whose summary's lower bounds have a row.
    var bounds: List[Key]
    # The keys whose class has a row of its profiles.
    var classes: List[Key]
    # The keys whose class has a row of what its memory checks measured.
    var memory: List[Key]
    # The keys whose class has a row of what its memory runs held span by span.
    var spans: List[Key]
    # The keys whose class has a row of the series its runs recorded.
    var curves: List[Key]
    # The keys whose summary changed since the last write.
    var changed_summaries: List[Key]
    # The keys whose class's profiles changed since the last write.
    var changed_classes: List[Key]
    # The keys whose series a load made from their profiles, which the next
    # write stores in their `r` rows alone: the class's other rows are as they
    # were read.
    var changed_curves: List[Key]
    # The rows a load read that did not decode, deleted by the next write.
    var unread: List[String]
    # The live allocations the last write named; `None` before the first.
    var live: Optional[JobsMap[JobId, Booked]]

    def __init__(out self):
        """Nothing written, read or changed."""
        self.writer = Optional[Writer]()
        self.summaries = List[Key]()
        self.bounds = List[Key]()
        self.classes = List[Key]()
        self.memory = List[Key]()
        self.spans = List[Key]()
        self.curves = List[Key]()
        self.changed_summaries = List[Key]()
        self.changed_classes = List[Key]()
        self.changed_curves = List[Key]()
        self.unread = List[String]()
        self.live = Optional[JobsMap[JobId, Booked]]()

    def summary_changed(mut self, key: Key):
        """Counts the summary of `key` changed, while this server writes."""
        if self.writer:
            _ = set_insert(self.changed_summaries, key.copy())

    def class_changed(mut self, key: Key):
        """Counts the profiles of the class `key` changed, while this server
        writes."""
        if self.writer:
            _ = set_insert(self.changed_classes, key.copy())


struct Taken(Copyable, Movable):
    """A write of the sizes taken (`take_write`), with what it wrote, to be
    counted written or changed again."""

    # When the writing server started.
    var started: StoreTime
    # The rows and the head to write.
    var write: SizesWrite
    # The keys whose summary rows the write names.
    var summaries: List[Key]
    # The keys whose lower bounds row it deletes, counted stored again if it
    # does not commit.
    var bounds: List[Key]
    # The keys whose class rows (of any kind) the write names.
    var classes: List[Key]
    # The unread rows the write deletes.
    var unread: List[String]

    def __init__(
        out self,
        started: StoreTime,
        var write: SizesWrite,
        var summaries: List[Key],
        var bounds: List[Key],
        var classes: List[Key],
        var unread: List[String],
    ):
        """A taken write."""
        self.started = started
        self.write = write^
        self.summaries = summaries^
        self.bounds = bounds^
        self.classes = classes^
        self.unread = unread^


@fieldwise_init
struct LoadedSizes(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a start loaded (`load_sizes`)."""

    # The keys whose summary it loaded.
    var summaries: Int
    # The classes whose profiles it loaded.
    var classes: Int
    # The rows that did not decode, left out.
    var unread: Int
    # The live allocations of the last server's last pass.
    var live: Int
    # Whether this server writes the sizes from now on: it took the head over.
    var writes: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.summaries == other.summaries
            and self.classes == other.classes
            and self.unread == other.unread
            and self.live == other.live
            and self.writes == other.writes
        )


def _hex(bits: List[UInt8]) -> String:
    """`bits` as lowercase hex digits, two for each byte, high nibble first."""
    var alphabet = String("0123456789abcdef")
    var digits = alphabet.as_bytes()
    var out = String("")
    for i in range(len(bits)):
        out += chr(Int(digits[Int(bits[i] >> 4)]))
        out += chr(Int(digits[Int(bits[i] & 0x0F)]))
    return out^


def row_name(kind: String, key: Key) -> String:
    """The name of the row of `key` of the kind `kind`: the kind's letter and
    the hex of the key's stored form."""
    return kind + _hex(key.encode())


def _nibble(byte: UInt8) -> Int:
    """The value of the lowercase hex digit `byte`; -1 for any other byte."""
    if byte >= 48 and byte <= 57:
        return Int(byte) - 48
    if byte >= 97 and byte <= 102:
        return Int(byte) - 87
    return -1


def parse_name(name: String) -> Optional[Tuple[String, Key]]:
    """The kind and the key the row name `name` names; `None` for a name no row
    of this build has: an empty one, a kind that is not one ASCII letter, a hex
    part of an odd length or with a digit that is not lowercase hex, a key that
    does not decode, or a name that is not the one `row_name` gives its key."""
    var raw = name.as_bytes()
    if len(raw) == 0 or raw[0] >= 128:
        return None
    var hex_len = len(raw) - 1
    if hex_len % 2 != 0:
        return None
    var bytes = List[UInt8]()
    for at in range(hex_len // 2):
        var high = _nibble(raw[1 + at * 2])
        var low = _nibble(raw[2 + at * 2])
        if high < 0 or low < 0:
            return None
        bytes.append(UInt8(high * 16 + low))
    var decoded = Key.decode(bytes)
    if not decoded:
        return None
    var key = decoded.take()
    var kind = String(chr(Int(raw[0])))
    if row_name(kind, key) != name:
        return None
    return Optional[Tuple[String, Key]](Tuple[String, Key](kind^, key^))


struct Rows(Movable):
    """What the rows of the learned sizes hold, read page by page."""

    var summaries: Summaries
    var profiles: Profiles
    var summary_keys: List[Key]
    var class_keys: List[Key]
    # What the lower bounds rows held, until every row is read (`settle`).
    var bounds: OrderedMap[Key, List[UInt8]]
    var bounds_keys: List[Key]
    # What the memory checks rows held, until every row is read (`settle`).
    var memory: OrderedMap[Key, StoredMemoryChecks]
    var memory_keys: List[Key]
    # What the spans rows held, until every row is read (`settle`).
    var spans: OrderedMap[Key, StoredTailSpans]
    var spans_keys: List[Key]
    # What the series rows held, until every row is read (`settle`).
    var curves: OrderedMap[Key, StoredRunCurves]
    var curve_keys: List[Key]
    # The classes whose series a load made from their profiles, which the first
    # write stores.
    var converted: List[Key]
    var unread: List[String]

    def __init__(out self):
        """No row read."""
        self.summaries = Summaries()
        self.profiles = Profiles()
        self.summary_keys = List[Key]()
        self.class_keys = List[Key]()
        self.bounds = OrderedMap[Key, List[UInt8]]()
        self.bounds_keys = List[Key]()
        self.memory = OrderedMap[Key, StoredMemoryChecks]()
        self.memory_keys = List[Key]()
        self.spans = OrderedMap[Key, StoredTailSpans]()
        self.spans_keys = List[Key]()
        self.curves = OrderedMap[Key, StoredRunCurves]()
        self.curve_keys = List[Key]()
        self.converted = List[Key]()
        self.unread = List[String]()

    def take(mut self, name: String, bytes: List[UInt8]):
        """Takes the row `name` holding `bytes`: a summary, its lower bounds, a
        class's profiles, its memory checks, its spans or its series, or a row
        that does not decode."""
        var parsed = parse_name(name)
        var taken = False
        if parsed:
            var kind = parsed.value()[0].copy()
            var key = parsed.value()[1].copy()
            if kind == SUMMARY:
                try:
                    self.summaries.insert_encoded(key, bytes)
                    _ = set_insert(self.summary_keys, key^)
                    taken = True
                except:
                    pass
            elif kind == BOUNDS:
                self.bounds.insert(key^, bytes.copy())
                taken = True
            elif kind == CLASS:
                var class_ = StoredClass.decode(bytes)
                if class_:
                    self.profiles.insert(
                        key.copy(), ClassProfile.of_stored(class_.value())
                    )
                    _ = set_insert(self.class_keys, key^)
                    taken = True
            elif kind == MEMORY_CHECKS:
                var checks = StoredMemoryChecks.decode(bytes)
                if checks:
                    self.memory.insert(key^, checks.take())
                    taken = True
            elif kind == TAIL_SPANS:
                var spans = StoredTailSpans.decode(bytes)
                if spans:
                    self.spans.insert(key^, spans.take())
                    taken = True
            elif kind == RUN_CURVES:
                var curves = StoredRunCurves.decode(bytes)
                if curves:
                    self.curves.insert(key^, curves.take())
                    taken = True
        if not taken:
            _ = set_insert(self.unread, name.copy())

    def settle(mut self):
        """Gives each class read the memory checks, the spans and the series its
        rows held, once every row is read, the series completed from its
        profiles and spans (a class with no series row has them converted); a
        memory checks, spans or series row of a class with no row is left out,
        and deleted by the next write. Gives each summary read the lower bounds
        its row held; a lower bounds row of a key with no summary, or that does
        not decode, is left out, and deleted by the next write."""
        var bounds = OrderedMap[Key, List[UInt8]]()
        swap(bounds, self.bounds)
        for i in range(len(bounds)):
            var key = bounds.key_at(i)
            var given = True
            try:
                self.summaries.insert_encoded_bounds(key, bounds.value_at(i))
            except:
                given = False
            if given:
                _ = set_insert(self.bounds_keys, key^)
            else:
                _ = set_insert(self.unread, row_name(BOUNDS, key))
        var memory = OrderedMap[Key, StoredMemoryChecks]()
        swap(memory, self.memory)
        for i in range(len(memory)):
            var key = memory.key_at(i)
            if self.profiles.take_memory(key, memory.value_at(i)):
                _ = set_insert(self.memory_keys, key^)
            else:
                _ = set_insert(self.unread, row_name(MEMORY_CHECKS, key))
        var spans = OrderedMap[Key, StoredTailSpans]()
        swap(spans, self.spans)
        for i in range(len(spans)):
            var key = spans.key_at(i)
            if self.profiles.take_spans(key, spans.value_at(i)):
                _ = set_insert(self.spans_keys, key^)
            else:
                _ = set_insert(self.unread, row_name(TAIL_SPANS, key))
        var curves = OrderedMap[Key, StoredRunCurves]()
        swap(curves, self.curves)
        var settled = settle_curves(self.profiles, curves^)
        self.curve_keys = settled.kept.copy()
        self.converted = settled.converted.copy()
        for i in range(len(settled.orphans)):
            _ = set_insert(self.unread, row_name(RUN_CURVES, settled.orphans[i]))
