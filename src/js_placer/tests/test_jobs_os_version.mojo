# =============================================================================
# test_jobs_os_version.mojo: placement of a job that asks for a least operating-system version.
#
# Covers js_placer/placer_passes.mojo and js_placer/engine_walk.mojo; the port of crates/js-sched-placer/src/jobs_os_version_tests.rs.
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


def _asking(version: String) -> List[Tuple[String, String]]:
    return caps("os_version", version)


def _os(version: String) -> List[Tuple[String, String]]:
    return caps("os_version", version)


def test_a_job_that_asks_for_an_os_version_is_placed_only_on_a_host_of_that_major_or_later() raises:
    var rig = Rig.reporting(reports(_os("26"), _os("27")))
    var id = share_with(rig, "j", Optional[ExecMode](), _asking("27"))
    assert_true(placed_on(rig, id).value() == host("b"))

    var rig2 = Rig.reporting(reports(_os("27"), _os("26")))
    var id2 = share_with(rig2, "j", Optional[ExecMode](), _asking("27"))
    assert_true(placed_on(rig2, id2).value() == host("a"))

    var rig3 = Rig.reporting(reports(caps(), _os("27")))
    var id3 = share_with(rig3, "j", Optional[ExecMode](), _asking("26"))
    assert_true(placed_on(rig3, id3).value() == host("b"))

    var rig4 = Rig.reporting(reports(_os("26"), caps()))
    var id4 = share_with(rig4, "j", Optional[ExecMode](), _asking("27"))
    assert_false(Bool(placed_on(rig4, id4)))
    assert_true(read_job(rig4, id4).state == JobState.Queued)


def main() raises:
    test_a_job_that_asks_for_an_os_version_is_placed_only_on_a_host_of_that_major_or_later()
