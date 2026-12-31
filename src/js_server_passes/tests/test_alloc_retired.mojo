# =============================================================================
# test_alloc_retired.mojo: the answer to a host retiring a job (`answer_retired`).
#
# The port of the test `a_retired_answer_changes_only_a_job_held_on_that_host`
# of crates/js-lease-server/src/job_alloc_tests.rs.
#
# Catches an answer that revives, frees another host's booking, or ends a job
# nobody cancelled.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationStep,
    EndReason,
    JobEnd,
    JobId,
    JobState,
    StartFailure,
)
from js_types import HostId

from js_server_passes.alloc import answer_retired
from js_server_passes.testing import Tables, booked_share, placed, spec, tables


def _step(r: Tables, id: JobId) raises -> AllocationStep:
    """The step of the allocation of the job `id`."""
    return r.jobs.get_allocation(id).value().step


def test_a_retired_answer_changes_only_a_job_held_on_that_host() raises:
    """A retired id changes only a job whose live allocation is on the host that
    retired it: a cancelled job ends cancelled and frees, an ended job frees; an
    unknown id, a freed allocation, another host's job and a job neither ended
    nor asked to cancel are left as they are."""
    var r = tables()
    var host = HostId.new("host-a")

    var elsewhere = placed(
        r.jobs, "job-elsewhere", "host-b", spec(None), booked_share()
    )[0].id.copy()
    _ = r.jobs.request_cancel(elsewhere)
    var freed = placed(
        r.jobs, "job-freed", "host-a", spec(None), booked_share()
    )[0].id.copy()
    _ = r.jobs.request_cancel(freed)
    _ = r.jobs.end_and_free(freed, JobEnd.lost(), EndReason.HostAbsent)
    var idle = placed(
        r.jobs, "job-idle", "host-a", spec(None), booked_share()
    )[0].id.copy()
    var before = r.store[].commit_stats().txns
    answer_retired(r.jobs, host, elsewhere)
    answer_retired(r.jobs, host, freed)
    answer_retired(r.jobs, host, idle)
    answer_retired(r.jobs, host, JobId.parse("job-unknown"))
    assert_equal(r.store[].commit_stats().txns, before)
    assert_equal(_step(r, elsewhere), AllocationStep.Booked)
    assert_equal(_step(r, idle), AllocationStep.Booked)

    var cancelled = placed(
        r.jobs, "job-cancelled", "host-a", spec(None), booked_share()
    )[0].id.copy()
    _ = r.jobs.request_cancel(cancelled)
    answer_retired(r.jobs, host, cancelled)
    assert_equal(r.jobs.get_job(cancelled).value().state, JobState.Cancelled)
    assert_equal(_step(r, cancelled), AllocationStep.Freed)

    var timed_out = placed(
        r.jobs, "job-timed-out", "host-a", spec(None), booked_share()
    )[0].id.copy()
    _ = r.jobs.end_job(
        timed_out,
        JobEnd.failed_to_start(StartFailure.StartTimeout),
    )
    answer_retired(r.jobs, host, timed_out)
    var allocation = r.jobs.get_allocation(timed_out).value().copy()
    assert_equal(allocation.step, AllocationStep.Freed)
    assert_true(allocation.end_reason.value() == EndReason.StartTimeout)


def main() raises:
    test_a_retired_answer_changes_only_a_job_held_on_that_host()
    print("test_alloc_retired: PASS")
