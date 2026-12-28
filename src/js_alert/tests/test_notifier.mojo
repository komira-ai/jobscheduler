# =============================================================================
# test_notifier.mojo: the queue between the passes and the sink, and the
# delivery loop a caller runs on a thread of its own.
#
# The port of the three inline tests of crates/js-alert/src/notifier.rs:
# `alerts_are_delivered_once_again_after_a_return_and_after_a_refusal`,
# `a_blocked_sink_does_not_block_the_pass_and_a_full_queue_drops_the_oldest`
# and `a_panicking_sink_is_a_refusal_and_the_thread_survives` (the last is not
# ported: Mojo has no `catch_unwind`, and a sink answers a failure by raising
# `SinkError`, which `test_sink.mojo` and the first test here cover).
#
# komira has no detached thread, so the `Notifier` is the queue and the caller
# runs the delivery: `deliver_one`, `deliver_all` on its own thread (a program
# that ticks by hand), or `run_delivery` on a thread of `fork_join`, ended by
# `close`. The tests that run two threads wait on progress events (an atomic
# the sink sets, the notifier's own `wait_idle`), never on time.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from atomic_alias import AtomicI64
from fork_join import ForkJoinBody, fork_join

from js_alert import Alert, AlertSink, FakeSink, Notifier, SinkError
from js_types import TextMap

comptime _SEC: UInt64 = 1_000_000_000
comptime _HOUR: UInt64 = 3600 * _SEC
# A bound on the spins of a thread that waits for a progress event, so a defect
# fails the test instead of hanging it.
comptime _SPINS: Int = 200_000_000


def _secs(n: Int) -> UInt64:
    return UInt64(n) * _SEC


def _holding(keys: List[String]) -> TextMap:
    var found = TextMap()
    for key in keys:
        _ = found.insert(key, "about " + key)
    return found^


def _sort(mut keys: List[String]):
    for i in range(1, len(keys)):
        var j = i
        while j > 0 and keys[j] < keys[j - 1]:
            var held = keys[j].copy()
            keys[j] = keys[j - 1].copy()
            keys[j - 1] = held^
            j -= 1


def _step(mut notifier: Notifier, mut sink: FakeSink, at: Int, keys: List[String]) raises:
    notifier.observe(_secs(at), _holding(keys))
    _ = notifier.deliver_all(sink)


def _assert_keys(got: List[String], *expected: String) raises:
    assert_equal(len(got), len(expected))
    for i in range(len(expected)):
        assert_equal(got[i], expected[i])


def test_alerts_are_delivered_once_again_after_a_return_and_after_a_refusal() raises:
    """The whole path with the fake sink: an alert is delivered once however many
    passes follow, once more after it clears and returns, and a refused one is
    sent again after the wait."""
    var sink = FakeSink()
    var notifier = Notifier(_HOUR, 8)
    _step(notifier, sink, 0, ["a"])
    _step(notifier, sink, 1, ["a"])
    _step(notifier, sink, 2, ["a"])
    _assert_keys(sink.keys(), "a")
    _step(notifier, sink, 3, [])
    _step(notifier, sink, 4, ["a"])
    _assert_keys(sink.keys(), "a", "a")

    sink.refuse_next(1)
    _step(notifier, sink, 10, ["b"])
    _step(notifier, sink, 11, ["b"])
    _assert_keys(sink.keys(), "a", "a")
    _step(notifier, sink, 16, ["b"])
    _step(notifier, sink, 17, ["b"])
    _assert_keys(sink.keys(), "a", "a", "b")


