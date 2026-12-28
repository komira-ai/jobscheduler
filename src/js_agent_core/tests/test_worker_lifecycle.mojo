# The worker over the fake runtime, ported from crates/js-agent/tests/agent/jobs/worker.rs: what it
# publishes for the session (the jobs it holds, their results until acknowledged, the containers of an
# earlier process held at start), how a closed worker drains (no start taken, stops still acted on),
# `stop_all`, the capped log lines and the whole-node question asked through it. Waits are for the
# worker's settle answer, bounded by a hang guard, never a measured time.
#
# Catches: a result unpublished before its acknowledgement, a closed worker that still starts jobs or
# stops nothing, a stop-all that leaves a run, a line buffer that grows without bound or drops lines
# silently, and a readiness answer given for a lease the host is not held for.

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_agent_core.checks import CheckFinding
from js_agent_core.exclusive import Quiet
from js_agent_core.fake import (
    FakeChecks,
    FakeRuntime,
    FakeWorker,
    boot,
    fresh_config,
    job_start,
    reply_of,
)
from js_agent_core.worker import Handoff
from js_wire import Ack, Command, HeartbeatReply, HeldState, JobResultAck, Outcome
from js_wire.refusal import HOST_STOP


def test_a_result_stays_published_until_it_is_acknowledged() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(worker.settle())
    var snap = worker.snapshot()
    assert_equal(len(snap.jobs), 1)
    assert_true(snap.jobs[0].state == HeldState.Running)
    assert_true(fake.exit("r1", 0))
    assert_true(worker.try_deliver(HeartbeatReply()) == Handoff.Taken)
    assert_true(worker.settle())
    snap = worker.snapshot()
    assert_equal(len(snap.jobs), 1)
    assert_true(snap.jobs[0].state == HeldState.ExitedUnacked)
    assert_true(Bool(snap.jobs[0].result))
    assert_true(snap.jobs[0].result.value().outcome == Outcome.Succeeded)
    assert_equal(fake.alive(), 0)
    var acks = List[JobResultAck]()
    acks.append(JobResultAck("r1", Ack.Accepted))
    assert_true(worker.try_deliver(HeartbeatReply(job_acks=acks^)) == Handoff.Taken)
    assert_true(worker.settle())
    assert_equal(len(worker.snapshot().jobs), 0)
    worker.shutdown()


def test_the_containers_of_an_earlier_process_are_held_at_start() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var config = fresh_config()
    var first = FakeWorker.start(boot(config, fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(first.try_deliver(reply_of(job_start("kept", "a"))) == Handoff.Taken)
    assert_true(first.settle())
    first.shutdown()
    var second = FakeWorker.start(boot(config, fake, FakeChecks(), clock), clock, UInt64.MAX)
    var snap = second.snapshot()
    assert_equal(len(snap.jobs), 1)
    assert_equal(snap.jobs[0].job_id, "kept")
    assert_true(snap.jobs[0].state == HeldState.Running)
    assert_equal(fake.launches("kept"), 1)
    second.shutdown()


def test_a_closed_worker_takes_no_start_and_still_stops() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(worker.settle())
    _ = worker.take_lines()
    worker.close()
    var commands = List[Command]()
    commands.append(Command.job_stop("r1"))
    commands.append(Command.job_start(job_start("r2", "a")))
    assert_true(worker.try_deliver(HeartbeatReply(commands=commands^)) == Handoff.Taken)
    assert_true(worker.settle())
    assert_equal(fake.launches("r2"), 0)
    var lines = worker.take_lines()
    var said = False
    for line in lines:
        if line == "draining: the start of job r2 is not taken":
            said = True
    assert_true(said, "the worker says it did not take the start")
    var snap = worker.snapshot()
    assert_equal(len(snap.jobs), 1)
    assert_true(snap.jobs[0].result.value().outcome == Outcome.Killed)
    worker.shutdown()


def test_stop_all_stops_every_run() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    var commands = List[Command]()
    commands.append(Command.job_start(job_start("r1", "a")))
    commands.append(Command.job_start(job_start("r2", "a")))
    assert_true(worker.try_deliver(HeartbeatReply(commands=commands^)) == Handoff.Taken)
    assert_true(worker.settle())
    worker.stop_all()
    assert_true(worker.settle())
    var snap = worker.snapshot()
    assert_equal(len(snap.jobs), 2)
    for job in snap.jobs:
        var result = job.result.value().copy()
        assert_true(result.outcome == Outcome.Killed)
        assert_equal(result.detail.value(), String(HOST_STOP))
    assert_equal(fake.launches("r1"), 1)
    assert_equal(fake.launches("r2"), 1)
    worker.shutdown()


def test_lines_over_the_cap_are_counted() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    _ = worker.take_lines()
    var commands = List[Command]()
    for _ in range(300):
        commands.append(Command.job_start(job_start("", "a")))
    assert_true(worker.try_deliver(HeartbeatReply(commands=commands^)) == Handoff.Taken)
    assert_true(worker.settle())
    var lines = worker.take_lines()
    assert_equal(len(lines), 257)
    assert_equal(lines[0], "44 log line(s) were dropped")
    assert_equal(len(worker.take_lines()), 0)
    worker.shutdown()


def test_the_whole_node_question_is_answered_for_the_held_lease_only() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(HeartbeatReply(exclusive=String("whole"))) == Handoff.Taken)
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("other") == Quiet.busy(), "a question about another lease is busy")
    assert_true(worker.ask_prepare("whole") == Quiet.busy(), "the first question is queued, not waited for")
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("whole") == Quiet.ready(), "the answer is published once taken")
    assert_true(worker.ask_prepare("other") == Quiet.busy(), "an answer is never given for another lease")
    worker.shutdown()


