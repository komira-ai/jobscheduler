# =============================================================================
# test_tail_gate.mojo: a second flush waits on the flush gate.
#
# The port of the inline test `a_second_flush_waits_on_the_gate_and_writes_what_
# the_first_put_back` of crates/js-usage/src/tail.rs. The test holds the sink's
# `flushing` lock, as a flush whose write is under way does, and starts a second
# flush on another thread (komira's `fork_join`, two threads: thread 0 flushes,
# thread 1 plays the first flush). The cell counts the flushes waiting on the
# lock (`TailCell.waiting`, the Rust gate's `waiting`). Thread 1 spins until
# that count is 1, or the second flush has returned, which only happens when the
# gate does not hold it. It records whether the second flush had returned, puts
# back a delta, and releases the gate.
#
# The test asserts: the second flush was counted among the waiters and had not
# returned when the gate was released; it then wrote what was put back
# (`TailFlush.Written`, nothing pending, `backfilled` of 1 stored); and the
# count of waiters is back to 0. Without the gate the second flush returns
# `Idle` before the put-back, is never counted waiting, and the test fails.
#
# Difference from the Rust test: the Rust test waits on a condition variable for
# the count to change; here thread 1 spins on the atomic count. The test reads no
# clock.
#
# Catches: flushes that overlap, so a final flush returns with nothing written
# while an earlier one still holds counts it then puts back.
# =============================================================================

from std.memory import Pointer
from std.testing import assert_equal, assert_true

from atomic_alias import AtomicI64
from fork_join import ForkJoinBody, fork_join

from js_usage import StoreTailSink, TailDelta, TailFlush, TailSink
from js_usage.testkit import fresh_fake
from js_state import Fake


def _edges() -> List[Int64]:
    var edges = List[Int64]()
    for e in [-300_000, -60_000, -10_000, 0, 10_000, 60_000, 300_000]:
        edges.append(Int64(e))
    return edges^


struct _Events(Movable):
    """The progress events the two threads tell each other, and the flush's
    result."""

    var started: AtomicI64
    var returned: AtomicI64
    var waiting_at_release: AtomicI64
    var returned_at_release: AtomicI64
    var result: AtomicI64

    def __init__(out self):
        self.started = AtomicI64(Int64(0))
        self.returned = AtomicI64(Int64(0))
        self.waiting_at_release = AtomicI64(Int64(-1))
        self.returned_at_release = AtomicI64(Int64(-1))
        self.result = AtomicI64(Int64(-1))


struct _Pair[so: Origin[mut=False], eo: Origin[mut=True]](ForkJoinBody):
    var sink: Pointer[StoreTailSink[Fake], Self.so]
    var events: Pointer[_Events, Self.eo]

    def __init__(
        out self,
        sink: Pointer[StoreTailSink[Fake], Self.so],
        events: Pointer[_Events, Self.eo],
    ):
        self.sink = sink
        self.events = events

    def run(self, tid: Int) raises:
        ref sink = self.sink[]
        ref events = self.events[]
        if tid == 0:
            # The second flush: it announces itself, then flushes.
            _ = events.started.fetch_add(Int64(1))
            var flushed = sink.flush()
            if flushed == TailFlush.Written:
                _ = events.result.fetch_add(Int64(2))  # -1 -> 1
            else:
                _ = events.result.fetch_add(Int64(1))  # -1 -> 0 (Idle)
            _ = events.returned.fetch_add(Int64(1))
        else:
            # The first flush: it waits until the second is counted among the
            # waiters on the gate (or has returned, which the gate forbids),
            # puts back a delta and only then releases the gate.
            while (
                sink.cell()[].waiting.load() != Int64(1)
                and events.returned.load() == Int64(0)
            ):
                pass
            events.waiting_at_release.store(sink.cell()[].waiting.load())
            events.returned_at_release.store(events.returned.load())
            var back = TailDelta()
            back.backfilled = 1
            sink.add(back)
            sink.cell()[].flushing.unlock()


def test_a_second_flush_waits_on_the_gate_and_writes_what_the_first_put_back() raises:  # (ported)
    var store = fresh_fake()
    var sink = StoreTailSink[Fake](store, _edges())
    sink.cell()[].flushing.lock()
    var events = _Events()
    var pair = _Pair(Pointer(to=sink), Pointer(to=events))
    fork_join(pair, 2)
    # The second flush was counted waiting, and had not returned, when the gate
    # was released.
    assert_equal(events.waiting_at_release.load(), Int64(1))
    assert_equal(events.returned_at_release.load(), Int64(0))
    # It wrote what was put back while it was held.
    assert_equal(events.result.load(), Int64(1), msg="the flush wrote (Written)")
    assert_true(sink.pending() == TailDelta())
    assert_equal(sink.load().backfilled, UInt64(1))
    assert_equal(sink.cell()[].waiting.load(), Int64(0))
    # The gate is free again: a flush with nothing waiting is idle.
    assert_true(sink.flush() == TailFlush.Idle)


def main() raises:
    test_a_second_flush_waits_on_the_gate_and_writes_what_the_first_put_back()
    print("test_tail_gate: PASS")
