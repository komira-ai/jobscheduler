# =============================================================================
# history_kit.mojo: what the tests of the ended-allocation history and of the hub
# share: the rows they build, the bytes they pin and the helpers that write and read
# rows through a store.
#
# Test support, part of the package for the reason `js_usage.testkit` is (a test
# file cannot export what the others import). The port of the helpers at the top of
# crates/js-usage/src/history/tests.rs (`row`, `bare`, `pinned`, `pinned_bytes`,
# `splice`, `put_all`, `ends`, `all`, `many`, `on_host`, `query`, `named`, `key_of`)
# and of the row builders of the other history tests.
#
# Differences from the Rust code: a Rust struct update (`EndedRow { attempt, ..row }`)
# is a call of a builder of this file, or a change of a field of a copy; a test
# runs over each store by being a generic function over `ArcPointer[S]`.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort

from js_state import Cond, Store, Txn
from js_types import CpuSeries, HostId, MemorySeries, Prediction

from .ended_history import EndedHistory
from .history import (
    AllocationId,
    Booked,
    DrainOutcome,
    EndedKey,
    EndedPage,
    EndedQuery,
    EndedRead,
    EndedReason,
    EndedRow,
    JobOutcome,
    Used,
    ended_key,
)
from .history_row import EndedRowError, decode, encode
from .key import ProfileKey