def _held_whole(var acks: List[JobResultAck]) -> HeartbeatReply:
    return HeartbeatReply(job_acks=acks^, exclusive=String("whole"))


def test_a_busy_whole_node_answer_is_asked_again() raises:
    var fake = FakeRuntime()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(reply_of(job_start("r1", "a"))) == Handoff.Taken)
    assert_true(worker.settle())
    assert_true(worker.try_deliver(_held_whole(List[JobResultAck]())) == Handoff.Taken)
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("whole") == Quiet.busy(), "the first question is queued")
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("whole") == Quiet.busy(), "the host is busy while the job is held")
    assert_true(fake.exit("r1", 0))
    assert_true(worker.try_deliver(_held_whole(List[JobResultAck]())) == Handoff.Taken)
    assert_true(worker.settle())
    var acks = List[JobResultAck]()
    acks.append(JobResultAck("r1", Ack.Accepted))
    assert_true(worker.try_deliver(_held_whole(acks^)) == Handoff.Taken)
    assert_true(worker.settle())
    assert_equal(len(worker.snapshot().jobs), 0)
    assert_equal(worker.snapshot().exclusive.value(), "whole")
    _ = worker.ask_prepare("whole")
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("whole") == Quiet.ready(), "a busy answer is asked again, and the quiet host is ready")
    worker.shutdown()


def test_an_answer_for_a_lease_that_ended_is_not_given_when_it_is_held_again() raises:
    var fake = FakeRuntime()
    var checks = FakeChecks()
    var clock = ManualClock(start_ns=UInt64(1) << 50)
    var worker = FakeWorker.start(boot(fresh_config(), fake, checks, clock), clock, UInt64.MAX)
    assert_true(worker.try_deliver(_held_whole(List[JobResultAck]())) == Handoff.Taken)
    assert_true(worker.settle())
    _ = worker.ask_prepare("whole")
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("whole") == Quiet.ready())
    assert_true(worker.try_deliver(HeartbeatReply()) == Handoff.Taken)
    assert_true(worker.settle())
    checks.find("whole", CheckFinding.found_residue("process-as-job-user", "pid 3"))
    assert_true(worker.try_deliver(_held_whole(List[JobResultAck]())) == Handoff.Taken)
    assert_true(worker.settle())
    assert_true(worker.ask_prepare("whole") == Quiet.busy(), "the answer of the lease that ended is dropped")
    assert_true(worker.settle())
    assert_equal(String(worker.ask_prepare("whole")), "unsafe: pid 3", "the checks run again for the new hold")
    worker.shutdown()


def main() raises:
    test_a_result_stays_published_until_it_is_acknowledged()
    test_the_containers_of_an_earlier_process_are_held_at_start()
    test_a_closed_worker_takes_no_start_and_still_stops()
    test_stop_all_stops_every_run()
    test_lines_over_the_cap_are_counted()
    test_the_whole_node_question_is_answered_for_the_held_lease_only()
    test_a_busy_whole_node_answer_is_asked_again()
    test_an_answer_for_a_lease_that_ended_is_not_given_when_it_is_held_again()
    print("test_worker_lifecycle: PASS")
