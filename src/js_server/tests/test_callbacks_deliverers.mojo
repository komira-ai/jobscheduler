# =============================================================================
# test_callbacks_deliverers.mojo: the delivery threads of a server
# (js_server.callbacks: `Deliverers`, `THREADS`, `IDLE_NS`, `SEND_LIMIT_NS`).
#
# Step J31 of docs/design/mojo-jobscheduler.md. The port of
# `the_threads_deliver_what_becomes_due_and_stop` of
# crates/js-lease-server/src/callbacks_tests.rs and of the module's own rules
# (crates/js-lease-server/src/callbacks.rs: `Gate::next`, `Deliverers::start`,
# `Deliverers::stop`). The Rust deliverers are 8 std threads; these are 8
# threads named `js-callbacks`, because a delivery makes blocking HTTP and
# store calls, which the runtime's worker tasks never do.
#
# No test reads the real clock or sleeps. The idle wait of a thread is on a
# `ManualClock`, so it ends only when the test moves the clock, wakes the
# thread or stops it; the test waits for explicit progress (`wait_passes`, the
# number of passes the threads have made, which a thread counts after it read
# the clock for its idle deadline) and a send that holds until the test
# releases it.
# The cases:
#   * the constants: 8 threads, a send limit of 10 s, an idle wait of 1 s;
#   * a thread that waited (idle an hour, a wake the only way out) delivers
#     what became due once woken, and passes again at once after a pass that
#     claimed, so it makes a pass that finds nothing; the delivery is
#     counted;
#   * an idle thread waits for its idle time on the clock: nothing is
#     delivered while the clock stands still, and the moving of the clock by
#     the idle time ends the wait with no wake;
#   * a start of the 8 threads makes 8 named threads, each a pass of its own,
#     and a stop with nothing in flight ends and joins them all, each having
#     made one pass;
#   * a stop asked while a send is in flight lets the send finish and its
#     answer be recorded, makes no further pass, and the join waits for it.
#
# Not ported, with the reason: the Rust `Drop` (a server dropped without its
# stop ends its threads and waits for none) is not observable without a join
# or a race on time; the loopback receiver of the Rust test is the fake send
# (the request's bytes are js_callback's tests).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_callback import CallbackUrl
from js_jobs.callback import (
    CallbackClaim,
    CallbackKey,
    CallbackState,
    CallbackStatus,
    JobCallback,
)
from js_jobs.ids import InstanceId, RandomIds
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs_suite import Interfere, full_spec, signing_key
from js_state import Fake, Flaw
from js_types import CallbackAnswer, JobId
from sync import Condvar

from js_server.callbacks import (
    CallbackSend,
    Deliverers,
    IDLE_NS,
    SEND_LIMIT_NS,
    THREADS,
)

comptime _SEC: UInt64 = 1_000_000_000
comptime _HOUR_NS: UInt64 = 3600 * _SEC
comptime _START_NS: UInt64 = 1_000_000 * _SEC
comptime _Store = Interfere[Fake]
comptime _Jobs = JobStore[_Store, RandomIds]
comptime _Threads = Deliverers[_Store, RandomIds, _Send, ManualClock]


struct _Rig(Movable):
    """The job tables on a manual clock, and the clock."""

    var clock: ManualClock
    var jobs: ArcPointer[_Jobs]

    def __init__(out self) raises:
        var clock = ManualClock()
        clock.advance_ns(_START_NS)
        var store = ArcPointer[_Store](
            _Store(Fake.with_flaw(clock, Flaw.NONE))
        )
        var jobs = ArcPointer[_Jobs](_Jobs.new(store.copy(), RandomIds()))
        self.clock = clock^
        self.jobs = jobs^

    def ended(self, id: String) raises -> JobId:
        """Records the job `id` with a callback and ends it by a cancel, so
        its callback is due now."""
        var spec = full_spec()
        spec.callback = Optional[JobCallback](
            JobCallback(
                url=String("https://hooks.test/x"),
                key=CallbackKey.Key(signing_key()),
                deadline_seconds=Optional[UInt32](3600),
            )
        )
        var made = self.jobs[].insert_queued(
            NewJob(
                id=Optional[JobId](JobId.parse(id)),
                spec=spec^,
                priority=0,
                client=None,
            )
        )
        var job = made.record.id.copy()
        _ = self.jobs[].request_cancel(job)
        return job^

    def state(self, id: JobId) raises -> CallbackState:
        """Where the callback of `id` stands."""
        var found = self.jobs[].callback_status(id)
        assert_true(Bool(found), "a callback")
        return found.take().state


struct _Shared(Movable):
    """What the sends count, and the two signals of a send that holds."""

    var count: Int
    var hold: Bool
    var entered: Condvar
    var release: Condvar

    def __init__(out self, hold: Bool):
        self.count = 0
        self.hold = hold
        self.entered = Condvar()
        self.release = Condvar()


struct _Send(CallbackSend, Copyable, Movable):
    """A send that answers delivered and counts its calls; one that holds
    says it entered and waits until the test releases it."""

    var shared: ArcPointer[_Shared]

    def __init__(out self, hold: Bool = False):
        self.shared = ArcPointer[_Shared](_Shared(hold))

    def send(
        mut self, url: CallbackUrl, claim: CallbackClaim, timestamp: UInt64
    ) -> CallbackAnswer:
        self.shared[].count += 1
        if self.shared[].hold:
            self.shared[].entered.notify()
            # A clock nobody moves and no limit: only the release ends it.
            var never = ManualClock()
            _ = self.shared[].release.wait_until(never, UInt64.MAX)
        return CallbackAnswer.Delivered()


