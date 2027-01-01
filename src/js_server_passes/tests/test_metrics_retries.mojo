# =============================================================================
# test_metrics_retries.mojo: what the agent side counts of retries
# (`js_job_retries_total` by how the attempt ended and
# `js_job_attempts_exhausted_total` for an end that retries with no attempt
# left), with the start failures and the lost jobs beside them. A server over
# fake agents on one manual clock that only a test moves.
#
# The port of the tests of crates/js-lease-server/src/metrics/retry_tests.rs:
# `a_retry_counts_by_how_the_attempt_ended_and_not_as_an_end`,
# `the_last_attempts_end_counts_the_end_and_the_exhausted_attempts_once`,
# `an_end_that_retries_nothing_counts_no_exhausted_attempts` and
# `a_job_with_no_policy_counts_each_requeue_as_a_retry_and_its_last_loss_as_exhausted`.
#
# Differences from the Rust tests: the recorder is read from its text; the
# rig's tick is the job pass and the registry's advance, with no placement, so
# a job a retry queued again is placed by the test (`JobStore.place`) where
# Rust's tick places it; a `Duration` is a number of nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import FARM_REQUEUES, JobId, JobSpec, JobState, StartFailure
from js_server_metrics import Recorder
from js_types import HostId
from js_wire import Ack, HeldState, Outcome

from js_server_passes.limits import JobLimits
from js_server_passes.testing import booked_share, placed, spec
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_metrics import BACKOFF_NS, expect, hello_again, remove_host, retrying, text_of
from js_server_passes.testing_pass import MINUTE, SECOND, agent_beat
from js_server_passes.testing_rig import PassRig

comptime _STEP: UInt64 = 10 * SECOND
"""How long a round of beats steps the clock: below the registry's grace
(15 s)."""

comptime _HOST_REFUSAL = "vm-unavailable"
"""The agent's code of a start it refused for a cause of the host."""


