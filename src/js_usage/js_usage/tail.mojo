# =============================================================================
# tail.mojo: the tail counters' plain values, their errors, the seam the
# registry feeds (`TailSink`) and the stored form of their rows.
#
# The port of the first half of crates/js-usage/src/tail.rs (the store
# implementation, `StoreTailSink`, is in `js_usage.tail_sink`).
#
# The registry counts what the tail rule is measured by: leases started on a
# host a whole-node request marked, how many of them were backfill, and how far
# each ended lease's end was from its estimate, as a count, a signed sum and
# signed buckets. It keeps the counts in memory and hands each change to a sink
# as a `TailDelta`; at start it asks the sink for what is stored (`TailSink.load`)
# and counts on from it.
#
# Storage. Key space `TAIL_PREFIX`: one row per counter, named by its field
# (`usage/tail/started_on_marked`, `usage/tail/backfilled`,
# `usage/tail/ended_estimated`, `usage/tail/ended_unestimated`,
# `usage/tail/error_sum_ms` and `usage/tail/error_bucket_0` to
# `usage/tail/error_bucket_7`), each a version byte (`TAIL_ROW_VERSION`) and the
# value as 8 little-endian bytes (unsigned for a count, two's complement for the
# sum). The row `usage/tail/error_edges_ms` holds the bucket edges the counts were
# made with: a version byte, the number of edges and each edge as 8 little-endian
# bytes.
#
# Differences from the Rust code:
# - `TailTotals` and `TailDelta` are two structs with the same fields (a Rust
#   macro makes both); `error_buckets` is a `List` of `TAIL_BUCKETS` counts.
# - `TailSinkError` and `TailRowError` are tagged structs: a kind byte and the
#   payload fields of every variant, each a placeholder when the kind does not
#   use it; build one with the static method named after the variant in
#   snake_case (`TailSinkError.no_edges()`). The `Debug` text of the edge lists in
#   the `OtherEdges` message is written as Rust writes a `Vec<i64>` (`[1, 2]`).
# - The trait has no default `counters`; `NoTail` writes it.
# - `TailCell` is the state a `StoreTailSink` keeps behind an `ArcPointer`, public
#   so that the test store (`js_usage.testkit.Wrapped`) can add counts at a chosen
#   moment of a write, as the Rust scenario store does with a callback.
# =============================================================================

from std.memory import ArcPointer
from atomic_alias import AtomicI64
from sync import SpinMutex

from js_state import StoreError

# The state-store prefix of the tail counter rows.
comptime TAIL_PREFIX: String = "usage/tail/"

# How many estimate-error buckets there are: one more than there are edges.
comptime TAIL_BUCKETS: Int = 8

# The version byte of a tail counter row this build writes and reads.
comptime TAIL_ROW_VERSION: UInt8 = 1

# How many times a write is read and tried again when a row changed under it.
comptime TAIL_WRITE_TRIES: Int = 8

# The name, under `TAIL_PREFIX`, of the row of the bucket edges.
comptime EDGES: String = "error_edges_ms"

# The place of the sum among the counters; every other counter is a count.
comptime SUM: Int = 4

# How many counters, so how many counter rows: four counts, the sum, the buckets.
comptime COUNTERS: Int = 5 + TAIL_BUCKETS

# The bytes of a counter row: the version and the value.
comptime ROW_LEN: Int = 9


def name_of(i: Int) -> String:
    """The name of counter `i` under `TAIL_PREFIX`."""
    if i == 0:
        return "started_on_marked"
    if i == 1:
        return "backfilled"
    if i == 2:
        return "ended_estimated"
    if i == 3:
        return "ended_unestimated"
    if i == SUM:
        return "error_sum_ms"
    return "error_bucket_" + String(i - 5)


def index_of(name: String) -> Optional[Int]:
    """The counter a row name under `TAIL_PREFIX` holds, or empty for a name this
    build does not know (a later build's field)."""
    for i in range(COUNTERS):
        if name_of(i) == name:
            return Optional[Int](i)
    return Optional[Int]()


