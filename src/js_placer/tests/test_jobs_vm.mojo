# =============================================================================
# test_jobs_vm.mojo: placement of a job that runs in a VM (`spec.vm`).
#
# Covers js_placer/placer_passes.mojo and js_placer/engine_walk.mojo; the port of crates/js-sched-placer/src/jobs_vm_tests.rs.
#
# Differences from Rust:
#
#   - A VM job is recorded by `testing_jobs.share_vm`; a restart is a new `Rig` whose placer is new over the first rig's job tables.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobState
from js_placer.testing import host
from js_placer.testing_jobs import Recorder, Rig, caps, placed_on, read_job, reports, share_vm, share_with
from js_types import ExecMode, VmImage, VmImageError


def _image(name: String, digit: String) raises VmImageError -> VmImage:
    # The image whose digest is 64 copies of `digit`, under `name`.
    return VmImage.parse(name + "@sha256:" + digit * 64)


def _reference(name: String, digit: String) -> String:
    return name + "@sha256:" + digit * 64


def test_a_vm_job_is_placed_only_on_a_host_that_reports_vm_slots_and_its_image() raises:
    var wanted = _reference("base", "a")
    var rig = Rig.reporting(reports(caps("vm.image", wanted), caps("vm.slots", "2", "vm.image", wanted)))
    var id = share_vm(rig, "j", _image("base", "a"), caps())
    assert_true(placed_on(rig, id).value() == host("b"))

    var rig2 = Rig.reporting(
        reports(caps("vm.slots", "0", "vm.image", wanted), caps("vm.slots", "2", "vm.image", _reference("base", "b")))
    )
    var id2 = share_vm(rig2, "j", _image("base", "a"), caps())
    assert_false(Bool(placed_on(rig2, id2)))
    assert_true(read_job(rig2, id2).state == JobState.Queued)

    var first = caps("vm.slots", "2", "vm.image", wanted)
    first.append(("xcode", "16E140"))
    var rig3 = Rig.reporting(reports(first, caps()))
    var id3 = share_with(rig3, "plain", Optional[ExecMode](), caps("xcode", "16E140"))
    assert_true(placed_on(rig3, id3).value() == host("a"))


def test_a_vm_job_matches_the_image_by_digest_under_any_name() raises:
    var rig = Rig.reporting(
        reports(
            caps("vm.slots", "1", "vm.image", _reference("base", "b")),
            caps("vm.slots", "1", "vm.image", _reference("renamed", "a")),
        )
    )
    var id = share_vm(rig, "j", _image("base", "a"), caps())
    assert_true(placed_on(rig, id).value() == host("b"))


def test_a_vm_job_books_a_vm_slot_so_a_second_one_waits() raises:
    var wanted = _reference("base", "a")
    var rig = Rig.reporting(reports(caps("vm.slots", "1", "vm.image", wanted), caps()))
    var first = share_vm(rig, "first", _image("base", "a"), caps())
    var second = share_vm(rig, "second", _image("base", "a"), caps())
    rig.at(1_000)
    _ = rig.go(Recorder())
    assert_true(read_job(rig, first).host.value() == host("a"))
    assert_false(Bool(read_job(rig, second).host))
    assert_true(read_job(rig, second).state == JobState.Queued)


def test_a_vm_job_taken_up_after_a_restart_keeps_its_vm_slot() raises:
    var wanted = _reference("base", "a")
    var rig = Rig.reporting(reports(caps("vm.slots", "1", "vm.image", wanted), caps()))
    var first = share_vm(rig, "first", _image("base", "a"), caps())
    assert_true(placed_on(rig, first).value() == host("a"))
    var restarted = Rig.reporting(reports(caps("vm.slots", "1", "vm.image", wanted), caps()))
    swap(restarted.tables, rig.tables)
    var second = share_vm(restarted, "second", _image("base", "a"), caps())
    assert_false(Bool(placed_on(restarted, second)))
    assert_true(read_job(restarted, second).state == JobState.Queued)
    assert_true(read_job(restarted, first).host.value() == host("a"))


def main() raises:
    test_a_vm_job_is_placed_only_on_a_host_that_reports_vm_slots_and_its_image()
    test_a_vm_job_matches_the_image_by_digest_under_any_name()
    test_a_vm_job_books_a_vm_slot_so_a_second_one_waits()
    test_a_vm_job_taken_up_after_a_restart_keeps_its_vm_slot()
