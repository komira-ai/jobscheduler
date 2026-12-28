# The wait for room in the worker's queue (`WorkerHandle.wait_room`), the poller's wait after a
# delivery found the queue full: it ends with true once the lifecycle took an order more than the
# caller saw, or ended, and with false when its limit passed with neither. The fake runtime holds
# the lifecycle inside a create while the test fills the queue. The progress waits are bounded by
# the fake's hang guard on the machine's clock, never by a measured time; the limit that passes is
# 0 on a manual clock.
#
# Catches: a wait that ends with true while the queue is still full (the poller would offer its
# held messages again at once, and again), a wait that misses the lifecycle taking orders (the
# held messages would wait out the limit), and a wait that outlives a worker that ended.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock, MonotonicClock

from js_agent_core.fake import FAKE_GUARD_NS, FakeChecks, FakeRuntime, FakeWorker, boot, fresh_config, job_start, reply_of
from js_agent_core.worker import QUEUE, Handoff


def test_the_wait_for_room_ends_when_the_lifecycle_takes_an_order_or_ends() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var handle = worker.handle()
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1), "the worker is inside the first create")
    for i in range(QUEUE):
        assert_true(worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Full)
    var seen = handle.taken()
    assert_false(handle.wait_room(seen, 0, clock), "no order was taken and the limit passed")
    assert_equal(handle.taken(), seen)
    fake.release_creates()
    assert_true(handle.wait_room(seen, FAKE_GUARD_NS, MonotonicClock()), "the lifecycle took the queued orders")
    assert_true(handle.taken() > seen)
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) != Handoff.Full, "the wait ended on room")
    worker.shutdown()
    assert_true(handle.wait_room(handle.taken(), 0, clock), "a worker that ended ends the wait")


def main() raises:
    test_the_wait_for_room_ends_when_the_lifecycle_takes_an_order_or_ends()
    print("test_worker_room: PASS")