def _hosts() raises -> PassRig:
    """A server with two hosts registered, `host-a` and `host-b`."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    rig.register("host-b", True)
    return rig^


def _f(
    no_capacity: Int, start_timeout: Int, exclusive_not_ready: Int, agent_refused: Int, input_unavailable: Int
) -> List[Int]:
    """The start failures counted, by code in the order they are written."""
    var out = List[Int]()
    out.append(no_capacity)
    out.append(start_timeout)
    out.append(exclusive_not_ready)
    out.append(agent_refused)
    out.append(input_unavailable)
    return out^


def _counted(
    recorder: Recorder, start_failed: Int, host_lost: Int, exhausted: Int, failures: List[Int], lost: Int
) raises:
    """Asserts what `recorder` counted: the retries of the outcomes these tests
    make (`start-failed`, `host-lost`), exhausted attempts, start failures by
    code (`no-capacity`, `start-timeout`, `exclusive-not-ready`,
    `agent-refused`, `input-unavailable`), and lost jobs; the other outcomes of
    a retry are counted none."""
    var text = text_of(recorder)
    expect(text, 'js_job_retries_total{outcome="start-failed"} ' + String(start_failed))
    expect(text, 'js_job_retries_total{outcome="host-lost"} ' + String(host_lost))
    expect(text, 'js_job_retries_total{outcome="memory"} 0')
    expect(text, 'js_job_retries_total{outcome="host-memory"} 0')
    expect(text, "js_job_attempts_exhausted_total " + String(exhausted))
    var codes = List[String]()
    codes.append("no-capacity")
    codes.append("start-timeout")
    codes.append("exclusive-not-ready")
    codes.append("agent-refused")
    codes.append("input-unavailable")
    for i in range(len(codes)):
        var line = 'js_job_start_failures_total{code="' + codes[i] + '"} ' + String(failures[i])
        expect(text, line)
    expect(text, "js_jobs_lost_total " + String(lost))


def _start(mut rig: PassRig, id: String, host: String, var job: JobSpec) raises -> JobId:
    """Records the job `id` with `job` and places it on `host`."""
    rig.placer.hold(HostId.new(host))
    return placed(rig.jobs[], id, host, job^, booked_share())[0].id.copy()


def _walk(mut rig: PassRig, mut agent: FakeAgent, id: JobId, running: Bool) raises:
    """Walks the placed job `id` through the beats of `agent`: the start is
    taken, then the job is listed as starting, or as running when `running`."""
    agent_beat(rig, agent)
    if running:
        agent.run(String(id.as_str()))
    agent_beat(rig, agent)


def _refuse(mut rig: PassRig, mut agent: FakeAgent, id: JobId, code: String) raises:
    """The agent refuses the start of `id` with `code` and the beat that lists
    the refusal is taken."""
    agent.end_naming(String(id.as_str()), Outcome.FailedToStart, None, Optional[String](code))
    agent_beat(rig, agent)


def _wait(mut rig: PassRig, total_ns: UInt64, mut a: FakeAgent, mut b: FakeAgent) raises:
    """Moves the clock on by `total_ns`, in rounds of at most `_STEP`: each
    round advances the clock, runs a tick, and has each agent beat and take its
    reply."""
    var left = total_ns
    while left > 0:
        var step = _STEP
        if left < step:
            step = left
        left -= step
        rig.advance(step)
        rig.tick()
        agent_beat(rig, a)
        agent_beat(rig, b)


def _place_on(mut rig: PassRig, id: JobId, host: String) raises:
    """Places the queued job `id` on `host`, as the tick's pass over the queue
    does in Rust."""
    rig.placer.hold(HostId.new(host))
    _ = rig.jobs[].place(id, HostId.new(host), booked_share())


def test_a_retry_counts_by_how_the_attempt_ended_and_not_as_an_end() raises:
    """A retry is counted by how its attempt ended, and nothing else: a start
    the agent refused for a cause of its host counts one `start-failed`
    retry, and a host that says hello again without listing the job one
    `host-lost` retry. Neither is counted as the end a job that does not retry
    makes (no start failure, no lost job), and neither as an exhausted
    attempt."""
    var rig = _hosts()
    var a = FakeAgent("host-a")
    var b = FakeAgent("host-b")
    var recorder = rig.server.metrics.recorder()
    _counted(recorder, 0, 0, 0, _f(0, 0, 0, 0, 0), 0)

    var refused = _start(rig, "job-refused", "host-a", retrying(3))
    _walk(rig, a, refused, False)
    _refuse(rig, a, refused, _HOST_REFUSAL)
    assert_true(rig.job(refused).state == JobState.Queued)
    _counted(recorder, 1, 0, 0, _f(0, 0, 0, 0, 0), 0)

    var lost = _start(rig, "job-lost", "host-b", retrying(3))
    _walk(rig, b, lost, True)
    assert_true(rig.job(lost).state == JobState.Running)
    hello_again(rig, "host-b")
    assert_true(rig.job(lost).state == JobState.Queued)
    _counted(recorder, 1, 1, 0, _f(0, 0, 0, 0, 0), 0)


def test_the_last_attempts_end_counts_the_end_and_the_exhausted_attempts_once() raises:
    """The end of a job whose last attempt ended in a way that retries counts
    the end as any end and the exhausted attempts once, and counts no retry: a
    start refused for a cause of the host at attempt 2 of 2 counts one
    `agent-refused` start failure and one exhausted attempt beside the retry of
    attempt 1, and the agent listing the result again counts nothing more; a
    host lost at attempt 1 of 1 counts one lost job and one exhausted attempt;
    a start that timed out counts one `start-timeout` failure and one exhausted
    attempt for the job with no attempt left and one retry, no failure and no
    exhausted attempt for the job with attempts left."""
    # A start refused at the last attempt.
    var rig = _hosts()
    var a = FakeAgent("host-a")
    var b = FakeAgent("host-b")
    var recorder = rig.server.metrics.recorder()
    var id = _start(rig, "job-twice", "host-a", retrying(2))
    _walk(rig, a, id, False)
    _refuse(rig, a, id, _HOST_REFUSAL)
    _counted(recorder, 1, 0, 0, _f(0, 0, 0, 0, 0), 0)
    _wait(rig, BACKOFF_NS + 2 * _STEP, a, b)
    _place_on(rig, id, "host-b")
    assert_equal(Int(rig.job(id).attempt.number()), 2)
    agent_beat(rig, b)
    _refuse(rig, b, id, _HOST_REFUSAL)
    assert_true(rig.job(id).state == JobState.failed_to_start(StartFailure.AgentRefused))
    _counted(recorder, 1, 0, 1, _f(0, 0, 0, 1, 0), 0)
    # The agent lists the result again: nothing is counted again.
    var allocation = String(rig.allocation(id).allocation_id)
    b.hold(String(id.as_str()), allocation, HeldState.ExitedUnacked)
    b.end_naming(String(id.as_str()), Outcome.FailedToStart, None, Optional[String](_HOST_REFUSAL))
    var again = rig.beat(b)
    assert_true(again.job_acks[0].ack == Ack.Duplicate)
    _counted(recorder, 1, 0, 1, _f(0, 0, 0, 1, 0), 0)

    # A host lost at the last attempt.
    var lost_rig = _hosts()
    var lost_agent = FakeAgent("host-a")
    var lost_recorder = lost_rig.server.metrics.recorder()
    var once = _start(lost_rig, "job-once", "host-a", retrying(1))
    _walk(lost_rig, lost_agent, once, True)
    hello_again(lost_rig, "host-a")
    assert_true(lost_rig.job(once).state == JobState.Lost)
    _counted(lost_recorder, 0, 0, 1, _f(0, 0, 0, 0, 0), 1)

    # A host the provider reads absent, at the last attempt and with attempts
    # left.
    var gone = _hosts()
    var gone_a = FakeAgent("host-a")
    var gone_b = FakeAgent("host-b")
    var gone_recorder = gone.server.metrics.recorder()
    var out = _start(gone, "job-out", "host-a", retrying(1))
    var more = _start(gone, "job-more", "host-b", retrying(3))
    _walk(gone, gone_a, out, True)
    _walk(gone, gone_b, more, True)
    remove_host(gone, "host-a")
    gone.tick()
    assert_true(gone.job(out).state == JobState.Lost)
    _counted(gone_recorder, 0, 0, 1, _f(0, 0, 0, 0, 0), 1)
    remove_host(gone, "host-b")
    gone.tick()
    assert_true(gone.job(more).state == JobState.Queued)
    _counted(gone_recorder, 0, 1, 1, _f(0, 0, 0, 0, 0), 1)

    # A start that timed out, at the last attempt and with attempts left.
    var slow = _hosts()
    var slow_agent = FakeAgent("host-a")
    var slow_recorder = slow.server.metrics.recorder()
    var last = _start(slow, "job-last", "host-a", retrying(1))
    var left = _start(slow, "job-left", "host-a", retrying(3))
    _walk(slow, slow_agent, last, False)
    _walk(slow, slow_agent, left, False)
    slow.advance(15 * MINUTE + SECOND)
    slow.tick()
    assert_true(slow.job(last).state == JobState.failed_to_start(StartFailure.StartTimeout))
    assert_true(slow.job(left).state == JobState.Queued)
    _counted(slow_recorder, 1, 0, 1, _f(0, 1, 0, 0, 0), 0)


def test_an_end_that_retries_nothing_counts_no_exhausted_attempts() raises:
    """An end that never retries counts no exhausted attempt: a job with no
    retry policy whose start is refused for a cause of the job
    (`invalid-job`), a job with a policy whose start is refused for the same
    cause and one that exits non-zero, and a job with a policy whose cancel was
    asked for and whose host is then lost. The start refusals are counted as
    start failures, the lost job as lost, and no retry or exhausted attempt is
    counted for any."""
    var rig = _hosts()
    var a = FakeAgent("host-a")
    var recorder = rig.server.metrics.recorder()
    var refused = JobState.failed_to_start(StartFailure.AgentRefused)

    var plain = _start(rig, "job-plain", "host-a", spec(None))
    _walk(rig, a, plain, False)
    _refuse(rig, a, plain, "invalid-job")
    assert_true(rig.job(plain).state == refused)
    _counted(recorder, 0, 0, 0, _f(0, 0, 0, 1, 0), 0)

    var fault = _start(rig, "job-fault", "host-a", retrying(3))
    _walk(rig, a, fault, False)
    _refuse(rig, a, fault, "invalid-job")
    assert_true(rig.job(fault).state == refused)
    _counted(recorder, 0, 0, 0, _f(0, 0, 0, 2, 0), 0)

    var exits = _start(rig, "job-exits", "host-a", retrying(3))
    _walk(rig, a, exits, True)
    a.end(String(exits.as_str()), Outcome.Failed, Optional[Int32](3))
    agent_beat(rig, a)
    assert_true(rig.job(exits).state == JobState.Failed)
    _counted(recorder, 0, 0, 0, _f(0, 0, 0, 2, 0), 0)

    var cancelled = _start(rig, "job-cancelled", "host-a", retrying(3))
    _walk(rig, a, cancelled, True)
    _ = rig.jobs[].request_cancel(cancelled)
    hello_again(rig, "host-a")
    assert_true(rig.job(cancelled).state == JobState.Lost)
    _counted(recorder, 0, 0, 0, _f(0, 0, 0, 2, 0), 1)


def test_a_job_with_no_policy_counts_each_requeue_as_a_retry_and_its_last_loss_as_exhausted() raises:
    """A job with no retry policy that the farm loses (its host read absent) is
    counted as a `host-lost` retry each time it is requeued, up to
    `FARM_REQUEUES` times, with no lost job and no exhausted attempt; and its
    next loss ends it, counted as one lost job and one exhausted attempt."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    var a = FakeAgent("host-a")
    var recorder = rig.server.metrics.recorder()
    var id = _start(rig, "job-bare", "host-a", spec(None))
    _walk(rig, a, id, True)
    remove_host(rig, "host-a")
    for round in range(1, Int(FARM_REQUEUES) + 1):
        rig.tick()
        assert_true(rig.job(id).state == JobState.Queued, "round " + String(round))
        _counted(recorder, 0, round, 0, _f(0, 0, 0, 0, 0), 0)
        _place_on(rig, id, "host-a")
    rig.tick()
    assert_true(rig.job(id).state == JobState.Lost)
    _counted(recorder, 0, Int(FARM_REQUEUES), 1, _f(0, 0, 0, 0, 0), 1)


def main() raises:
    test_a_retry_counts_by_how_the_attempt_ended_and_not_as_an_end()
    test_the_last_attempts_end_counts_the_end_and_the_exhausted_attempts_once()
    test_an_end_that_retries_nothing_counts_no_exhausted_attempts()
    test_a_job_with_no_policy_counts_each_requeue_as_a_retry_and_its_last_loss_as_exhausted()
    print("test_metrics_retries: PASS")