def key_of(name: String) -> String:
    """The key of the row named `name`."""
    return TAIL_PREFIX + name


def clamp(i: Int, value: Int128) -> Int128:
    """`value` brought into the range of counter `i`: a count is unsigned, the
    sum signed."""
    var low = Int128(0)
    var high = Int128(UInt64.MAX)
    if i == SUM:
        low = Int128(Int64.MIN)
        high = Int128(Int64.MAX)
    if value < low:
        return low
    if value > high:
        return high
    return value


def _count_of(values: List[Int128], i: Int) -> UInt64:
    """The count at `i`, clamped into its range."""
    return clamp(i, values[i]).cast[DType.uint64]()


struct TailTotals(Copyable, Movable, Equatable, Writable):
    """The tail counters as a whole: what is stored, or what the registry has
    counted. Every count saturates at its largest value and the sum at either
    end of its range. Within those ranges the totals are exact whatever the order
    and grouping of the changes; only a total that reaches a limit may depend on
    them."""

    # Leases started on a host that carried a mark, the marked request's own
    # included.
    var started_on_marked: UInt64
    # Of those, the leases that were not the marked request's own: backfill.
    var backfilled: UInt64
    # Leases that ended with an estimate.
    var ended_estimated: UInt64
    # Leases that ended with no estimate.
    var ended_unestimated: UInt64
    # The sum of the errors, actual end minus estimated end, in milliseconds.
    var error_sum_ms: Int64
    # The errors by bucket: bucket `i` counts the errors up to and including edge
    # `i` and above the edge before it; the last counts those above the last
    # edge.
    var error_buckets: List[UInt64]

    def __init__(out self):
        """Totals of zero."""
        self.started_on_marked = 0
        self.backfilled = 0
        self.ended_estimated = 0
        self.ended_unestimated = 0
        self.error_sum_ms = 0
        self.error_buckets = List[UInt64](length=TAIL_BUCKETS, fill=UInt64(0))

    def values(self) -> List[Int128]:
        """Every counter's value, widened so the sum and the counts add alike."""
        var out = List[Int128](length=COUNTERS, fill=Int128(0))
        out[0] = Int128(self.started_on_marked)
        out[1] = Int128(self.backfilled)
        out[2] = Int128(self.ended_estimated)
        out[3] = Int128(self.ended_unestimated)
        out[SUM] = Int128(self.error_sum_ms)
        for b in range(TAIL_BUCKETS):
            out[5 + b] = Int128(self.error_buckets[b])
        return out^

    @staticmethod
    def from_values(values: List[Int128]) -> Self:
        """The totals of `values`, each clamped into its counter's range."""
        var out = Self()
        out.started_on_marked = _count_of(values, 0)
        out.backfilled = _count_of(values, 1)
        out.ended_estimated = _count_of(values, 2)
        out.ended_unestimated = _count_of(values, 3)
        out.error_sum_ms = clamp(SUM, values[SUM]).cast[DType.int64]()
        for b in range(TAIL_BUCKETS):
            out.error_buckets[b] = _count_of(values, 5 + b)
        return out^

    def add(mut self, delta: TailDelta):
        """Adds `delta` to the totals, each counter saturating."""
        self = Self.from_values(_plus(self.values(), delta.values()))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.started_on_marked == other.started_on_marked
            and self.backfilled == other.backfilled
            and self.ended_estimated == other.ended_estimated
            and self.ended_unestimated == other.ended_unestimated
            and self.error_sum_ms == other.error_sum_ms
            and self.error_buckets == other.error_buckets
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the counters, for a failed assertion's message."""
        writer.write(
            "TailTotals { started_on_marked: ",
            self.started_on_marked,
            ", backfilled: ",
            self.backfilled,
            ", ended_estimated: ",
            self.ended_estimated,
            ", ended_unestimated: ",
            self.ended_unestimated,
            ", error_sum_ms: ",
            self.error_sum_ms,
            ", error_buckets: ",
            _debug_u64s(self.error_buckets),
            " }",
        )


