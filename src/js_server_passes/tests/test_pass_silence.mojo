# =============================================================================
# test_pass_silence.mojo: the jobs of a host silent past the server's limit.
#
# The port of the tests of crates/js-lease-server/src/job_pass_silence_tests.rs:
# `a_host_silent_past_the_limit_has_its_jobs_lost_and_told_to_stop_on_its_return`,
# `a_host_heard_within_the_limit_keeps_its_jobs_and_each_beat_restarts_the_count`,
# `silence_counts_from_the_first_pass_after_a_boot_and_after_a_failed_pass`,
# `a_host_without_the_silence_bound_is_silent_for_ten_limits_and_nothing_ends`
# and `a_host_is_ended_at_the_limit_its_welcome_carried`.
#
# A host whose agent reports `silence-bound` is told the server's limit in its
# welcome and the row keeps it; the pass ends the jobs of a host unheard for the
# limit as lost with the cause `host-silent`, their allocations moved to
# releasing, and only then; each beat restarts the count, and a server counts
# from its floor, the first reading after a boot or a failed pass.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; the
# job service answers no `host_silent_since_ms` (the registry's silence is not
# served by `js_job_service`), so that answer is asserted to stay none.
#
# Catches a limit shorter or longer than the row's, a jobs ended of a host heard
# within it, a count that does not restart on a beat or that counts from before
# the server's floor, a host that never said it counts its own silence ended, a
# lost job retried or its allocation freed with no host's word, and a stop not
# told to the host on its return.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    EndReason,
    JobId,
    JobSpec,
    JobState,
    LostCause,
)
from js_proto.job import JobState as WireState
from js_proto.job import LostCause as WireLostCause
from js_types import RetryPolicy

from js_server_passes.limits import DEFAULT_SILENCE_LIMIT_NS, JobLimits
from js_server_passes.testing import booked_share, placed, policy, spec
from js_server_passes.testing_agent import FakeAgent, starts, stops
from js_server_passes.testing_pass import MINUTE, SECOND, YEAR, api_get_job
from js_server_passes.testing_rig import PassRig

comptime _MARGIN: UInt64 = 10 * SECOND


def _limits() -> JobLimits:
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = YEAR
    limits.start_timeout_ns = YEAR
    return limits^


def _started(
    mut rig: PassRig, mut agent: FakeAgent, id: String, var job: JobSpec, run: Bool
) raises -> JobId:
    var record = placed(rig.jobs[], id, agent.host, job^, booked_share())[0].id.copy()
    agent.take(rig.beat(agent))
    if run:
        agent.run(id)
    agent.take(rig.beat(agent))
    return record^


def _expect(rig: PassRig, id: JobId, state: JobState, step: AllocationStep, what: String) raises:
    var states = rig.states(id)
    assert_true(states[0] == state, what + ": state of " + String(id.as_str()))
    assert_true(states[1] == step, what + ": step of " + String(id.as_str()))


def _lost_silent(rig: PassRig, id: JobId) raises:
    var job = rig.job(id)
    assert_true(job.state == JobState.Lost, String(id.as_str()) + " is lost")
    assert_true(
        Bool(job.lost_cause) and job.lost_cause.value() == LostCause.HostSilent,
        String(id.as_str()) + " is lost for its host's silence",
    )


