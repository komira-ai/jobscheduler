# =============================================================================
# test_jobs_fuse.mojo: placement of a job that asks for the FUSE device alone.
#
# Covers js_placer/placer_passes.mojo and js_placer/engine_walk.mojo; the port of crates/js-sched-placer/src/jobs_fuse_tests.rs.
#
# Differences from Rust:
#
#   - The rig and the helpers are those of `testing_jobs`; the capabilities a job asks for are passed to `share_with` as a list.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobState
from js_placer.testing import host
from js_placer.testing_jobs import Rig, caps, placed_on, read_job, reports, share_with
from js_types import ExecMode


def test_a_fuse_device_job_is_placed_only_on_a_host_that_reports_the_key() raises:
    var asking = caps("fuse-device", "true")
    var first = caps("fuse-jobs", "true", "fuse-uring", "true")
    var rig = Rig.reporting(reports(first, caps("fuse-device", "true")))
    var id = share_with(rig, "device", Optional[ExecMode](), asking)
    assert_true(placed_on(rig, id).value() == host("b"))
    var plain = share_with(rig, "plain", Optional[ExecMode](), caps())
    assert_true(Bool(placed_on(rig, plain)))

    var rig2 = Rig.reporting(reports(caps("fuse-jobs", "true"), caps("fuse-device", "false")))
    var id2 = share_with(rig2, "device", Optional[ExecMode](), asking)
    assert_false(Bool(placed_on(rig2, id2)))
    assert_true(read_job(rig2, id2).state == JobState.Queued)


def main() raises:
    test_a_fuse_device_job_is_placed_only_on_a_host_that_reports_the_key()