struct TailDelta(Copyable, Movable, Equatable, Writable):
    """A change to the tail counters, added to what is stored: the counts of one
    start or one end, or of several merged."""

    # Leases started on a host that carried a mark, the marked request's own
    # included.
    var started_on_marked: UInt64
    # Of those, the leases that were not the marked request's own: backfill.
    var backfilled: UInt64
    # Leases that ended with an estimate.
    var ended_estimated: UInt64
    # Leases that ended with no estimate.
    var ended_unestimated: UInt64
    # The sum of the errors, actual end minus estimated end, in milliseconds.
    var error_sum_ms: Int64
    # The errors by bucket (see `TailTotals`).
    var error_buckets: List[UInt64]

    def __init__(out self):
        """A delta that changes nothing."""
        self.started_on_marked = 0
        self.backfilled = 0
        self.ended_estimated = 0
        self.ended_unestimated = 0
        self.error_sum_ms = 0
        self.error_buckets = List[UInt64](length=TAIL_BUCKETS, fill=UInt64(0))

    def values(self) -> List[Int128]:
        """Every counter's value, widened so the sum and the counts add alike."""
        var out = List[Int128](length=COUNTERS, fill=Int128(0))
        out[0] = Int128(self.started_on_marked)
        out[1] = Int128(self.backfilled)
        out[2] = Int128(self.ended_estimated)
        out[3] = Int128(self.ended_unestimated)
        out[SUM] = Int128(self.error_sum_ms)
        for b in range(TAIL_BUCKETS):
            out[5 + b] = Int128(self.error_buckets[b])
        return out^

    @staticmethod
    def from_values(values: List[Int128]) -> Self:
        """The delta of `values`, each clamped into its counter's range."""
        var out = Self()
        out.started_on_marked = _count_of(values, 0)
        out.backfilled = _count_of(values, 1)
        out.ended_estimated = _count_of(values, 2)
        out.ended_unestimated = _count_of(values, 3)
        out.error_sum_ms = clamp(SUM, values[SUM]).cast[DType.int64]()
        for b in range(TAIL_BUCKETS):
            out.error_buckets[b] = _count_of(values, 5 + b)
        return out^

    def is_empty(self) -> Bool:
        """Whether the delta changes nothing."""
        return self == Self()

    def merge(mut self, other: TailDelta):
        """Merges `other` into this delta, each counter saturating."""
        self = Self.from_values(_plus(self.values(), other.values()))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.started_on_marked == other.started_on_marked
            and self.backfilled == other.backfilled
            and self.ended_estimated == other.ended_estimated
            and self.ended_unestimated == other.ended_unestimated
            and self.error_sum_ms == other.error_sum_ms
            and self.error_buckets == other.error_buckets
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the counters, for a failed assertion's message."""
        writer.write(
            "TailDelta { started_on_marked: ",
            self.started_on_marked,
            ", backfilled: ",
            self.backfilled,
            ", ended_estimated: ",
            self.ended_estimated,
            ", ended_unestimated: ",
            self.ended_unestimated,
            ", error_sum_ms: ",
            self.error_sum_ms,
            ", error_buckets: ",
            _debug_u64s(self.error_buckets),
            " }",
        )


def _plus(a: List[Int128], b: List[Int128]) -> List[Int128]:
    """The counters of `a` and `b` added, each clamped into its range."""
    var out = List[Int128](length=COUNTERS, fill=Int128(0))
    for i in range(COUNTERS):
        out[i] = clamp(i, a[i] + b[i])
    return out^


