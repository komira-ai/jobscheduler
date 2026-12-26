# =============================================================================
# sizes.mojo: the learned job sizes a server keeps in the store (`sizes/`), so
# that the next server sizes every job from its first pass as the last one did
# (`docs/design/sizing.md`, "Where the history lives"): one row for each thing
# its placer learned (`sizes/row/<name>`, each named and encoded by the placer,
# which this crate does not read), and one head row (`sizes/head`, a
# `SizesHead`) that names the server that writes them and holds the job
# allocations that were live at its last pass, with what each booked, so that
# the next server's first pass teaches the jobs freed since, as the last
# server's next pass would have.
#
# Every write (`write_sizes`) puts the head last, at the version its writer read
# or last wrote, in the transaction that writes the rows, so the rows and the
# head always agree, and of two servers only one writes: a server that starts
# takes the head over at the version it read (a `SizesWrite` with no row), and
# the server before it, whose next write then finds another version, writes no
# more. None of these rows is a job table: a pass does not read them, and a
# write of them alone leaves `written` as it was.
#
# The rows are additive: a store written before them has none, and a server then
# teaches its sizes from the ended jobs as before; a build before them leaves
# them as they are.
#
# The port of crates/js-jobs/src/store/sizes.rs.
#
# Differences from the Rust code:
#   - `JobStore::sizes_head`, `sizes_rows` and `write_sizes` are free functions
#     over a `_Core` (the `JobStore` methods forward to them).
#   - A row of rows is a struct (`SizesRow`: name and bytes; `SizesChange`: name
#     and `Optional` bytes) where Rust has a tuple. `write_sizes` answers a
#     `SizesOutcome` (Rust's `Result<Version, Conflict>`).
#   - The head's `live` is an `OrderedMap` (Rust's `BTreeMap`), ordered by the
#     text of the job id. `SizesHead.decode` reads the bytes through a cursor
#     (`_Input`) that holds a copy of them.
#   - `SizesHead.encode` writes the writer's start as the nanoseconds of the
#     `StoreTime` (which holds a `UInt64` already).
# =============================================================================

from js_state import (
    Cond,
    Conflict,
    ResumeToken,
    ScanRange,
    Store,
    StoreTime,
    Txn,
    Version,
)
from js_types import JobId

from .._eq import _opt_eq
from .._ordered import OrderedMap, map_eq
from .._utf8 import text_of
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import SIZES_HEAD, SIZES_ROW
from ..record import Booked
from ._io import get_row, scan_range, txn_plain
from .core import MAX_PAGE, _Core

# The version byte of a stored `SizesHead`.
comptime HEAD_VERSION: UInt8 = 1


def _parse_job(text: String) -> Optional[JobId]:
    """The job id `text` names; `None` when it is no job id."""
    try:
        return Optional[JobId](JobId.parse(text))
    except:
        return None


def _push_u64(mut out: List[UInt8], value: UInt64):
    """Appends `value` as eight little-endian bytes."""
    for shift in range(8):
        out.append(UInt8((value >> UInt64(8 * shift)) & 0xFF))


struct _Input(Movable):
    """The bytes of a stored head not read yet."""

    var bytes: List[UInt8]
    var at: Int

    def __init__(out self, var bytes: List[UInt8], at: Int):
        self.bytes = bytes^
        self.at = at

    def take(mut self, n: Int) -> Optional[List[UInt8]]:
        """The next `n` bytes; `None` when fewer remain."""
        if n < 0 or n > len(self.bytes) - self.at:
            return None
        var taken = List[UInt8]()
        for i in range(n):
            taken.append(self.bytes[self.at + i])
        self.at += n
        return Optional[List[UInt8]](taken^)

    def byte(mut self) -> Optional[UInt8]:
        """The next byte; `None` when none remains."""
        if self.at >= len(self.bytes):
            return None
        var value = self.bytes[self.at]
        self.at += 1
        return Optional[UInt8](value)

    def u64(mut self) -> Optional[UInt64]:
        """The next eight bytes as a little-endian integer."""
        var taken = self.take(8)
        if not taken:
            return None
        var bytes = taken.take()
        var value = UInt64(0)
        for i in range(8):
            value |= UInt64(bytes[i]) << UInt64(8 * i)
        return Optional[UInt64](value)


