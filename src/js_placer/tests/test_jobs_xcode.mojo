# =============================================================================
# test_jobs_xcode.mojo: placement of a job that names an Xcode build, or that asks for Unix sockets or for mounts.
#
# Covers js_placer/placer_passes.mojo and js_placer/engine_walk.mojo; the port of crates/js-sched-placer/src/jobs_xcode_tests.rs.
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


def _xcode(builds: String) -> List[Tuple[String, String]]:
    return caps("xcode", builds)


def test_a_job_that_names_an_xcode_is_placed_only_on_a_host_that_lists_the_build() raises:
    var rig = Rig.reporting(reports(_xcode("15F31d"), _xcode("16C5032a,16E140")))
    var id = share_with(rig, "j", Optional[ExecMode](), _xcode("16E140"))
    assert_true(placed_on(rig, id).value() == host("b"))

    var rig2 = Rig.reporting(reports(_xcode("16C5032a,16E140"), _xcode("15F31d")))
    var id2 = share_with(rig2, "j", Optional[ExecMode](), _xcode("16E140"))
    assert_true(placed_on(rig2, id2).value() == host("a"))

    var rig3 = Rig.reporting(reports(_xcode("16C5032a,15F31d"), caps()))
    var id3 = share_with(rig3, "j", Optional[ExecMode](), _xcode("16E140"))
    assert_false(Bool(placed_on(rig3, id3)))
    assert_true(read_job(rig3, id3).state == JobState.Queued)


def test_a_job_for_unix_sockets_or_mounts_is_placed_only_on_a_host_that_reports_the_key() raises:
    var rig = Rig.reporting(reports(caps("unix-sockets", "true"), caps("local-mounts", "true")))
    var id = share_with(rig, "sockets", Optional[ExecMode](), caps("unix-sockets", "true"))
    assert_true(placed_on(rig, id).value() == host("a"))
    var id2 = share_with(rig, "mounts", Optional[ExecMode](), caps("local-mounts", "true"))
    assert_true(placed_on(rig, id2).value() == host("b"))
    var both = share_with(rig, "both", Optional[ExecMode](), caps("unix-sockets", "true", "local-mounts", "true"))
    assert_false(Bool(placed_on(rig, both)))
    assert_true(read_job(rig, both).state == JobState.Queued)

    var rig2 = Rig.reporting(reports(caps("unix-sockets", "false"), caps()))
    var id3 = share_with(rig2, "sockets", Optional[ExecMode](), caps("unix-sockets", "true"))
    assert_false(Bool(placed_on(rig2, id3)))
    assert_true(read_job(rig2, id3).state == JobState.Queued)


def main() raises:
    test_a_job_that_names_an_xcode_is_placed_only_on_a_host_that_lists_the_build()
    test_a_job_for_unix_sockets_or_mounts_is_placed_only_on_a_host_that_reports_the_key()
