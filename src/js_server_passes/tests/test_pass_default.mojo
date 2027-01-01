# =============================================================================
# test_pass_default.mojo: a job with no retry policy lost to its host's absence.
#
# The port of the test `absent_requeues_a_job_with_no_policy_until_its_fourth_
# attempt` of crates/js-lease-server/src/job_pass_default_tests.rs. A job
# submitted with no policy of its own is queued again, with its lost attempt in
# its history, for each of the farm's requeues; the loss after the last one
# ends it lost.
#
# Catches a job with no policy ended at its first loss, one requeued without
# end, an attempt missing from the history, and an allocation not freed.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationStep, FARM_REQUEUES, JobState
from js_types import HostId

from js_server_passes.loss import Seen
from js_server_passes.testing import booked_share
from js_server_passes.testing_pass import Provider, never, pass_over
from js_server_passes.testing_rig import PassRig


def test_absent_requeues_a_job_with_no_policy_until_its_fourth_attempt() raises:
    """The job placed on a host read absent is queued again after each pass,
    with one more attempt in its history, its allocation freed; once the farm's
    requeues are spent the next pass loses it."""
    var rig = PassRig.clocked(never())
    rig.register("host-a", True)
    var id = rig.place("job-run", "host-a")
    var provider = Provider()
    provider.set("host-a", Seen.Absent)
    for round in range(1, Int(FARM_REQUEUES) + 1):
        var passed = pass_over(rig, never(), provider)
        assert_equal(len(passed.lost), 0, "round " + String(round))
        var job = rig.job(id)
        assert_true(job.state == JobState.Queued, "round " + String(round))
        assert_equal(len(job.attempt.history()), round, "round " + String(round))
        assert_true(rig.allocation(id).step == AllocationStep.Freed, "the allocation is freed")
        _ = rig.jobs[].place(id, HostId.new("host-a"), booked_share())
    var passed = pass_over(rig, never(), provider)
    assert_equal(len(passed.lost), 1)
    assert_true(passed.lost[0] == id, "the lost job")
    assert_true(rig.job(id).state == JobState.Lost, "the job is lost")


def main() raises:
    test_absent_requeues_a_job_with_no_policy_until_its_fourth_attempt()
    print("test_pass_default: ok")