def u8(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def u16s(*values: Int) -> List[UInt16]:
    """`values` as 16-bit points."""
    var out = List[UInt16]()
    for i in range(len(values)):
        out.append(UInt16(values[i]))
    return out^


def u32s(*values: Int) -> List[UInt32]:
    """`values` as 32-bit points."""
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(UInt32(values[i]))
    return out^


def text_bytes(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](text.as_bytes())


def cat(a: List[UInt8], b: List[UInt8]) -> List[UInt8]:
    """`a` followed by `b`."""
    var out = a.copy()
    for i in range(len(b)):
        out.append(b[i])
    return out^


def head(bytes: List[UInt8], n: Int) -> List[UInt8]:
    """The first `n` bytes of `bytes`."""
    var out = List[UInt8]()
    for i in range(n):
        out.append(bytes[i])
    return out^


def tail_of(bytes: List[UInt8], from_: Int) -> List[UInt8]:
    """The bytes of `bytes` from index `from_` on."""
    var out = List[UInt8]()
    for i in range(from_, len(bytes)):
        out.append(bytes[i])
    return out^


def zeros(n: Int) -> List[UInt8]:
    """`n` zero bytes."""
    return List[UInt8](length=n, fill=UInt8(0))


def splice(bytes: List[UInt8], at: Int, to: Int, with_: List[UInt8]) -> List[UInt8]:
    """`bytes` with the bytes `at` to `to` (the end excluded) replaced by
    `with_`."""
    return cat(cat(head(bytes, at), with_), tail_of(bytes, to))


def alloc(text: String) -> AllocationId:
    """The allocation id `text`; aborts when it is not one."""
    try:
        return AllocationId.parse(text)
    except:
        abort("history_kit: a valid allocation id")  # cov: unreachable every caller passes a valid id


def profile(text: String) -> ProfileKey:
    """The profile key `text`; aborts when it is not one."""
    try:
        return ProfileKey.parse(text)
    except:
        abort("history_kit: a valid profile key")  # cov: unreachable every caller passes a valid key


def host_id(name: String) -> HostId:
    """The host id `name`; aborts when it is not one."""
    try:
        return HostId.new(name)
    except:
        abort("history_kit: a valid host id")  # cov: unreachable every caller passes a valid host


def bare(end: UInt64, id: String) -> EndedRow:
    """A row with every optional field absent, ending at `end`, named `id`."""
    return EndedRow(
        id=alloc(id),
        profile=Optional[ProfileKey](),
        host=Optional[HostId](),
        booked=Optional[Booked](),
        queued_ms=Optional[UInt64](),
        run_ms=Optional[UInt64](),
        ended_reason=EndedReason.Released,
        drain_outcome=DrainOutcome.None_,
        give_up_outcome=Optional[UInt32](),
        estimated_end=Optional[UInt64](),
        actual_end=end,
        error_ms=Optional[Int64](),
        used=Optional[Used](),
        cpu_series=Optional[CpuSeries](),
        class_=Optional[String](),
        attempt=Optional[UInt32](),
        memory_series=Optional[MemorySeries](),
        started_ms=Optional[UInt64](),
        prediction=Optional[Prediction](),
        end=Optional[JobOutcome](),
    )


def row(end: UInt64) -> EndedRow:
    """A row with every field of the first form present and every figure
    different, ending at `end`."""
    var out = bare(end, "7-123")
    out.profile = Optional[ProfileKey](profile("build.fast"))
    out.host = Optional[HostId](host_id("h1"))
    out.booked = Optional[Booked](
        Booked(whole_host=True, cpu_milli=4000, memory_bytes=UInt64(8) << 30)
    )
    out.queued_ms = Optional[UInt64](40_000)
    out.run_ms = Optional[UInt64](150_000)
    out.ended_reason = EndedReason.StoppedAtWallLimit
    out.drain_outcome = DrainOutcome.MarkDropped
    out.give_up_outcome = Optional[UInt32](1)
    var early = UInt64(0)
    if end > 30_000:
        early = end - 30_000
    out.estimated_end = Optional[UInt64](early)
    out.error_ms = Optional[Int64](30_000)
    out.used = Optional[Used](
        Used(
            cpu_milli=1500,
            memory_bytes=UInt64(1) << 30,
            cpu_mean_milli=1100,
        )
    )
    return out^


def pinned() -> EndedRow:
    """The row whose bytes `pinned_bytes` pins: a request cancelled while it
    waited, at 300 ms."""
    var out = bare(300, "1-2")
    out.queued_ms = Optional[UInt64](0)
    out.run_ms = Optional[UInt64](0)
    out.ended_reason = EndedReason.CancelledWhileWaiting
    out.drain_outcome = DrainOutcome.NoMark
    out.give_up_outcome = Optional[UInt32](0)
    return out^


def pinned_bytes() -> List[UInt8]:
    """The stored bytes of `pinned`, written out by hand."""
    var b = u8(1, 3, 49, 45, 50, 0, 0, 0, 1, 0, 1, 0, 23)
    b = cat(b, text_bytes("cancelled-while-waiting"))
    b.append(7)
    b = cat(b, text_bytes("no-mark"))
    return cat(b, u8(1, 0, 0, 0xAC, 0x02, 0, 0))


def put_all[S: Store](store: ArcPointer[S], rows: List[EndedRow]) raises:
    """Writes `rows` in one batch, as raw rows under their keys."""
    var txns = List[Txn]()
    for i in range(len(rows)):
        var key = ended_key(rows[i].actual_end, rows[i].id)
        txns.append(Txn().put(key^, encode(rows[i]), Cond.any()))
    var done = store[].apply_batch(txns^)
    for i in range(len(done)):
        if not done[i].is_ok():
            raise Error("a raw row did not commit")


def put_raw[S: Store](store: ArcPointer[S], key: String, value: List[UInt8]) raises:
    """Writes the raw `value` under `key`, unconditionally."""
    var done = store[].txn(Txn().put(key.copy(), value.copy(), Cond.any()))
    if not done.is_ok():
        raise Error("a raw write did not commit")


def ends(rowset: EndedRead) -> List[UInt64]:
    """The end of each row read."""
    var out = List[UInt64]()
    for i in range(len(rowset.rows)):
        out.append(rowset.rows[i].actual_end)
    return out^


def ends_of(rows: List[EndedRow]) -> List[UInt64]:
    """The end of each row."""
    var out = List[UInt64]()
    for i in range(len(rows)):
        out.append(rows[i].actual_end)
    return out^


def all_rows[S: Store](store: ArcPointer[S]) raises -> EndedRead:
    """Every row of the history."""
    try:
        return EndedHistory(store).range(0, UInt64.MAX, 100_000)
    except e:
        raise Error(String(e))


def many(n: UInt64) -> List[EndedRow]:
    """`n` rows ending at 1 to `n`, each its own allocation."""
    var out = List[EndedRow]()
    for end in range(1, Int(n) + 1):
        out.append(bare(UInt64(end), "r" + String(end)))
    return out^


def on_host(end: UInt64, id: String, host: Optional[String]) -> EndedRow:
    """A row named `id`, ending at `end`, booked on `host` when one is given."""
    var out = bare(end, id)
    if host:
        out.host = Optional[HostId](host_id(host.value()))
    return out^


def query(after: Optional[EndedKey], limit: Int) -> EndedQuery:
    """The query of every row, `limit` to a page, after `after`."""
    return EndedQuery(
        after=after.copy(),
        from_ms=0,
        before_ms=Optional[UInt64](),
        host=Optional[HostId](),
        id=Optional[AllocationId](),
        limit=limit,
    )


def key_of(end: UInt64, id: String) -> EndedKey:
    """The key of the row named `id` that ended at `end`."""
    return EndedKey(ended_at_ms=end, id=alloc(id))


def reads_as(bytes: List[UInt8], want: EndedRow) -> Bool:
    """Whether `bytes` decode to exactly `want`."""
    try:
        return decode(bytes) == want
    except:
        return False


def fails_as(bytes: List[UInt8], want: EndedRowError) -> Bool:
    """Whether `bytes` fail to decode with exactly `want`."""
    try:
        _ = decode(bytes)
    except e:
        return e == want
    return False


def decoded(bytes: List[UInt8]) raises -> EndedRow:
    """The row `bytes` decode to; raises when they do not."""
    try:
        return decode(bytes)
    except e:
        raise Error(String(e))