struct SizesHead(Copyable, Equatable, Movable):
    """The head of the learned sizes a server keeps (`write_sizes`): the server
    that writes them, and the job allocations live at its last pass."""

    # When the writing server started, on the store's clock: a server that
    # started later takes the rows over, and one that started earlier writes
    # them no more.
    var writer: StoreTime
    # Each job whose allocation was live at the writer's last pass, with what it
    # booked: the jobs a server that loads these rows follows, so that its first
    # pass teaches each one freed since.
    var live: OrderedMap[JobId, Booked]

    def __init__(out self, writer: StoreTime, var live: OrderedMap[JobId, Booked]):
        """A head of `writer` that follows `live`."""
        self.writer = writer
        self.live = live^

    def __eq__(self, other: Self) -> Bool:
        return self.writer == other.writer and map_eq(self.live, other.live)

    def encode(self) -> List[UInt8]:
        """The stored form: a version byte, the writer's start as nanoseconds
        (eight bytes, little-endian), the count of live jobs, and each job's id
        (its length in one byte and its bytes) and booking (0 and its CPU,
        memory, disk and accelerators as four eight-byte little-endian integers
        for a share of a host, 1 for the whole host), in id order."""
        var out = List[UInt8]()
        out.append(HEAD_VERSION)
        _push_u64(out, self.writer.ns)
        _push_u64(out, UInt64(len(self.live)))
        for i in range(len(self.live)):
            var id = self.live.key_at(i).as_str()
            var booked = self.live.value_at(i)
            var id_bytes = id.as_bytes()
            out.append(UInt8(min(len(id_bytes), 255)))
            for j in range(len(id_bytes)):
                out.append(id_bytes[j])
            if booked.is_shape():
                # The head keeps what teaching reads of a live allocation; open
                # files are learned from the run's result, not from what it
                # booked.
                out.append(0)
                _push_u64(out, booked.cpu_millis)
                _push_u64(out, booked.memory_bytes)
                _push_u64(out, booked.disk_bytes)
                _push_u64(out, booked.accelerators)
            else:
                out.append(1)
        return out^

    @staticmethod
    def decode(bytes: List[UInt8]) -> Optional[SizesHead]:
        """The head `bytes` hold; `None` for anything that is not exactly the
        bytes a head encodes to (another version, a record cut short or followed
        by more bytes, an id that is no job id, a booking of another kind, ids
        out of order or twice)."""
        if len(bytes) == 0:
            return None
        var input = _Input(bytes.copy(), 1)
        var nanos = input.u64()
        if not nanos:
            return None
        var writer = StoreTime(nanos.value())
        var count = input.u64()
        if not count:
            return None
        var live = OrderedMap[JobId, Booked]()
        var seen = UInt64(0)
        while seen < count.value():
            seen += 1
            var len_byte = input.byte()
            if not len_byte:
                return None
            var id_bytes = input.take(Int(len_byte.value()))
            if not id_bytes:
                return None
            var text = text_of(id_bytes.value())
            if not text:
                return None
            var parsed = _parse_job(text.value())
            if not parsed:
                return None
            var job = parsed.take()
            var kind = input.byte()
            if not kind:
                return None
            var booked: Booked
            if kind.value() == 0:
                var cpu = input.u64()
                if not cpu:
                    return None
                var memory = input.u64()
                if not memory:
                    return None
                var disk = input.u64()
                if not disk:
                    return None
                var accelerators = input.u64()
                if not accelerators:
                    return None
                booked = Booked.shape(
                    cpu.value(), memory.value(), disk.value(), accelerators.value(), 0
                )
            else:
                booked = Booked.whole_host()
            _ = live.insert(job^, booked)
        var head = SizesHead(writer, live^)
        if head.encode() == bytes:
            return Optional[SizesHead](head^)
        return None


struct StoredHead(Copyable, Equatable, Movable):
    """The head row as the store holds it (`sizes_head`)."""

    # The head; `None` for a row this build cannot read (a later build's, or one
    # damaged), whose rows a server loads none of.
    var head: Optional[SizesHead]
    # The version of the row, which a write that takes the head over commits
    # against.
    var version: Version

    def __init__(out self, var head: Optional[SizesHead], version: Version):
        """A head row and its version."""
        self.head = head^
        self.version = version

    def __eq__(self, other: Self) -> Bool:
        return _opt_eq(self.head, other.head) and self.version == other.version


@fieldwise_init
struct SizesRow(Copyable, Equatable, Movable):
    """One row of the learned sizes: its name and its bytes."""

    # The row's name, the key without `sizes/row/`.
    var name: String
    # The bytes it holds.
    var bytes: List[UInt8]

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.bytes == other.bytes


@fieldwise_init
struct SizesPage(Copyable, Equatable, Movable):
    """A page of the rows of the learned sizes (`sizes_rows`)."""

    # Each row's name and bytes, in name order.
    var rows: List[SizesRow]
    # Where the next page begins; `None` after the last.
    var resume: Optional[ResumeToken]

    def __eq__(self, other: Self) -> Bool:
        return self.rows == other.rows and _opt_eq(self.resume, other.resume)


