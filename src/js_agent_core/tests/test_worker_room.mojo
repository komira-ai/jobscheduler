# The wait for room in the worker's queue (`WorkerHandle.wait_room`), the dispatch poller's wait
# after a delivery found the queue full. The fake runtime holds the lifecycle inside a create while
# the test fills the queue to its limit. The wait answers true once the lifecycle has taken an order
# more than the caller saw, or has ended, and false when its limit passed with neither. Every limit
# is on a manual clock: a limit of 0 has passed when the wait begins, and a longer one never passes,
# so those waits end only on the lifecycle's signal. Nothing sleeps.
#
# Catches: a wait that answers true while the queue is still full (the poller would offer its held
# messages again at once, and again), a wait that misses the lifecycle taking orders (the held
# messages would wait out the limit), one that misses the signal given while it waits, and one that
# outlives a worker that ended.

from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.named_thread import NamedThread, ThreadBody
from clock import ManualClock

from js_agent_core.fake import FakeChecks, FakeRuntime, FakeWorker, boot, fresh_config, job_start, reply_of
from js_agent_core.poller import ROOM_WAIT_NS
from js_agent_core.worker import QUEUE, Handoff

comptime START_NS: UInt64 = UInt64(1) << 50


def _full(fake: FakeRuntime, mut worker: FakeWorker) raises:
    """Holds the lifecycle inside a create and fills the queue to its limit."""
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1), "the worker is inside the first create")
    for i in range(QUEUE):
        assert_true(worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Full, "the queue is at its limit")


def test_no_room_by_the_limit_is_false() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker)
    var seen = handle.taken()
    assert_false(handle.wait_room(seen, 0, clock), "no order was taken by the limit")
    assert_equal(handle.taken(), seen)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Full, "the queue is still full")
    fake.release_creates()
    worker.shutdown()


def test_room_made_before_the_wait_is_true() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker)
    var seen = handle.taken()
    fake.release_creates()
    assert_true(handle.wait_room(seen, ROOM_WAIT_NS, clock), "the lifecycle took the queued orders")
    assert_true(handle.taken() > seen)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Taken, "the wait ended on room")
    worker.shutdown()


struct _Release(ThreadBody):
    """Releases the held creates from another thread, while the test's
    thread waits for room."""

    var fake: FakeRuntime

    def __init__(out self, fake: FakeRuntime):
        self.fake = fake.copy()

    def run(mut self) raises:
        self.fake.release_creates()


def test_room_made_while_waiting_is_true() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=START_NS)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    _full(fake, worker)
    var seen = handle.taken()
    var release = NamedThread[_Release](String("release"), _Release(fake))
    # The manual clock never reaches the limit: only the lifecycle's signal ends this wait.
    assert_true(handle.wait_room(seen, ROOM_WAIT_NS, clock), "room made during the wait ends it")
    _ = release.join()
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
    test_no_room_by_the_limit_is_false()
    test_room_made_before_the_wait_is_true()
    test_room_made_while_waiting_is_true()
    test_a_worker_that_ended_ends_the_wait()
    print("test_worker_room: PASS")
