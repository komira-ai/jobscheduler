# The worker's bounded order queue, ported from crates/js-agent/src/worker/delivery.rs and the
# queue tests of crates/js-agent/tests/agent/jobs/worker.rs and worker_queue.rs: one lifecycle
# thread takes orders from a queue of 16; a reply that finds the queue full is refused at once and
# never waits; the orders queued behind the one the thread was busy with are all taken before one
# step. The fake runtime holds a create while the test fills the queue; every wait here is for an
# event the worker reports (a create entered, an order settled), bounded by a hang guard, never a
# measured time.
#
# Catches: a delivery that blocks on a full queue (the session's thread would wait on the
# lifecycle), a queue that grows past 16, a worker that steps once per order instead of once per
# batch, and a whole-node question the full queue refused that is still taken as queued, so it is
# never asked again.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.exclusive import Quiet
from js_agent_core.fake import FakeChecks, FakeRuntime, FakeWorker, boot, fresh_config, job_start, reply_of
from js_agent_core.worker import QUEUE, Handoff
from js_wire import Ack, Command, HeartbeatReply, JobResultAck


def test_a_full_queue_refuses_the_next_reply_without_waiting() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1), "the worker is inside the first create")
    for i in range(QUEUE):
        assert_true(
            worker.try_deliver(reply_of(job_start("q" + String(i), "a"))) == Handoff.Taken,
            "an order fits the queue while the worker is busy",
        )
    assert_true(worker.try_deliver(reply_of(job_start("over", "a"))) == Handoff.Full)
    fake.release_creates()
    assert_true(worker.settle(), "the worker took every queued order")
    assert_equal(fake.launches("r1"), 1)
    assert_equal(fake.launches("over"), 0)
    worker.shutdown()


def test_the_orders_queued_behind_an_order_are_taken_before_one_step() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(worker.settle())
    fake.hold_creates()
    assert_true(worker.try_deliver(reply_of(job_start("r2", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1))
    var polls = fake.polls_of("r1")
    for _ in range(3):
        assert_true(worker.try_deliver(HeartbeatReply()) == Handoff.Taken)
    fake.release_creates()
    assert_true(worker.settle())
    # One step for the order in hand and one for the three behind it and the settle: one step
    # per order would poll r1 five times.
    assert_true(fake.polls_of("r1") - polls <= 3, "the queued orders were taken in one batch")
    worker.shutdown()


def test_a_worker_that_ended_refuses_deliveries_and_settles_nothing() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    worker.shutdown()
    assert_true(worker.ended())
    assert_true(worker.try_deliver(HeartbeatReply()) == Handoff.Gone)
    assert_false(worker.settle())


def _whole(var commands: List[Command], var acks: List[JobResultAck]) -> HeartbeatReply:
    return HeartbeatReply(commands=commands^, exclusive=String("whole"), job_acks=acks^)


def test_a_whole_node_question_refused_by_a_full_queue_is_asked_again() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(_whole(List[Command](), List[JobResultAck]())) == Handoff.Taken)
    assert_true(worker.settle())
    fake.hold_creates()
    # This reply ends the hold and starts r1. The worker is held inside the create, so the
    # published snapshot still names `whole`, with no answer.
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(fake.wait_entered(1), "the worker is inside the create")
    for _ in range(QUEUE):
        assert_true(worker.try_deliver(_whole(List[Command](), List[JobResultAck]())) == Handoff.Taken)
    assert_equal(worker.snapshot().exclusive.value(), "whole")
    assert_true(worker.ask_prepare("whole") == Quiet.busy(), "a question the full queue refuses is busy")
    fake.release_creates()
    assert_true(worker.settle())
    assert_true(fake.exit("r1", 0))
    assert_true(worker.try_deliver(_whole(List[Command](), List[JobResultAck]())) == Handoff.Taken)
    assert_true(worker.settle())
    var acks = List[JobResultAck]()
    acks.append(JobResultAck("r1", Ack.Accepted))
    assert_true(worker.try_deliver(_whole(List[Command](), acks^)) == Handoff.Taken)
    assert_true(worker.settle())
    assert_equal(len(worker.snapshot().jobs), 0)
    assert_true(worker.ask_prepare("whole") == Quiet.busy(), "the refused question is not taken as queued")
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("whole") == Quiet.ready(), "the question asked again is answered")
    worker.shutdown()


def main() raises:
    test_a_full_queue_refuses_the_next_reply_without_waiting()
    test_the_orders_queued_behind_an_order_are_taken_before_one_step()
    test_a_worker_that_ended_refuses_deliveries_and_settles_nothing()
    test_a_whole_node_question_refused_by_a_full_queue_is_asked_again()
    print("test_worker_queue: PASS")
