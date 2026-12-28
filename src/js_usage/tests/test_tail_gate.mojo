# =============================================================================
# test_tail_gate.mojo: a second flush waits on the flush gate.
#
# The port of the inline test `a_second_flush_waits_on_the_gate_and_writes_what_
# the_first_put_back` of crates/js-usage/src/tail.rs. The test holds the sink's
# `flushing` lock, as a flush whose write is under way does, and starts a second
# flush on another thread (komira's `fork_join`, two threads: thread 0 flushes,
# thread 1 plays the first flush). Thread 1 waits for the progress event "the
# second flush has started", checks the event "the second flush returned" is not
# set, puts back a delta, and releases the gate.
#
# Differences from the Rust test: the Rust gate counts its waiters, so the test
# there sees the second flush wait. The gate of the Mojo sink is a spin lock with
# no count, so "the second flush is parked on the gate" cannot be observed without
# timing, and the test does not race a clock. It asserts what the gate decides,
# whatever the schedule: with the gate, the second flush cannot return before the
# release, so when it returns the put-back delta is already in its sight and it
# writes it (`TailFlush.Written`, nothing pending, `backfilled` of 1 stored);
# without the gate, the second flush would find nothing pending whenever it ran
# before the put-back and return `Idle`.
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
    var returned_at_release: AtomicI64
    var result: AtomicI64

    def __init__(out self):
        self.started = AtomicI64(Int64(0))
        self.returned = AtomicI64(Int64(0))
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
            # The first flush: it waits for the second to start, puts back a
            # delta and only then releases the gate.
            while events.started.load() == Int64(0):
                pass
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
    # The second flush had not returned when the gate was released.
    assert_equal(events.returned_at_release.load(), Int64(0))
    # It wrote what was put back while it was held.
    assert_equal(events.result.load(), Int64(1), msg="the flush wrote (Written)")
    assert_true(sink.pending() == TailDelta())
    assert_equal(sink.load().backfilled, UInt64(1))
    # The gate is free again: a flush with nothing waiting is idle.
    assert_true(sink.flush() == TailFlush.Idle)


def main() raises:
    test_a_second_flush_waits_on_the_gate_and_writes_what_the_first_put_back()
    print("test_tail_gate: PASS")