def _debug_u64s(values: List[UInt64]) -> String:
    """The list as Rust's `Debug` writes a `Vec<u64>`: `[1, 2]`."""
    var out = String("[")
    for i in range(len(values)):
        if i > 0:
            out += ", "
        out += String(values[i])
    out += "]"
    return out^


def debug_i64s(values: List[Int64]) -> String:
    """The list as Rust's `Debug` writes a `Vec<i64>`: `[1, -2]`."""
    var out = String("[")
    for i in range(len(values)):
        if i > 0:
            out += ", "
        out += String(values[i])
    out += "]"
    return out^


@fieldwise_init
struct TailRowError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a stored tail row does not read."""

    # The row has no version byte.
    comptime EMPTY: UInt8 = 0
    # A version byte this build does not read.
    comptime VERSION: UInt8 = 1
    # A length that does not match the row's version.
    comptime LENGTH: UInt8 = 2

    # Which variant this is.
    var kind: UInt8
    # The version byte found (`VERSION`); 0 for the others.
    var found: UInt8
    # The row's length in bytes (`LENGTH`); 0 for the others.
    var length: Int

    @staticmethod
    def empty() -> Self:
        """The row has no version byte."""
        return Self(kind=Self.EMPTY, found=0, length=0)

    @staticmethod
    def version(found: UInt8) -> Self:
        """The row has the version byte `found`, which this build does not
        read."""
        return Self(kind=Self.VERSION, found=found, length=0)

    @staticmethod
    def bad_length(length: Int) -> Self:
        """The row's `length` bytes do not match its version."""
        return Self(kind=Self.LENGTH, found=0, length=length)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.found == other.found
            and self.length == other.length
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self.kind == Self.EMPTY:
            writer.write("the row is empty")
        elif self.kind == Self.VERSION:
            writer.write(
                "the row has version ",
                Int(self.found),
                ", which this build does not read",
            )
        else:
            writer.write("the row's ", self.length, " bytes do not match its version")


struct TailSinkError(Copyable, Movable, Equatable, Writable):
    """Why the stored tail counters could not be read or added to."""

    # The state store failed.
    comptime STORE: UInt8 = 0
    # The stored counters were bucketed by other edges, so their buckets are
    # other ranges. They are left as they are; the counters start empty beside
    # them.
    comptime OTHER_EDGES: UInt8 = 1
    # The row of the edges does not read, so the counters cannot be checked
    # against this build's edges. It is left as it is.
    comptime UNREADABLE: UInt8 = 2
    # Counter rows are stored with no row of the edges beside them, so the ranges
    # their buckets count are unknown. They are left as they are.
    comptime NO_EDGES: UInt8 = 3
    # The rows changed under every try of a write: other writers kept writing.
    comptime CONFLICT: UInt8 = 4

    # Which variant this is.
    var kind: UInt8
    # The store's failure (`STORE`).
    var store_error: StoreError
    # The edges stored with the counters (`OTHER_EDGES`).
    var stored: List[Int64]
    # The edges this build counts by (`OTHER_EDGES`).
    var build: List[Int64]
    # The row's key (`UNREADABLE`).
    var key: String
    # What is wrong with the row (`UNREADABLE`).
    var reason: TailRowError
    # How many tries were made (`CONFLICT`).
    var tries: Int

    def __init__(out self, *, kind: UInt8):
        """The error of `kind` with every payload field a placeholder."""
        self.kind = kind
        self.store_error = StoreError.failed("")
        self.stored = List[Int64]()
        self.build = List[Int64]()
        self.key = String()
        self.reason = TailRowError.empty()
        self.tries = 0

    @staticmethod
    def store(error: StoreError) -> Self:
        """The state store failed with `error` (Rust's `From<StoreError>`)."""
        var out = Self(kind=Self.STORE)
        out.store_error = error.copy()
        return out^

    @staticmethod
    def other_edges(stored: List[Int64], build: List[Int64]) -> Self:
        """The stored counters use the edges `stored`; this build counts by
        `build`."""
        var out = Self(kind=Self.OTHER_EDGES)
        out.stored = stored.copy()
        out.build = build.copy()
        return out^

    @staticmethod
    def unreadable(key: String, reason: TailRowError) -> Self:
        """The row under `key` does not read, for `reason`."""
        var out = Self(kind=Self.UNREADABLE)
        out.key = key.copy()
        out.reason = reason
        return out^

    @staticmethod
    def no_edges() -> Self:
        """Counter rows are stored with no edges row."""
        return Self(kind=Self.NO_EDGES)

    @staticmethod
    def conflict(tries: Int) -> Self:
        """The rows changed under each of `tries` tries of a write."""
        var out = Self(kind=Self.CONFLICT)
        out.tries = tries
        return out^

    def is_store(self) -> Bool:
        """Whether the state store failed."""
        return self.kind == Self.STORE

    def is_conflict(self) -> Bool:
        """Whether the rows changed under every try of a write."""
        return self.kind == Self.CONFLICT

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.store_error == other.store_error
            and self.stored == other.stored
            and self.build == other.build
            and self.key == other.key
            and self.reason == other.reason
            and self.tries == other.tries
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self.kind == Self.STORE:
            writer.write("tail counters: ", self.store_error)
        elif self.kind == Self.OTHER_EDGES:
            writer.write(
                "the stored tail counters use bucket edges ",
                debug_i64s(self.stored),
                ", this build ",
                debug_i64s(self.build),
            )
        elif self.kind == Self.UNREADABLE:
            writer.write(
                "tail counter row ",
                self.key,
                " does not read: ",
                self.reason,
            )
        elif self.kind == Self.NO_EDGES:
            writer.write(
                "tail counter rows are stored with no edges row; their buckets"
                " cannot be read"
            )
        else:
            writer.write(
                "tail counter rows changed under each of ",
                self.tries,
                " tries of a write",
            )


