# =============================================================================
# test_per_job_refused.mojo: a start the agent refused with its reason after the
# code: the job's end is read by the code, the part of the detail before its
# first `:`, and keeps the detail whole.
#
# The port of the tests a_reason_after_the_input_unavailable_code_keeps_the_
# failure_the_hosts_input and a_refused_start_with_its_reason_is_stored_whole_
# and_counted_as_the_inputs of crates/js-lease-server/src/per_job_refused_
# tests.rs.
#
# Differences from the Rust tests: the sink of start failures is a
# `PassMetrics`, read through `failures()`.
#
# Catches: a refusal of the host's input blamed on the agent once its reason
# follows the code, a code matched by its first letters, a reason the job's
# record drops, and a refusal counted as the agent's once a reason follows the
# code.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobEnd, JobState, StartFailure
from js_wire import Ack, Outcome

from js_server_passes.metrics import PassMetrics
from js_server_passes.per_job_result import end_of
from js_server_passes.testing import booked_share, placed, spec, tables
from js_server_passes.testing_per_job import ended, listed_end, result, spec_once

comptime _WITH_REASON: StaticString = "input-unavailable: the job cannot reach the source of <path>: Permission denied (os error 13)"


def _same(found: Optional[JobEnd], want: JobEnd) -> Bool:
    return Bool(found) and found.value() == want


def test_a_reason_after_the_input_unavailable_code_keeps_the_failure_the_hosts_input() raises:
    """A refusal `input-unavailable` with the agent's reason after the code is
    the host's input failing, keeping the detail whole, while a code that only
    starts with `input-unavailable` is the agent's refusal."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].copy()
    var refusal = ended(Outcome.FailedToStart, None)
    refusal.detail = Optional[String](String(_WITH_REASON))
    assert_true(
        _same(
            end_of(job, refusal),
            JobEnd.refused(StartFailure.InputUnavailable, String(_WITH_REASON)),
        )
    )
    refusal.detail = Optional[String](String("input-unavailable-later: why"))
    assert_true(
        _same(
            end_of(job, refusal),
            JobEnd.refused(StartFailure.AgentRefused, "input-unavailable-later: why"),
        )
    )


def test_a_refused_start_with_its_reason_is_stored_whole_and_counted_as_the_inputs() raises:
    """A start the agent refused `input-unavailable` with its reason (a host
    path replaced, as the agent sends it) ends the job failed to start for its
    input, stores the detail whole as the start failure detail, and counts the
    start failure once as the input's."""
    var detail = String("input-unavailable: <path>: No such file or directory (os error 2)")
    var r = tables()
    # One attempt: a job with no policy would be requeued by the farm's requeue
    # after a refusal of the host's input, and this test reads how the job ends.
    var made = placed(r.jobs, "job-a", "host-a", spec_once(), booked_share())
    var refusal = result("job-a", String(made[1].allocation_id), Outcome.FailedToStart, None)
    refusal.detail = Optional[String](detail.copy())
    var failures = PassMetrics()
    var ack = listed_end(r.jobs, failures, refusal^)
    assert_true(Bool(ack) and ack.value() == Ack.Accepted)
    var stored = r.jobs.get_job(made[0].id).value().copy()
    var input = StartFailure.InputUnavailable
    assert_true(stored.state == JobState.failed_to_start(input))
    assert_equal(stored.start_failure_detail.value(), detail)
    var told = failures.failures()
    assert_equal(len(told), 1)
    assert_true(told[0] == input)


def main() raises:
    test_a_reason_after_the_input_unavailable_code_keeps_the_failure_the_hosts_input()
    test_a_refused_start_with_its_reason_is_stored_whole_and_counted_as_the_inputs()
    print("test_per_job_refused: PASS")
