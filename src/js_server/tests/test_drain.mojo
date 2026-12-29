# =============================================================================
# test_drain.mojo: the server's drain (js_server.drain, js_server.server).
#
# The port of the request drain of crates/js-lease-server/src/listener.rs
# (`accept_all`: stop taking connections, wait up to `drain_timeout` for the
# ones open to give their slots back, then cut the rest) onto the requests the
# server runs as tasks of the work-stealing runtime. The cases:
#   * a drain waits for the requests running when it began, which finish, and
#     refuses a request that comes after it began;
#   * a drain whose time is up (a `drain_timeout` of 0, as the Rust case
#     `serve_returns_after_the_cut_connections_are_dropped`) counts the
#     request still running, which the stop then cuts: its task ends
#     cancelled, and it is no longer counted;
#   * a drain whose time is up returns only once a cut request that runs on
#     a thread of its own, as a connection does, has read the cut and given
#     its place back (the second, unbounded wait of `accept_all`, which
#     `serve_returns_after_the_cut_connections_are_dropped` asserts);
#   * a drain with nothing running returns at once, having cut nothing;
#   * a drain timeout too long to count in nanoseconds (`UInt64.MAX` ms, on a
#     clock that already reads past 0) waits without a limit for the running
#     request, which finishes, instead of wrapping to a deadline already past;
#   * each admitted request is counted until it ends, a request admitted
#     after the drain began is refused, and a wait whose time is up answers
#     with what is still running.
#
# No case reads the time or sleeps: the drain's deadline is on a
# `ManualClock`, and the requests finish when they see the drain begin (or,
# for the request on its own thread, the cut).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from atomic_alias import AtomicI64
from clock import ManualClock
from js_config.config import Limits
from js_state import Fake, Flaw, Store

from async_rt.runtime.io_lane import IoWork
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from async_rt.work_stealing.task_cell import (
    OUTCOME_CANCELLED,
    OUTCOME_DONE,
    StealableTask,
    TaskStep,
)
from js_server.drain import Drain, Running
from js_server.server import Server
from js_store.lane import DEFAULT_SESSIONS, StoreCall


struct _Counts(Movable):
    """How many requests finished."""

    var finished: AtomicI64

    def __init__(out self):
        self.finished = AtomicI64(Int64(0))


struct _Request(StealableTask):
    """A request in flight: it holds its place in the drain's count, yields
    until the drain begins, then finishes and lets its place go. A request
    that `holds` never finishes: only a stop ends it."""

    comptime Output = Int

    var running: Optional[Running]
    var drain: Drain
    var counts: ArcPointer[_Counts]
    var holds: Bool

    def __init__(
        out self,
        var running: Running,
        drain: Drain,
        counts: ArcPointer[_Counts],
        holds: Bool = False,
    ):
        self.running = Optional[Running](running^)
        self.drain = drain.copy()
        self.counts = counts
        self.holds = holds

    def step(mut self) -> TaskStep[Int]:
        if self.holds or not self.drain.draining():
            return TaskStep[Int].yielded()
        _ = self.counts[].finished.fetch_add(Int64(1))
        self.running = None
        return TaskStep[Int].done(1)

    def __deinit__(deinit self):
        pass


comptime _SPIN_CAP: Int = 1 << 36


struct _OwnThread(ThreadBody):
    """A request on a thread of its own, as a connection runs: it holds its
    place until it reads the cut, then counts itself finished and lets its
    place go. One that never sees the cut lets its place go and fails."""

    var running: Optional[Running]
    var drain: Drain
    var counts: ArcPointer[_Counts]

    def __init__(out self, var running: Running, drain: Drain, counts: ArcPointer[_Counts]):
        self.running = Optional[Running](running^)
        self.drain = drain.copy()
        self.counts = counts

    def run(mut self) raises:
        for _ in range(_SPIN_CAP):
            if self.drain.is_cut():
                _ = self.counts[].finished.fetch_add(Int64(1))
                self.running = None
                return
        self.running = None
        raise Error("the request never saw the cut")


struct _Call(StoreCall):
    def __init__(out self):
        pass

    def call[S: Store](mut self, store: S) raises:
        pass


struct _Work(IoWork):
    def __init__(out self):
        pass

    def run(mut self) raises:
        pass


comptime _Started = Server[_Request, Fake, _Call, _Work]


def _server(drain_timeout_ms: UInt64) raises -> _Started:
    var limits = Limits.default()
    limits.drain_timeout_ms = drain_timeout_ms
    return _Started(limits, Fake.with_flaw(ManualClock(), Flaw.NONE), DEFAULT_SESSIONS, Optional[Int](2))


def _admit(server: _Started) raises -> Running:
    var admitted = server.requests.admit()
    if not admitted:
        raise Error("the request was refused")
    return admitted.take()