def _start(
    rig: _Rig, send: _Send, threads: Int, idle_ns: UInt64
) raises -> _Threads:
    return _Threads.start(
        rig.jobs.copy(),
        send.copy(),
        InstanceId("server-a"),
        threads,
        idle_ns,
        rig.clock.copy(),
    )


def test_the_constants_are_eight_threads_ten_seconds_and_one_second() raises:
    """Asserts a server runs 8 delivery threads, a try may take 10 s and a
    thread that found nothing waits 1 s. Catches a changed fixed number."""
    assert_equal(THREADS, 8)
    assert_equal(SEND_LIMIT_NS, UInt64(10_000_000_000))
    assert_equal(IDLE_NS, UInt64(1_000_000_000))


def test_the_threads_deliver_what_becomes_due_once_woken_and_stop() raises:
    """Asserts a thread that waited (an hour, so only a wake or the stop ends
    it) tries a callback that became due once woken, and passes again at once
    after a pass that claimed (the first pass found nothing, the woken pass
    claimed, and one that found nothing followed at once: three in all), and that the stop returns the passes
    made once each has ended. Catches threads that never look again, that
    wait after a pass that claimed, a wake that is lost, and a stop that does
    not end them."""
    var rig = _Rig()
    var send = _Send()
    var threads = _start(rig, send, 1, _HOUR_NS)
    threads.wait_passes(1)
    var id = rig.ended("th-1")
    threads.wake()
    threads.wait_passes(3)
    assert_true(rig.state(id) == CallbackState.Delivered)
    assert_equal(send.shared[].count, 1)
    var counts = threads.counts()
    assert_equal(counts.delivered(), UInt64(1))
    assert_equal(counts.failed(), UInt64(0))
    assert_equal(threads^.stop(), UInt64(3))


def test_an_idle_thread_waits_for_its_idle_time_on_the_clock() raises:
    """Asserts a thread whose pass found nothing waits its idle time on the
    clock it was given: with the clock standing still a callback that became
    due is not tried (the thread has made its one pass), and moving the clock
    by the idle time, with no wake, ends the wait and delivers it. Catches an
    idle wait on the machine's time and an idle thread that polls."""
    var rig = _Rig()
    var send = _Send()
    var threads = _start(rig, send, 1, IDLE_NS)
    threads.wait_passes(1)
    var id = rig.ended("idle-1")
    assert_equal(threads.passes(), UInt64(1))
    assert_equal(send.shared[].count, 0)
    rig.clock.advance_ns(IDLE_NS)
    threads.wait_passes(3)
    assert_true(rig.state(id) == CallbackState.Delivered)
    assert_equal(send.shared[].count, 1)
    assert_equal(threads^.stop(), UInt64(3))


def test_a_start_makes_eight_named_threads_and_a_stop_joins_them_all() raises:
    """Asserts a start of `THREADS` threads makes 8 threads named
    `js-callbacks`, each making one pass that finds nothing, and that the
    stop, with the clock standing still so every thread is in its idle wait,
    ends and joins all 8, the passes made being exactly 8. Catches a stop that
    leaves a thread in its wait, and a count of threads other than 8."""
    var rig = _Rig()
    var send = _Send()
    var threads = _start(rig, send, THREADS, IDLE_NS)
    assert_equal(threads.thread_count(), 8)
    assert_equal(threads.name(), "js-callbacks")
    threads.wait_passes(8)
    assert_equal(send.shared[].count, 0)
    assert_equal(threads^.stop(), UInt64(8))


def test_a_stop_lets_the_try_in_flight_finish_and_makes_no_other() raises:
    """Asserts a stop asked while a send is in flight ends the thread only
    after the send returned and its answer was recorded (delivered, counted),
    that the thread then makes no further pass (one pass in all), and that
    the join returns once it has ended. Catches a stop that abandons the try
    in flight, one that does not wait for it, and a pass after the stop."""
    var rig = _Rig()
    var send = _Send(hold=True)
    var id = rig.ended("stop-1")
    var threads = _start(rig, send, 1, IDLE_NS)
    var unused = ManualClock()
    _ = send.shared[].entered.wait_until(unused, UInt64.MAX)
    threads.request_stop()
    send.shared[].release.notify()
    var counts = threads.counts()
    assert_equal(threads^.stop(), UInt64(1))
    assert_true(rig.state(id) == CallbackState.Delivered)
    assert_equal(send.shared[].count, 1)
    assert_equal(counts.delivered(), UInt64(1))


def main() raises:
    test_the_constants_are_eight_threads_ten_seconds_and_one_second()
    test_the_threads_deliver_what_becomes_due_once_woken_and_stop()
    test_an_idle_thread_waits_for_its_idle_time_on_the_clock()
    test_a_start_makes_eight_named_threads_and_a_stop_joins_them_all()
    test_a_stop_lets_the_try_in_flight_finish_and_makes_no_other()
    print("test_callbacks_deliverers: PASS")