def test_a_pass_only_queues_and_the_caller_delivers() raises:
    """`observe` hands nothing to the sink; `deliver_one` sends the oldest queued
    alert and says whether there was one, `deliver_all` sends the rest and
    counts them."""
    var sink = FakeSink()
    var notifier = Notifier(_HOUR, 8)
    notifier.observe(_secs(0), _holding(["a", "b", "c"]))
    assert_equal(len(sink.sent()), 0)
    assert_equal(notifier.pending(), 3)
    assert_true(notifier.deliver_one(sink))
    _assert_keys(sink.keys(), "a")
    assert_equal(notifier.pending(), 2)
    assert_equal(notifier.deliver_all(sink), 2)
    _assert_keys(sink.keys(), "a", "b", "c")
    assert_equal(notifier.pending(), 0)
    assert_false(notifier.deliver_one(sink))
    assert_equal(notifier.deliver_all(sink), 0)


def test_a_full_queue_drops_the_oldest_and_it_comes_back_after_the_wait() raises:
    """A queue of two that is given four alerts drops the two oldest, counts them,
    answers them as refused, and sends them again after the retry wait."""
    var sink = FakeSink()
    var notifier = Notifier(_HOUR, 2)
    notifier.observe(_secs(0), _holding(["a", "b", "c", "d"]))
    assert_equal(notifier.dropped(), 2)
    assert_equal(notifier.pending(), 2)
    _ = notifier.deliver_all(sink)
    _assert_keys(sink.keys(), "c", "d")
    # The two dropped were answered as refused: due again 5 s after this pass.
    notifier.observe(_secs(1), _holding(["a", "b", "c", "d"]))
    assert_equal(notifier.pending(), 0)
    notifier.observe(_secs(10), _holding(["a", "b", "c", "d"]))
    _ = notifier.deliver_all(sink)
    _assert_keys(sink.keys(), "c", "d", "a", "b")
    assert_equal(notifier.dropped(), 2)


def test_a_queue_of_no_capacity_holds_one_alert() raises:
    """A capacity of zero is read as one: the newest alert stays, the older is
    dropped."""
    var sink = FakeSink()
    var notifier = Notifier(_HOUR, 0)
    notifier.observe(_secs(0), _holding(["a", "b"]))
    assert_equal(notifier.dropped(), 1)
    _ = notifier.deliver_all(sink)
    _assert_keys(sink.keys(), "b")


def test_a_refused_send_is_answered_at_the_next_pass() raises:
    """The sink's refusal is read by the next pass, which sets the wait from that
    pass's own time: nothing is due at that pass, and the alert is due 5 s later."""
    var sink = FakeSink()
    sink.refuse_next(1)
    var notifier = Notifier(_HOUR, 8)
    _step(notifier, sink, 0, ["a"])
    assert_equal(len(sink.sent()), 0)
    _step(notifier, sink, 100, ["a"])
    assert_equal(len(sink.sent()), 0)
    _step(notifier, sink, 105, ["a"])
    _assert_keys(sink.keys(), "a")


# =============================================================================
# Two threads
# =============================================================================


struct _GateState(Movable):
    var entered: AtomicI64
    var open: AtomicI64
    var taken: FakeSink

    def __init__(out self):
        self.entered = AtomicI64(Int64(0))
        self.open = AtomicI64(Int64(0))
        self.taken = FakeSink()


struct _Gated(AlertSink, Copyable):
    """A sink that holds every send until its gate opens, and then takes it."""

    var state: ArcPointer[_GateState]

    def __init__(out self):
        self.state = ArcPointer(_GateState())

    def __init__(out self, *, copy: Self):
        self.state = copy.state

    def send(mut self, alert: Alert) raises SinkError:
        _ = self.state[].entered.fetch_add(Int64(1))
        var spins = 0
        while self.state[].open.load() == Int64(0):
            spins += 1
            if spins > _SPINS:
                raise SinkError("the gate never opened")
        var taken = self.state[].taken.copy()
        taken.send(alert)

    def open_gate(self):
        _ = self.state[].open.fetch_add(Int64(1))

    def entered(self) -> Int:
        return Int(self.state[].entered.load())