def test_a_drain_finishes_the_running_requests_and_refuses_new_ones() raises:
    """Two requests run when the drain begins: the drain waits for both,
    which finish, cuts none, and a request after it began is refused."""
    var server = _server(UInt64(10000))
    var counts = ArcPointer(_Counts())
    var first = server.runtime.spawn(_Request(_admit(server), server.requests, counts))
    var second = server.runtime.spawn(_Request(_admit(server), server.requests, counts))
    assert_equal(server.requests.running(), 2)
    var cut = server.drain(ManualClock())
    assert_equal(cut, 0)
    assert_equal(counts[].finished.load(), Int64(2))
    assert_equal(server.requests.running(), 0)
    assert_true(server.requests.draining())
    assert_false(Bool(server.requests.admit()))
    var one = first^.join()
    assert_equal(one.kind(), OUTCOME_DONE)
    assert_equal(one.take_value(), 1)
    var two = second^.join()
    assert_equal(two.kind(), OUTCOME_DONE)
    _ = server^


def test_a_drain_whose_time_is_up_counts_the_request_still_running_which_is_cut() raises:
    """A drain timeout of 0 and a request that never finishes: the drain
    answers that one request still runs; the stop cuts it, its task ends
    cancelled, and it is no longer counted."""
    var server = _server(UInt64(0))
    var counts = ArcPointer(_Counts())
    var held = server.runtime.spawn(_Request(_admit(server), server.requests, counts, holds=True))
    var cut = server.drain(ManualClock())
    assert_equal(cut, 1)
    var outcome = held^.join()
    assert_equal(outcome.kind(), OUTCOME_CANCELLED)
    assert_equal(counts[].finished.load(), Int64(0))
    assert_equal(server.requests.running(), 0)
    _ = server^


def test_a_drain_returns_only_after_a_cut_request_gave_its_place_back() raises:
    """A drain timeout of 0 and a request on a thread of its own that ends
    only when it reads the cut: the drain answers that it cut one request,
    and returns only after that request counted itself finished and let its
    place go."""
    var server = _server(UInt64(0))
    var counts = ArcPointer(_Counts())
    var thread = NamedThread[_OwnThread]("js-test-cut", _OwnThread(_admit(server), server.requests, counts))
    assert_false(server.requests.is_cut())
    var cut = server.drain(ManualClock())
    assert_equal(cut, 1)
    assert_true(server.requests.is_cut())
    assert_equal(counts[].finished.load(), Int64(1))
    assert_equal(server.requests.running(), 0)
    _ = thread.join()
    _ = server^


def test_a_drain_with_nothing_running_returns_at_once() raises:
    """No request runs: the drain cuts nothing and refuses what comes after."""
    var server = _server(UInt64(10000))
    assert_equal(server.drain(ManualClock()), 0)
    assert_false(Bool(server.requests.admit()))


def test_a_drain_timeout_too_long_to_count_waits_for_the_running_request() raises:
    """A drain timeout of `UInt64.MAX` ms, and a clock that reads 5 s: the
    deadline does not wrap to one already past, so the drain waits for the
    running request, which finishes, and cuts nothing."""
    var server = _server(UInt64.MAX)
    var counts = ArcPointer(_Counts())
    var request = server.runtime.spawn(_Request(_admit(server), server.requests, counts))
    var clock = ManualClock(UInt64(5_000_000_000))
    assert_equal(server.drain(clock), 0)
    assert_equal(counts[].finished.load(), Int64(1))
    assert_equal(request^.join().kind(), OUTCOME_DONE)
    _ = server^


def test_each_admitted_request_is_counted_until_it_ends() raises:
    """Two admitted requests count 2; one ending leaves 1; once the drain
    began a new one is refused; a wait whose time is up answers 1, and the
    last ending leaves 0."""
    var drain = Drain()
    assert_false(drain.draining())
    var a = drain.admit()
    var b = drain.admit()
    assert_true(Bool(a))
    assert_true(Bool(b))
    assert_equal(drain.running(), 2)
    # Mojo ends a value after its last use, so each place is let go here,
    # explicitly, and not earlier.
    _ = a^
    assert_equal(drain.running(), 1)
    drain.begin()
    assert_true(drain.draining())
    assert_false(Bool(drain.admit()))
    assert_equal(drain.running(), 1)
    var clock = ManualClock()
    assert_equal(drain.finish(clock, UInt64(0)), 1)
    _ = b^
    assert_equal(drain.running(), 0)
    assert_equal(drain.finish(clock, UInt64(0)), 0)
    drain.begin()
    assert_true(drain.draining())
    assert_false(drain.is_cut())
    drain.cut()
    drain.cut()
    assert_true(drain.is_cut())


def main() raises:
    test_a_drain_finishes_the_running_requests_and_refuses_new_ones()
    test_a_drain_whose_time_is_up_counts_the_request_still_running_which_is_cut()
    test_a_drain_returns_only_after_a_cut_request_gave_its_place_back()
    test_a_drain_with_nothing_running_returns_at_once()
    test_a_drain_timeout_too_long_to_count_waits_for_the_running_request()
    test_each_admitted_request_is_counted_until_it_ends()
    print("test_drain: PASS")
