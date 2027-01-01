# =============================================================================
# test_loss_unlisted.mojo: the second way a job becomes lost: the host comes
# back and its first listing does not name the job (`lose_unlisted`).
#
# The port of the test `a_listing_after_a_hello_loses_only_the_jobs_that_ran_
# and_are_not_named` of crates/js-lease-server/src/job_loss_tests.rs, and, in
# test_loss.mojo, the listing half of `a_job_with_no_policy_the_farm_loses_is_
# requeued_as_the_same_job`.
#
# Differences from the Rust test: the ids a listing names are a `List[String]`.
#
# Catches a placed job taken for lost on a returning host (its start is due
# again), a job the listing names or retires taken for lost, a running or
# starting job the listing omits left as it was, and a job whose row is gone
# made into anything.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationStep, JobState, Retention
from js_types import HostId

from js_server_passes.loss_more import lose_unlisted
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import exited, secs, tables
from js_server_passes.testing_loss import at, expect_states


def test_a_listing_after_a_hello_loses_only_the_jobs_that_ran_and_are_not_named() raises:
    """On the first listing after a hello, a starting or running job the
    listing neither names nor retires is lost, its allocation releasing; a
    placed job, a listed job, a retired job, another host's job and a job whose
    row is gone are left as they are."""
    var r = tables()
    r.clock.advance_ns(secs(3600))
    var running = at(r, "job-run", "host-a", JobState.Running)
    var starting = at(r, "job-start", "host-a", JobState.Starting)
    var placed = at(r, "job-placed", "host-a", JobState.Placed)
    var listed = at(r, "job-listed", "host-a", JobState.Running)
    var retired = at(r, "job-retired", "host-a", JobState.Running)
    var swept = at(r, "job-swept", "host-a", JobState.Running)
    _ = r.jobs.end_job(swept, exited(0))
    r.clock.advance_ns(Retention.DEFAULT.window_ns())
    _ = r.jobs.tick()
    var other = at(r, "job-other", "host-b", JobState.Running)

    var held = List[String]()
    held.append("job-listed")
    held.append("job-retired")
    var metrics = PassMetrics()
    var lost = lose_unlisted(r.jobs, HostId.new("host-a"), held, metrics)
    assert_equal(len(lost), 2)
    assert_true(lost[0] == running)
    assert_true(lost[1] == starting)
    assert_equal(metrics.lost(), 2)
    expect_states(r.jobs, running, JobState.Lost, AllocationStep.Releasing, None, "running")
    expect_states(r.jobs, starting, JobState.Lost, AllocationStep.Releasing, None, "starting")
    expect_states(r.jobs, placed, JobState.Placed, AllocationStep.Booked, None, "placed")
    expect_states(r.jobs, listed, JobState.Running, AllocationStep.Booked, None, "listed")
    expect_states(r.jobs, retired, JobState.Running, AllocationStep.Booked, None, "retired")
    expect_states(r.jobs, other, JobState.Running, AllocationStep.Booked, None, "other")
    assert_true(r.jobs.get_job(swept) is None)
    assert_equal(
        r.jobs.get_allocation(swept).value().step, AllocationStep.Releasing
    )


def main() raises:
    test_a_listing_after_a_hello_loses_only_the_jobs_that_ran_and_are_not_named()
    print("test_loss_unlisted: PASS")
