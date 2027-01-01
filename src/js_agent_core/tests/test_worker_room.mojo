# The wait for room in the worker's queue (`WorkerHandle.wait_room`), the dispatch poller's wait
# after a delivery found the queue full. The fake runtime holds the lifecycle inside a create while
# the test fills the queue to its limit. The wait answers true once the lifecycle has taken an order
# more than the caller saw, or has ended, and false when its limit passed with neither. Every limit
# is on a manual clock: a limit of 0 has passed when the wait begins, a longer one passes only when
# the test moves the clock, and a wait whose clock the test does not move ends only on the
# lifecycle's signal. Nothing sleeps.
#
# `wait_room` reads its clock once for its deadline, then looks at the count, then waits on the
# worker's signal, and that wait reads the clock again before it sleeps. A `SeamClock` marks that
# second reading, so another thread makes room, or moves the clock, at a point of the wait the test
# chooses: held at the mark (after the look, before the sleep), or once the mark has passed.
#
# Catches: a wait that answers true while the queue is still full (the poller would offer its held
# messages again at once, and again), as one does when an order counts as taken only after the
# lifecycle acted on it rather than when it left the queue, a wait that misses the lifecycle taking
# orders (the held messages would wait out the limit), one that loses the signal given between its
# look at the count and its sleep, one that misses the signal given while it sleeps, one that
# outlives its limit, and one that outlives a worker that ended.

from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from clock import ManualClock, MonotonicClock

from js_agent_core.fake import (
    FAKE_GUARD_NS,
    FakeChecks,
    FakeRuntime,
    FakeWorker,
    SeamClock,
    boot,
    fresh_config,
    job_start,
    reply_of,
)
from js_agent_core.poller import ROOM_WAIT_NS
from js_agent_core.worker import QUEUE, Handoff, WorkerHandle

comptime START_NS: UInt64 = UInt64(1) << 50
comptime THE_SLEEP: Int = 2
"""The reading of `wait_room`'s clock that its wait takes just before it sleeps."""


def _full(fake: FakeRuntime, mut worker: FakeWorker, clock: ManualClock) raises:
    """Holds the lifecycle inside a create and fills the queue to its limit;
    then takes the signal the lifecycle gave when the first order left the
    queue, which no one waited for, so the next wait sleeps until a new
    one."""
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1), "the worker is inside the first create")
    for i in range(QUEUE):
        assert_true(worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Full, "the queue is at its limit")
    var handle = worker.handle()
    assert_false(handle.wait_room(handle.taken(), 0, clock), "a wait of nothing takes the kept signal")


def test_an_order_counts_as_taken_once_it_left_the_queue() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    assert_equal(handle.taken(), 0)
    _full(fake, worker, clock)
    # The lifecycle is inside the create of the first order, which left the queue; the queue
    # holds the rest. Counting the first order only once its batch is done would make a wait
    # given this count answer true at that batch's end, with the queue still full.
    assert_equal(handle.taken(), 1, "the order the lifecycle is acting on has left the queue")
    fake.release_creates()
    assert_true(worker.settle())
    assert_equal(handle.taken(), UInt64(QUEUE + 2), "every order, the settle's too, left the queue")
    worker.shutdown()


def test_no_room_by_the_limit_is_false() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker, clock)
    var seen = handle.taken()
    assert_false(handle.wait_room(seen, 0, clock), "no order was taken by the limit")
    assert_equal(handle.taken(), seen)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Full, "the queue is still full")
    fake.release_creates()
    worker.shutdown()


struct _Advance(ThreadBody):
    """Moves the manual clock by `by_ns` while the wait is held at the
    mark, then lets it go on."""

    var time: ManualClock
    var clock: SeamClock
    var by_ns: UInt64
    var reached: Bool

    def __init__(out self, time: ManualClock, clock: SeamClock, by_ns: UInt64):
        self.time = time.copy()
        self.clock = clock.copy()
        self.by_ns = by_ns
        self.reached = False

    def run(mut self) raises:
        self.reached = self.clock.wait_reached()
        self.time.advance_ns(self.by_ns)
        self.clock.resume()


def test_no_room_by_a_nonzero_limit_is_false() raises:
    var fake = FakeRuntime()
    var time = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), time), time, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker, time)
    var seen = handle.taken()
    var clock = SeamClock(time, THE_SLEEP, hold=True)
    var advance = NamedThread[_Advance](String("advance"), _Advance(time, clock, ROOM_WAIT_NS))
    assert_false(handle.wait_room(seen, ROOM_WAIT_NS, clock), "the limit passed with the queue still full")
    assert_true(advance.join().reached, "the clock moved while the wait was under way")
    assert_equal(time.now_ns(), START_NS + ROOM_WAIT_NS)
    assert_equal(handle.taken(), seen)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Full, "the queue is still full")
    fake.release_creates()
    worker.shutdown()