struct _BlockedSinkDuet(ForkJoinBody):
    """Thread 0 passes while thread 1 is held inside the sink."""

    var notifier: Notifier
    var sink: _Gated

    def __init__(out self, notifier: Notifier, sink: _Gated):
        self.notifier = notifier.copy()
        self.sink = sink.copy()

    def run(self, tid: Int) raises:
        var notifier = self.notifier.copy()
        var sink = self.sink.copy()
        if tid == 1:
            notifier.run_delivery(sink)
            return
        notifier.observe(_secs(0), _holding(["a"]))
        var spins = 0
        while sink.entered() == 0:
            spins += 1
            if spins > _SPINS:
                raise Error("the delivery thread never reached the sink")
        # `a` is inside the sink; the queue is empty. Three more alerts into a
        # queue of two: the oldest of them is dropped, and the pass returns
        # while the sink is still shut.
        notifier.observe(_secs(1), _holding(["a", "b", "c", "d"]))
        assert_equal(notifier.dropped(), 1)
        assert_equal(sink.entered(), 1)
        sink.open_gate()
        notifier.wait_idle()
        assert_equal(notifier.pending(), 0)
        notifier.close()


def test_a_blocked_sink_does_not_block_the_pass_and_a_full_queue_drops_the_oldest() raises:
    """With the delivery thread held inside the sink, a pass still returns; a full
    queue drops the oldest and counts it; once the sink opens the dropped alert
    is answered as refused and sent again after the wait."""
    var sink = _Gated()
    var notifier = Notifier(_HOUR, 2)
    var duet = _BlockedSinkDuet(notifier, sink)
    fork_join(duet, 2)
    _ = duet^
    assert_equal(notifier.dropped(), 1)
    var kept = notifier.copy()
    kept.observe(_secs(2), _holding(["a", "b", "c", "d"]))
    kept.observe(_secs(10), _holding(["a", "b", "c", "d"]))
    var taken = sink.state[].taken.copy()
    _ = kept.deliver_all(taken)
    var keys = taken.keys()
    _sort(keys)
    assert_equal(len(keys), 4)
    _assert_keys(keys, "a", "b", "c", "d")


struct _DrainDuet(ForkJoinBody):
    """Thread 1 delivers until closed; thread 0 passes, then closes at once."""

    var notifier: Notifier
    var sink: FakeSink

    def __init__(out self, notifier: Notifier, sink: FakeSink):
        self.notifier = notifier.copy()
        self.sink = sink.copy()

    def run(self, tid: Int) raises:
        var notifier = self.notifier.copy()
        var sink = self.sink.copy()
        if tid == 1:
            notifier.run_delivery(sink)
            return
        notifier.observe(_secs(0), _holding(["a", "b", "c"]))
        notifier.close()


def test_closing_lets_the_delivery_thread_finish_what_is_queued() raises:
    """`close` ends `run_delivery` only after the queue is empty: all three
    alerts reach the sink in order, whichever thread got there first."""
    var sink = FakeSink()
    var notifier = Notifier(_HOUR, 8)
    var duet = _DrainDuet(notifier, sink)
    fork_join(duet, 2)
    _ = duet^
    _assert_keys(sink.keys(), "a", "b", "c")
    assert_equal(notifier.pending(), 0)


def test_a_delivery_loop_started_after_close_returns_at_once() raises:
    """A closed notifier with nothing queued ends `run_delivery` without waiting."""
    var sink = FakeSink()
    var notifier = Notifier(_HOUR, 8)
    notifier.close()
    notifier.run_delivery(sink)
    assert_equal(len(sink.sent()), 0)


def main() raises:
    test_alerts_are_delivered_once_again_after_a_return_and_after_a_refusal()
    test_a_pass_only_queues_and_the_caller_delivers()
    test_a_full_queue_drops_the_oldest_and_it_comes_back_after_the_wait()
    test_a_queue_of_no_capacity_holds_one_alert()
    test_a_refused_send_is_answered_at_the_next_pass()
    test_a_blocked_sink_does_not_block_the_pass_and_a_full_queue_drops_the_oldest()
    test_closing_lets_the_delivery_thread_finish_what_is_queued()
    test_a_delivery_loop_started_after_close_returns_at_once()
    print("test_notifier: PASS")