@fieldwise_init
struct TailSinkCounters(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What a tail sink has counted."""

    # Writes that did not reach the store: the counts they carried are in memory
    # only.
    var writes_failed: UInt64
    # Counter rows passed over because they do not read as this build's rows (a
    # newer version, or a broken one), at a load or a write.
    var rows_skipped: UInt64

    @staticmethod
    def zero() -> Self:
        """Counters that have counted nothing."""
        return Self(writes_failed=0, rows_skipped=0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.writes_failed == other.writes_failed
            and self.rows_skipped == other.rows_skipped
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait TailSink(Movable, Deinitable):
    """Where the registry keeps its tail counters beyond its own memory.

    The registry calls `add` after it has released its lock, so an implementation
    may take its own locks; it never calls the store under the registry's."""

    def load(self) raises TailSinkError -> TailTotals:
        """The counters stored so far, which the registry counts on from.

        Raises a `TailSinkError` when they cannot be read, or were made with other
        bucket edges; the registry then starts from zero."""
        ...

    def add(self, delta: TailDelta):
        """Hands the sink `delta` to add to the stored counters, at once or at
        its next write. It never fails and never blocks on a store: a write that
        does not land costs the stored counters only, and the sink counts it."""
        ...

    def counters(self) -> TailSinkCounters:
        """What the sink has counted."""
        ...


struct NoTail(TailSink, Copyable):
    """The sink that keeps nothing: it loads zero and forgets every delta."""

    def __init__(out self):
        """The sink that keeps nothing."""
        pass

    def load(self) raises TailSinkError -> TailTotals:
        """Zero counters."""
        return TailTotals()

    def add(self, delta: TailDelta):
        """Forgets the delta."""
        pass

    def counters(self) -> TailSinkCounters:
        """Counts nothing."""
        return TailSinkCounters.zero()


@fieldwise_init
struct TailFlush(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a flush did that did not fail."""

    var _v: UInt8

    # Nothing waited, and the store was not asked.
    comptime Idle = TailFlush(_v=0)
    # The counts that waited are in the store.
    comptime Written = TailFlush(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the variant."""
        if self._v == 0:
            writer.write("Idle")
        else:
            writer.write("Written")


struct TailCell(Movable):
    """The state of a `StoreTailSink`: the counts waiting to be written and what
    it has counted, behind `mutex`, and the lock `flushing` that a flush holds for
    its whole length. `waiting` counts the flushes that have asked for
    `flushing` and do not hold it yet (the Rust gate's `waiting`), so a test can
    wait until a second flush is parked on the gate."""

    var mutex: SpinMutex
    var flushing: SpinMutex
    var waiting: AtomicI64
    var pending: TailDelta
    var counters: TailSinkCounters

    def __init__(out self):
        """A cell with nothing waiting and nothing counted."""
        self.mutex = SpinMutex()
        self.flushing = SpinMutex()
        self.waiting = AtomicI64(Int64(0))
        self.pending = TailDelta()
        self.counters = TailSinkCounters.zero()


def merge_pending(cell: ArcPointer[TailCell], delta: TailDelta):
    """Merges `delta` into the counts waiting in `cell`."""
    ref state = cell[]
    state.mutex.lock()
    state.pending.merge(delta)
    state.mutex.unlock()


def encode_edges(edges: List[Int64]) -> List[UInt8]:
    """The stored form of the bucket edges."""
    var out = List[UInt8]()
    out.append(TAIL_ROW_VERSION)
    # There are TAIL_BUCKETS - 1 edges, far fewer than a byte counts.
    out.append(UInt8(len(edges)))
    for i in range(len(edges)):
        _put_le(out, edges[i].cast[DType.uint64]())
    return out^


def _put_le(mut out: List[UInt8], value: UInt64):
    """Appends the 8 little-endian bytes of `value`."""
    for i in range(8):
        out.append(((value >> UInt64(8 * i)) & 0xFF).cast[DType.uint8]())


def _get_le(bytes: List[UInt8], start: Int) -> UInt64:
    """The 8 little-endian bytes at `start`."""
    var out = UInt64(0)
    for i in range(8):
        out |= UInt64(bytes[start + i]) << UInt64(8 * i)
    return out


def _versioned(bytes: List[UInt8]) raises TailRowError:
    """Checks the version byte of a row."""
    if len(bytes) == 0:
        raise TailRowError.empty()
    if bytes[0] != TAIL_ROW_VERSION:
        raise TailRowError.version(bytes[0])


def decode_edges(bytes: List[UInt8]) raises TailRowError -> List[Int64]:
    """The bucket edges a stored edges row holds."""
    _versioned(bytes)
    if len(bytes) < 2:
        raise TailRowError.bad_length(len(bytes))
    var count = Int(bytes[1])
    if len(bytes) - 2 != count * 8:
        raise TailRowError.bad_length(len(bytes))
    var edges = List[Int64]()
    for i in range(count):
        edges.append(_get_le(bytes, 2 + 8 * i).cast[DType.int64]())
    return edges^


def encode_value(i: Int, value: Int128) -> List[UInt8]:
    """The stored form of counter `i` at `value`."""
    var clamped = clamp(i, value)
    var raw = UInt64(0)
    if i == SUM:
        raw = clamped.cast[DType.int64]().cast[DType.uint64]()
    else:
        raw = clamped.cast[DType.uint64]()
    var out = List[UInt8]()
    out.append(TAIL_ROW_VERSION)
    _put_le(out, raw)
    return out^


def decode_value(i: Int, bytes: List[UInt8]) raises TailRowError -> Int128:
    """The value of counter `i` a stored row holds."""
    _versioned(bytes)
    if len(bytes) != ROW_LEN:
        raise TailRowError.bad_length(len(bytes))
    var raw = _get_le(bytes, 1)
    if i == SUM:
        return Int128(raw.cast[DType.int64]())
    return Int128(raw)