def test_room_made_before_the_wait_is_true() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker, clock)
    var seen = handle.taken()
    fake.release_creates()
    assert_true(handle.wait_room(seen, ROOM_WAIT_NS, clock), "the lifecycle took the queued orders")
    assert_true(handle.taken() > seen)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Taken, "the wait ended on room")
    worker.shutdown()


struct _MakeRoom(ThreadBody):
    """While the wait is held at the mark, after its look at the count and
    before its sleep, releases the held creates and waits until the
    lifecycle has taken orders past `seen`; then lets the wait go on."""

    var fake: FakeRuntime
    var clock: SeamClock
    var handle: WorkerHandle
    var seen: UInt64
    var reached: Bool
    var made: Bool

    def __init__(out self, fake: FakeRuntime, clock: SeamClock, var handle: WorkerHandle, seen: UInt64):
        self.fake = fake.copy()
        self.clock = clock.copy()
        self.handle = handle^
        self.seen = seen
        self.reached = False
        self.made = False

    def run(mut self) raises:
        self.reached = self.clock.wait_reached()
        self.fake.release_creates()
        # The count moves on the lifecycle's thread; this one looks until it has, within the
        # fake's hang guard on the machine's clock.
        var `guard` = MonotonicClock()
        var deadline = `guard`.now_ns() + FAKE_GUARD_NS
        while self.handle.taken() == self.seen and `guard`.now_ns() < deadline:
            pass
        self.made = self.handle.taken() != self.seen
        self.clock.resume()


def test_room_made_between_the_check_and_the_wait_is_true() raises:
    var fake = FakeRuntime()
    var time = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), time), time, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker, time)
    var seen = handle.taken()
    var clock = SeamClock(time, THE_SLEEP, hold=True)
    var maker = NamedThread[_MakeRoom](String("make-room"), _MakeRoom(fake, clock, worker.handle(), seen))
    # The manual clock never reaches the limit: only the signal the lifecycle gave before the
    # sleep began ends this wait.
    assert_true(handle.wait_room(seen, ROOM_WAIT_NS, clock), "room made between the look and the sleep ends the wait")
    var made = maker.join()
    assert_true(made.reached, "the room was made at the mark")
    assert_true(made.made, "the lifecycle took orders before the wait slept")
    assert_equal(time.now_ns(), START_NS, "the clock never moved")
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Taken, "the wait ended on room")
    worker.shutdown()


struct _Release(ThreadBody):
    """Once the wait has passed the mark, so that it sleeps or is about to,
    releases the held creates from another thread."""

    var fake: FakeRuntime
    var clock: SeamClock
    var reached: Bool

    def __init__(out self, fake: FakeRuntime, clock: SeamClock):
        self.fake = fake.copy()
        self.clock = clock.copy()
        self.reached = False

    def run(mut self) raises:
        self.reached = self.clock.wait_reached()
        self.fake.release_creates()


def test_room_made_while_waiting_is_true() raises:
    var fake = FakeRuntime()
    var time = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), time), time, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker, time)
    var seen = handle.taken()
    var clock = SeamClock(time, THE_SLEEP, hold=False)
    var release = NamedThread[_Release](String("release"), _Release(fake, clock))
    # The manual clock never reaches the limit: only the lifecycle's signal ends this wait.
    assert_true(handle.wait_room(seen, ROOM_WAIT_NS, clock), "room made during the wait ends it")
    assert_true(release.join().reached, "the room was made once the wait was under way")
    assert_true(clock.reached())
    assert_equal(time.now_ns(), START_NS, "the clock never moved")
    assert_true(handle.taken() > seen)
    worker.shutdown()


def test_a_worker_that_ended_ends_the_wait() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    worker.shutdown()
    assert_true(handle.wait_room(handle.taken(), ROOM_WAIT_NS, clock), "a worker that ended ends the wait")


def main() raises:
    test_an_order_counts_as_taken_once_it_left_the_queue()
    test_no_room_by_the_limit_is_false()
    test_no_room_by_a_nonzero_limit_is_false()
    test_room_made_before_the_wait_is_true()
    test_room_made_between_the_check_and_the_wait_is_true()
    test_room_made_while_waiting_is_true()
    test_a_worker_that_ended_ends_the_wait()
    print("test_worker_room: PASS")
