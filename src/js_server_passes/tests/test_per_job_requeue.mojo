# =============================================================================
# test_per_job_requeue.mojo: what a start the agent refused becomes for a job
# with no retry policy, through the per-job half of a heartbeat on the job
# tables alone.
#
# The port of the test a_start_refused_for_the_hosts_cause_requeues_a_job_with_
# no_policy of crates/js-lease-server/src/per_job_requeue_tests.rs.
#
# Differences from the Rust test: the sink of start failures is a
# `PassMetrics`, read through `failures()`.
#
# Catches: a job with no policy ended by the host's refusal, and the job's own
# refusal requeued.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import JobState, StartFailure
from js_wire import Ack, Outcome

from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import booked_share, placed, spec, tables
from js_server_passes.testing_per_job import listed_end, result


def test_a_start_refused_for_the_hosts_cause_requeues_a_job_with_no_policy() raises:
    """A start the agent refused for the host's cause (`input-unavailable`, a
    code this version does not know, no code) of a job with no retry policy
    queues the job again as the same job, with the refused attempt in its
    history marked retried, answers the result accepted and counts no start
    failure, where a refusal naming the job's own fault (`invalid-job`) ends it
    failed to start."""
    var details = List[Optional[String]]()
    var requeued = List[Bool]()
    details.append(Optional[String](String("input-unavailable")))
    requeued.append(True)
    details.append(Optional[String](String("some-later-code")))
    requeued.append(True)
    details.append(None)
    requeued.append(True)
    details.append(Optional[String](String("invalid-job")))
    requeued.append(False)
    for i in range(len(details)):
        var r = tables()
        var made = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())
        var refusal = result("job-a", String(made[1].allocation_id), Outcome.FailedToStart, None)
        refusal.detail = details[i].copy()
        var failures = PassMetrics()
        var ack = listed_end(r.jobs, failures, refusal^)
        assert_true(Bool(ack) and ack.value() == Ack.Accepted, String(i))
        var stored = r.jobs.get_job(made[0].id).value().copy()
        if requeued[i]:
            assert_true(stored.state == JobState.Queued, String(i))
        else:
            assert_true(
                stored.state == JobState.failed_to_start(StartFailure.AgentRefused), String(i)
            )
        var attempts = stored.attempt.history()
        assert_equal(len(attempts), 1, String(i))
        assert_equal(attempts[0].retried, requeued[i], String(i))
        var told = 0
        if not requeued[i]:
            told = 1
        assert_equal(len(failures.failures()), told, String(i))


def main() raises:
    test_a_start_refused_for_the_hosts_cause_requeues_a_job_with_no_policy()
    print("test_per_job_requeue: PASS")