def test_a_host_silent_past_the_limit_has_its_jobs_lost_and_told_to_stop_on_its_return() raises:
    """A host unheard for the limit has its placed, starting and running jobs
    lost with the cause `host-silent`, not retried, their allocations releasing
    (the placed one's freed: no container), while a host heard each minute keeps
    its job; the silent host's next reply stops the two it may still hold, and
    each is freed once it lists them gone."""
    var rig = PassRig.clocked(_limits())
    rig.register_bound("host-a")
    rig.register_bound("host-b")
    var agent = FakeAgent("host-a")
    var heard = FakeAgent("host-b")
    var retrying = spec(Optional[RetryPolicy](policy(3)))
    var running = _started(rig, agent, "job-run", retrying^, True)
    var starting = _started(rig, agent, "job-start", spec(None), False)
    var kept = _started(rig, heard, "job-kept", spec(None), True)
    rig.tick()
    agent.take(rig.beat(agent))
    var unsent = placed(rig.jobs[], "job-placed", "host-a", spec(None), booked_share())[0].id.copy()

    for _ in range(1, Int(DEFAULT_SILENCE_LIMIT_NS // MINUTE)):
        rig.advance(MINUTE)
        heard.take(rig.beat(heard))
        rig.tick()
    rig.advance(MINUTE - _MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Running, AllocationStep.Booked, "just before the limit")
    _expect(rig, starting, JobState.Starting, AllocationStep.Booked, "just before the limit")
    _expect(rig, unsent, JobState.Placed, AllocationStep.Booked, "just before the limit")

    rig.advance(2 * _MARGIN)
    rig.tick()
    var silent = List[JobId]()
    silent.append(running.copy())
    silent.append(starting.copy())
    silent.append(unsent.copy())
    for i in range(len(silent)):
        _lost_silent(rig, silent[i])
        assert_equal(Int(rig.job(silent[i]).attempt.number()), 1, "was retried")
        assert_true(rig.allocation(silent[i]).step == AllocationStep.Releasing, "releasing")
    assert_equal(len(rig.jobs[].queued()), 0, "a lost job was queued")
    _expect(rig, kept, JobState.Running, AllocationStep.Booked, "a heard host's job")
    var shown = api_get_job(rig, running)
    assert_equal(shown.state.value, WireState.JOB_STATE_LOST)
    assert_equal(shown.lost_cause.value, WireLostCause.LOST_CAUSE_HOST_SILENT)
    assert_true(not shown.host_silent_since_ms, "the service serves no silence")
    var heard_job = api_get_job(rig, kept)
    assert_equal(heard_job.lost_cause.value, WireLostCause.LOST_CAUSE_UNSPECIFIED)

    var reply = rig.beat(agent)
    var told = stops(reply)
    assert_equal(len(told), 2)
    assert_equal(told[0], "job-run")
    assert_equal(told[1], "job-start")
    assert_equal(len(starts(reply)), 0, "no start rides on the reply")
    var freed = rig.allocation(unsent)
    assert_true(freed.step == AllocationStep.Freed, "the placed job's allocation is freed")
    assert_true(freed.end_reason.value() == EndReason.HostAbsent, "freed for the host's absence")
    agent.take(reply)
    agent.take(rig.beat(agent))
    assert_true(not agent.holds("job-run") and not agent.holds("job-start"), "the agent let both go")
    for i in range(2):
        _expect(rig, silent[i], JobState.Lost, AllocationStep.Releasing, "after the stops")
    _ = rig.beat(agent)
    for i in range(2):
        var after = rig.allocation(silent[i])
        assert_true(after.step == AllocationStep.Freed, "freed")
        assert_true(after.end_reason.value() == EndReason.HostAbsent, "freed for the host's absence")
        _lost_silent(rig, silent[i])


def test_a_host_heard_within_the_limit_keeps_its_jobs_and_each_beat_restarts_the_count() raises:
    """Three times a host is unheard for just under the limit and then beats:
    its job runs on; unheard past the limit it is lost."""
    var rig = PassRig.clocked(_limits())
    rig.register_bound("host-a")
    var agent = FakeAgent("host-a")
    var running = _started(rig, agent, "job-run", spec(None), True)
    rig.tick()
    agent.take(rig.beat(agent))
    for round in range(3):
        rig.advance(DEFAULT_SILENCE_LIMIT_NS - _MARGIN)
        rig.tick()
        _expect(rig, running, JobState.Running, AllocationStep.Booked, "round " + String(round))
        agent.take(rig.beat(agent))
    rig.advance(DEFAULT_SILENCE_LIMIT_NS + _MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Lost, AllocationStep.Releasing, "past the limit")


def test_silence_counts_from_the_first_pass_after_a_boot_and_after_a_failed_pass() raises:
    """A server that boots long after its host was last heard counts the
    silence from its first pass; so does the first pass after a failed one."""
    var rig = PassRig.clocked(_limits())
    rig.register_bound("host-a")
    var agent = FakeAgent("host-a")
    var running = _started(rig, agent, "job-run", spec(None), True)

    rig.advance(2 * DEFAULT_SILENCE_LIMIT_NS)
    rig.tick()
    _expect(rig, running, JobState.Running, AllocationStep.Booked, "the first pass after the boot")
    rig.advance(DEFAULT_SILENCE_LIMIT_NS - _MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Running, AllocationStep.Booked, "just before the limit")

    rig.store[].fail_read_after(0)
    _ = rig.server.job_pass()
    rig.advance(2 * _MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Running, AllocationStep.Booked, "the pass after the failed one")
    rig.advance(DEFAULT_SILENCE_LIMIT_NS - _MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Running, AllocationStep.Booked, "just before the limit again")
    rig.advance(_MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Lost, AllocationStep.Releasing, "at the limit")


def test_a_host_without_the_silence_bound_is_silent_for_ten_limits_and_nothing_ends() raises:
    """A host that never reported `silence-bound`, and one whose last hello did
    not, are not judged silent however long they are."""
    var rig = PassRig.clocked(_limits())
    rig.register("host-a", True)
    rig.register_bound("host-b")
    var plain = FakeAgent("host-a")
    var later = FakeAgent("host-b")
    var first = _started(rig, plain, "job-plain", spec(None), True)
    var second = _started(rig, later, "job-later", spec(None), True)
    rig.register("host-b", True)

    rig.advance(10 * DEFAULT_SILENCE_LIMIT_NS)
    rig.tick()
    rig.advance(10 * DEFAULT_SILENCE_LIMIT_NS)
    rig.tick()
    _expect(rig, first, JobState.Running, AllocationStep.Booked, "a host that never reported it")
    _expect(rig, second, JobState.Running, AllocationStep.Booked, "a host whose last hello did not")


def test_a_host_is_ended_at_the_limit_its_welcome_carried() raises:
    """The row holds the limit the welcome carried, and the pass ends the job
    at that limit and not before."""
    var rig = PassRig.clocked(_limits())
    rig.register_bound("host-a")
    var agent = FakeAgent("host-a")
    var running = _started(rig, agent, "job-run", spec(None), True)
    var row = rig.jobs[].nodes().rows[0].record.copy()
    assert_true(
        Bool(row.silence_limit_ms)
        and row.silence_limit_ms.value() == DEFAULT_SILENCE_LIMIT_NS // 1_000_000,
        "the row holds the limit",
    )
    rig.tick()

    rig.advance(DEFAULT_SILENCE_LIMIT_NS - _MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Running, AllocationStep.Booked, "just before the limit sent")
    rig.advance(2 * _MARGIN)
    rig.tick()
    _expect(rig, running, JobState.Lost, AllocationStep.Releasing, "at the limit sent")


def main() raises:
    test_a_host_silent_past_the_limit_has_its_jobs_lost_and_told_to_stop_on_its_return()
    test_a_host_heard_within_the_limit_keeps_its_jobs_and_each_beat_restarts_the_count()
    test_silence_counts_from_the_first_pass_after_a_boot_and_after_a_failed_pass()
    test_a_host_without_the_silence_bound_is_silent_for_ten_limits_and_nothing_ends()
    test_a_host_is_ended_at_the_limit_its_welcome_carried()
    print("test_pass_silence: ok")
