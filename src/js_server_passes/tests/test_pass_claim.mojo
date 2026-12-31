# =============================================================================
# test_pass_claim.mojo: the job pass of the tick against a server's rig: the
# queue wait, the claim of the pass and of the feed's trim, a start that
# reached running, and the retention of ended jobs.
#
# The port of the tests `a_queued_job_ends_no_capacity_at_max_queue_wait`,
# `a_pass_another_server_claimed_is_left_to_it_until_the_period_is_out`,
# `a_pass_whose_claim_fails_is_a_store_failure_and_runs_nothing`,
# `the_feed_trim_is_claimed_like_the_pass`, `a_start_that_reached_running_is_
# not_timed_out` and `a_job_past_retention_is_deleted_and_a_live_one_is_not`
# of crates/js-lease-server/src/job_pass_tests.rs.
#
# Differences from the Rust tests: a `Duration` is a number of nanoseconds; a
# tick is the job pass and the registry's advance (the pass over the queued
# jobs waits for the placer's engine); the job service answers the reads and
# its refusals are `CallStatus`es.
#
# Catches an off-by-one at the queue limit, a rule that reads the default wait
# (1 h) instead of the pool's, a queued job that stays queued for ever, a duty
# run that another server claimed or never run again, a failed claim taken for
# a won one, a feed trimmed that was claimed, a start-timeout rule that ignores
# the state, and a sweep that deletes a job by age alone or an ended job
# before its retention end or after it.
#
# `a_stuck_start_ends_start_timeout_and_frees_after_confirmation` is not here:
# it asserts the placement of the next job and the commits of a tick that
# places, which wait for the placer's engine.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    JobId,
    JobState,
    JobStoreError,
    StartFailure,
)
from js_proto.job import JobState as WireState
from js_proto.job import StartFailureCode
from js_state import StoreError

from js_server_passes.job_pass import Pass
from js_server_passes.limits import JobLimits
from js_server_passes.store_health import FailureKind
from js_server_passes.testing import spec
from js_server_passes.testing_agent import FakeAgent
from js_server_passes.testing_pass import (
    HOUR,
    MINUTE,
    SECOND,
    api_get_job,
    api_get_logs,
    api_get_result,
    exited_with,
    feed_after,
    head_of,
    never,
    refused_job,
    refused_logs,
    refused_result,
    stale,
    trimming,
)
from js_server_passes.testing_rig import PassRig


def _waiting() -> JobLimits:
    var limits = JobLimits.default()
    limits.max_queue_wait_ns = 30 * MINUTE
    return limits^


def _ran(seen: Optional[Pass]) -> Bool:
    return Bool(seen) and seen.value().did_run()


def test_a_queued_job_ends_no_capacity_at_max_queue_wait() raises:
    """A queued job is still queued a second before the pool's wait, and ends
    `no-capacity` at it, with no allocation; GetResult refuses it
    `not-finished` before and answers its end after."""
    var rig = PassRig.clocked(_waiting())
    var id = rig.queue("job-q", spec(None))
    rig.advance(30 * MINUTE - SECOND)
    rig.tick()
    assert_true(rig.job(id).state == JobState.Queued, "queued")
    assert_equal(refused_result(rig, id), "not-finished")
    rig.advance(SECOND)
    rig.tick()
    assert_true(
        rig.job(id).state == JobState.failed_to_start(StartFailure.NoCapacity), "ended"
    )
    assert_true(not rig.jobs[].get_allocation(id), "the job never had an allocation")
    var shown = api_get_job(rig, id)
    assert_equal(shown.start_failure.value, StartFailureCode.START_FAILURE_CODE_NO_CAPACITY)
    var result = api_get_result(rig, id)
    assert_equal(result.state.value, WireState.JOB_STATE_FAILED_TO_START)


def test_a_pass_another_server_claimed_is_left_to_it_until_the_period_is_out() raises:
    """With the duty claimed by another job store over the same tables, this
    server's tick ends nothing and answers that the store did (nothing recorded
    as a failure); a tick a period later ends the job."""
    var rig = PassRig.clocked(_waiting())
    rig.set_duty_period(MINUTE)
    var id = rig.queue("job-q", spec(None))
    rig.advance(31 * MINUTE)
    assert_true(rig.jobs[].claim_duty("job-pass", MINUTE), "another server claims the period")
    assert_true(not rig.server.job_pass(), "the pass was left to it")
    assert_true(rig.job(id).state == JobState.Queued, "queued")
    rig.advance(MINUTE)
    assert_true(_ran(rig.server.job_pass()), "the pass ran")
    assert_true(
        rig.job(id).state == JobState.failed_to_start(StartFailure.NoCapacity), "ended"
    )