@fieldwise_init
struct SizesChange(Copyable, Equatable, Movable):
    """One row a write of the sizes changes: by name, `Some` bytes it puts, or
    `None` to delete it."""

    # The row's name.
    var name: String
    # The bytes it puts; `None` to delete the row.
    var bytes: Optional[List[UInt8]]

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and _opt_eq(self.bytes, other.bytes)


struct SizesWrite(Copyable, Movable):
    """One write of the learned sizes (`write_sizes`)."""

    # Each row the write changes, by name.
    var rows: List[SizesChange]
    # The head it puts.
    var head: SizesHead
    # The version of the head the writer read or last wrote; `None` when there
    # was none, so the write commits only while there still is none.
    var after: Optional[Version]

    def __init__(
        out self,
        var rows: List[SizesChange],
        var head: SizesHead,
        after: Optional[Version],
    ):
        """A write of `rows` and `head` after the head's version `after`."""
        self.rows = rows^
        self.head = head^
        self.after = after


struct SizesOutcome(Copyable, Movable):
    """What a write of the sizes came to (Rust's `Result<Version, Conflict>`):
    the version of the head written, or the conflict of a head that moved."""

    # Whether the write committed.
    var committed: Bool
    # The version of the head written; meaningful when `committed`.
    var version: Version
    # The conflict; meaningful when not `committed`.
    var conflict: Conflict

    def __init__(out self, committed: Bool, version: Version, var conflict: Conflict):
        self.committed = committed
        self.version = version
        self.conflict = conflict^

    @staticmethod
    def ok(version: Version) -> SizesOutcome:
        """A write that committed, with the head's new version."""
        return SizesOutcome(True, version, Conflict(0, String()))

    @staticmethod
    def err(var conflict: Conflict) -> SizesOutcome:
        """A write that found the head moved."""
        return SizesOutcome(False, Version(UInt64(0)), conflict^)

    def is_ok(self) -> Bool:
        """Whether the write committed."""
        return self.committed


def sizes_head[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Optional[StoredHead]:
    """The head of the learned sizes the store holds, with its version; `None`
    when it holds none (a store no server of this build wrote to). Raises
    `Store` when the read fails."""
    var row = get_row(core, String(SIZES_HEAD))
    if not row:
        return None
    var found = row.take()
    return Optional[StoredHead](
        StoredHead(SizesHead.decode(found.value), found.version)
    )


def sizes_rows[
    S: Store, I: IdSource
](
    core: _Core[S, I], resume: Optional[ResumeToken]
) raises JobStoreError -> SizesPage:
    """A page of at most `MAX_PAGE` rows of the learned sizes, in name order,
    from the first or from `resume`. Raises `Store` when the read fails."""
    var scan = ScanRange.new(String(SIZES_ROW), MAX_PAGE)
    if resume:
        scan = scan.resume(resume.value())
    var page = scan_range(core, scan)
    var rows = List[SizesRow]()
    for i in range(len(page.rows)):
        rows.append(SizesRow(name_of(page.rows[i].key), page.rows[i].row.value.copy()))
    return SizesPage(rows^, page.resume.copy())


def write_sizes[
    S: Store, I: IdSource
](core: _Core[S, I], write: SizesWrite) raises JobStoreError -> SizesOutcome:
    """Writes `write` in one transaction: each row it names put or deleted,
    then its head, at the version it names (or while there is none), so nothing
    is written when another server wrote the head since its writer read it.
    Answers the version of the head written, which the writer's next write
    commits against, or the conflict of a head that moved. It goes to the store
    directly: it is not counted, not guarded and tells no wake. Raises `Store`
    when the store fails."""
    var txn = Txn()
    for i in range(len(write.rows)):
        var key = String(SIZES_ROW) + write.rows[i].name
        if write.rows[i].bytes:
            txn = txn^.put(key^, write.rows[i].bytes.value().copy(), Cond.any())
        else:
            txn = txn^.delete(key^, Cond.any())
    var cond = Cond.absent()
    if write.after:
        cond = Cond.version(write.after.value())
    txn = txn^.put(String(SIZES_HEAD), write.head.encode(), cond)
    # The head is the transaction's last write, so its version is the commit's
    # revision.
    var outcome = txn_plain(core, txn^)
    if outcome.is_ok():
        return SizesOutcome.ok(Version(outcome.commit().revision.n))
    return SizesOutcome.err(outcome.conflict())


def name_of(key: String) -> String:
    """The name of the row `key`, a key under `sizes/row/`; the key itself when
    it is under no such prefix. For the store."""
    var prefix = String(SIZES_ROW)
    if key.startswith(prefix):
        return String(key[byte = prefix.byte_length() :])
    return key.copy()
