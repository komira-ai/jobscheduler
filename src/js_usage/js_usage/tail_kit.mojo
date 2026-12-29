# =============================================================================
# tail_kit.mojo: what the tail scenarios (`js_usage.tail_cases`,
# `js_usage.tail_cases_more`) and the tests of the tail counters share.
#
# Test support, part of the package for the reason `js_usage.testkit` is. The
# port of the helpers at the top of crates/js-usage/tests/tail_cases/mod.rs
# (`EDGES`, `OTHER`, `EDGES_KEY`, `STARTED`, `sink`, `every`, `one_backfill`,
# `totals`, `add_and_flush`, `row`, `edges_row`, `rows`).
#
# Differences from the Rust code: the edge lists are functions (`edges`,
# `other_edges`); a scenario that expects an error gets it from `flush_err` or
# `load_err`, which fail the scenario when the call does not fail.
# =============================================================================

from std.memory import ArcPointer

from js_state import Entry, Store

from .tail import (
    TAIL_PREFIX,
    TailDelta,
    TailFlush,
    TailSinkError,
    TailTotals,
)
from .tail_sink import StoreTailSink
from .testkit import Wrapped

# The key of the edges row.
comptime EDGES_KEY: String = "usage/tail/error_edges_ms"

# The key of the `started_on_marked` row.
comptime STARTED: String = "usage/tail/started_on_marked"


def edges() -> List[Int64]:
    """The edges the sinks under test count by (the edges the rows of an earlier
    release were bucketed by)."""
    var out = List[Int64]()
    out.append(-300_000)
    out.append(-60_000)
    out.append(-10_000)
    out.append(0)
    out.append(10_000)
    out.append(60_000)
    out.append(300_000)
    return out^


def other_edges() -> List[Int64]:
    """Edges other than `edges`."""
    var out = List[Int64]()
    for i in range(7):
        out.append(Int64(i) - 1)
    return out^


def bytes_of(*values: Int) -> List[UInt8]:
    """The bytes of `values`."""
    var out = List[UInt8]()
    for i in range(len(values)):
        out.append(UInt8(values[i]))
    return out^


def expect(ok: Bool, what: String) raises:
    """Fails the scenario with `what` when `ok` is not true."""
    if not ok:
        raise Error(what)


def sink[
    S: Store
](store: ArcPointer[Wrapped[S]]) -> StoreTailSink[Wrapped[S]]:
    """A tail sink over `store`, counting by `edges`."""
    return StoreTailSink[Wrapped[S]](store.copy(), edges())


def every() -> TailDelta:
    """A delta in which every counter differs, the sum negative."""
    var d = TailDelta()
    d.started_on_marked = 3
    d.backfilled = 2
    d.ended_estimated = 5
    d.ended_unestimated = 7
    d.error_sum_ms = -40_000
    for b in range(8):
        d.error_buckets[b] = UInt64(b + 1)
    return d^


def one_backfill() -> TailDelta:
    """One backfilled start."""
    var d = TailDelta()
    d.started_on_marked = 1
    d.backfilled = 1
    return d^


def totals(delta: TailDelta) -> TailTotals:
    """The totals of `delta` added to nothing."""
    var t = TailTotals()
    t.add(delta)
    return t^


def add_and_flush[S: Store](s: StoreTailSink[S], delta: TailDelta) raises:
    """Adds `delta` to `s` and flushes it, which must write."""
    s.add(delta)
    expect(s.flush() == TailFlush.Written, "the flush did not write")


def counter_row(version: UInt8, value: UInt64) -> List[UInt8]:
    """A counter row of version `version` holding `value`."""
    var out = List[UInt8]()
    out.append(version)
    for i in range(8):
        out.append(((value >> UInt64(8 * i)) & 0xFF).cast[DType.uint8]())
    return out^


def edges_row(values: List[Int64]) -> List[UInt8]:
    """The edges row for `values`."""
    var out = List[UInt8]()
    out.append(1)
    out.append(UInt8(len(values)))
    for i in range(len(values)):
        var raw = values[i].cast[DType.uint64]()
        for j in range(8):
            out.append(((raw >> UInt64(8 * j)) & 0xFF).cast[DType.uint8]())
    return out^


def rows[S: Store](store: ArcPointer[Wrapped[S]]) raises -> List[Entry]:
    """Every tail row, as stored."""
    return store[].scan_prefix(TAIL_PREFIX)


def value_of(held: List[Entry], key: String) -> Optional[List[UInt8]]:
    """The bytes stored under `key` among `held`, if it is there."""
    for i in range(len(held)):
        if held[i].key == key:
            return Optional[List[UInt8]](held[i].row.value.copy())
    return Optional[List[UInt8]]()


def same_rows(a: List[Entry], b: List[Entry]) -> Bool:
    """Whether `a` and `b` hold the same keys with the same bytes."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i].key != b[i].key or a[i].row.value != b[i].row.value:
            return False
    return True


def keys_of(held: List[Entry]) -> List[String]:
    """The keys of `held`, in order."""
    var out = List[String]()
    for i in range(len(held)):
        out.append(held[i].key.copy())
    return out^


def flush_err[S: Store](s: StoreTailSink[S]) raises -> TailSinkError:
    """The error `s.flush()` fails with; fails the scenario when it does not
    fail."""
    try:
        _ = s.flush()
    except e:
        return e^
    raise Error("the flush did not fail")


def load_err[S: Store](s: StoreTailSink[S]) raises -> TailSinkError:
    """The error `s.load()` fails with; fails the scenario when it does not
    fail."""
    try:
        _ = s.load()
    except e:
        return e^
    raise Error("the load did not fail")