def test_a_pass_whose_claim_fails_is_a_store_failure_and_runs_nothing() raises:
    """A pass whose claim the store fails is not run and is a store failure for
    the tick's health; the next one runs."""
    var rig = PassRig.clocked(_waiting())
    rig.set_duty_period(MINUTE)
    var id = rig.queue("job-q", spec(None))
    rig.advance(31 * MINUTE)
    rig.store[].fail_next()
    var failure = JobStoreError.store(StoreError.failed("x"))
    var kind = FailureKind.of(failure)
    assert_true(Bool(kind), "a store failure has a kind")
    var seen = rig.server.job_pass()
    assert_true(Bool(seen) and seen.value() == Pass.failed(kind.value()), "a store failure")
    assert_true(rig.job(id).state == JobState.Queued, "queued")
    assert_true(_ran(rig.server.job_pass()), "the next pass ran")


def test_the_feed_trim_is_claimed_like_the_pass() raises:
    """With another server holding the period the feed is not trimmed, a claim
    the store fails trims nothing and fails nothing, and once the period is out
    the trim runs."""
    var rig = trimming(5)
    rig.set_duty_period(MINUTE)
    for n in range(8):
        _ = rig.queue("job-" + String(n), spec(None))
    assert_true(head_of(rig) > 5, "the writes made more changes than the feed keeps")
    assert_true(rig.jobs[].claim_duty("feed-trim", MINUTE), "another server claims the period")
    rig.tick()
    _ = feed_after(rig, 0)
    rig.advance(MINUTE)
    # The pass's claim commits and the trim's does not.
    rig.store[].fail_after(1)
    rig.tick()
    _ = feed_after(rig, 0)
    rig.advance(MINUTE)
    rig.tick()
    assert_true(stale(rig, 0), "the trim never ran once the period was out")


def test_a_start_that_reached_running_is_not_timed_out() raises:
    """A job that reached running at 14 minutes is still running at 20, with
    its allocation booked."""
    var rig = PassRig.clocked(JobLimits.default())
    rig.register("host-a", True)
    var agent = FakeAgent("host-a")
    var id = rig.place("job-r", "host-a")
    agent.take(rig.beat(agent))
    rig.advance(14 * MINUTE)
    agent.run("job-r")
    agent.take(rig.beat(agent))
    assert_true(rig.job(id).state == JobState.Running, "running")
    for _ in range(6):
        rig.advance(MINUTE)
        agent.take(rig.beat(agent))
        rig.tick()
    var states = rig.states(id)
    assert_true(states[0] == JobState.Running, "still running")
    assert_true(states[1] == AllocationStep.Booked, "still booked")


def test_a_job_past_retention_is_deleted_and_a_live_one_is_not() raises:
    """An ended job, its result and its log tail read one second before its
    retention end, and are unknown one second after; a running job older than
    the window is kept."""
    var rig = PassRig.clocked(never())
    # The host has a row, so the live job is not read absent however long the
    # host is silent.
    rig.register("host-a", True)
    var ended = rig.place("job-ended", "host-a")
    var live = rig.place("job-live", "host-a")
    var both = List[JobId]()
    both.append(ended.copy())
    both.append(live.copy())
    for id in both:
        _ = rig.jobs[].transition(id, JobState.Placed, JobState.Starting)
        _ = rig.jobs[].transition(id, JobState.Starting, JobState.Running)
    _ = rig.jobs[].end_job(ended, exited_with("tail\n"))
    var window = rig.jobs[].retention().window_ns()
    rig.advance(window - SECOND)
    rig.tick()
    var logs = api_get_logs(rig, ended)
    var tail = String("tail\n").as_bytes()
    assert_equal(len(logs.stdout_tail), len(tail))
    for i in range(len(tail)):
        assert_equal(logs.stdout_tail[i], tail[i])
    _ = api_get_result(rig, ended)
    rig.advance(SECOND)
    rig.tick()
    assert_true(not rig.jobs[].get_job(ended), "the job is deleted")
    assert_equal(refused_job(rig, ended), "unknown-job")
    assert_equal(refused_result(rig, ended), "unknown-job")
    assert_equal(refused_logs(rig, ended), "unknown-job")
    rig.advance(window)
    rig.tick()
    assert_true(rig.job(live).state == JobState.Running, "the live job is kept")


def main() raises:
    test_a_queued_job_ends_no_capacity_at_max_queue_wait()
    test_a_pass_another_server_claimed_is_left_to_it_until_the_period_is_out()
    test_a_pass_whose_claim_fails_is_a_store_failure_and_runs_nothing()
    test_the_feed_trim_is_claimed_like_the_pass()
    test_a_start_that_reached_running_is_not_timed_out()
    test_a_job_past_retention_is_deleted_and_a_live_one_is_not()
    print("test_pass_claim: ok")
