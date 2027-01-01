# =============================================================================
# test_start_vm.mojo: how a start follows from a job that runs in a VM
# (`spec.vm`): its kind, its image, what it books, and the hosts it is sent to.
#
# The port of crates/js-lease-server/src/job_start_vm_tests.rs: the tests
# `a_vm_job_starts_as_kind_vm_with_its_guest_image_and_its_booking`,
# `a_vm_jobs_outputs_are_sent_in_its_start`,
# `a_vm_job_is_not_sent_to_a_host_that_does_not_report_its_image`,
# `a_container_job_starts_as_an_action_with_no_kind_on_the_wire` and
# `a_vm_job_with_mounts_is_sent_only_to_a_host_that_reports_vm_mounts`.
#
# Differences from the Rust tests: the keys of the wire form are looked up in
# the start's JSON text; mounts are compared by their JSON.
# Catches: a VM job started as an action, the image lost or replaced by the
# empty container image, and a booking rewritten on the way; outputs the server
# records but never sends; a VM start sent to an agent that would run it as an
# action or refuse it for the image; the kind sent on every start, and a
# container image replaced by a guest image; a VM job's mounts sent to an agent
# that cannot make them in its guest, and a container runtime's layered root
# taken for it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import VmJob
from js_types import VmImage
from js_wire import JobMount, MountMode, StartKind

from js_server_passes.start import Unsendable
from js_server_passes.testing import image
from js_server_passes.testing_start import (
    build_with,
    guest,
    has_key,
    mount_of,
    mounts_text,
    records,
    refused_with,
    vm_host,
    vm_records,
)


def _held(image: VmImage) -> List[VmImage]:
    """The guest images a host reports: the one `image`."""
    var out = List[VmImage]()
    out.append(image.copy())
    return out^


def test_a_vm_job_starts_as_kind_vm_with_its_guest_image_and_its_booking() raises:
    var made = vm_records()
    var renamed = _held(VmImage.of("renamed", "c" * 64))
    var start = build_with(made[0], made[1], vm_host(renamed^, False, False))
    assert_true(start.kind == StartKind.Vm)
    assert_equal(start.image, guest().as_str())
    assert_equal(len(start.layers), 0)
    assert_equal(start.booked.cpu_millis, UInt64(1500))
    assert_equal(start.booked.memory_bytes, UInt64(1) << 30)
    start.validate()
    start.require_pinned()
    assert_true(start.encode().find('"kind":"vm"').or_else(-1) >= 0)
    assert_true(start.encode().find('"image":"' + guest().as_str() + '"').or_else(-1) >= 0)


def test_a_vm_jobs_outputs_are_sent_in_its_start() raises:
    var made = vm_records()
    var job = made[0].copy()
    var none = build_with(job, made[1], vm_host(_held(guest()), False, False))
    assert_equal(len(none.vm_outputs), 0)
    assert_false(has_key(none, "vm_outputs"))
    var outputs = List[String]()
    outputs.append("/work/out/b")
    outputs.append("/work/out/a")
    job.spec.vm = Optional[VmJob](VmJob(image=guest(), outputs=outputs.copy()))
    var start = build_with(job, made[1], vm_host(_held(guest()), False, False))
    assert_equal(len(start.vm_outputs), 2)
    assert_equal(start.vm_outputs[0], outputs[0])
    assert_equal(start.vm_outputs[1], outputs[1])
    start.validate()


def test_a_vm_job_is_not_sent_to_a_host_that_does_not_report_its_image() raises:
    var made = vm_records()
    var refusal = Unsendable.vm_not_reported(String(guest()))
    assert_equal(refused_with(made[0], made[1], vm_host(List[VmImage](), False, False)), refusal)
    var other = _held(VmImage.of("linux-base", "d" * 64))
    assert_equal(refused_with(made[0], made[1], vm_host(other^, False, False)), refusal)
    assert_equal(
        String(refusal),
        "the job requires the VM image " + String(guest()) + " and the host does not report it",
    )


def test_a_container_job_starts_as_an_action_with_no_kind_on_the_wire() raises:
    var made = records()
    for reported in range(2):
        var held = List[VmImage]()
        if reported == 1:
            held.append(guest())
        var start = build_with(made[0], made[1], vm_host(held^, False, False))
        assert_true(start.kind == StartKind.Action)
        assert_equal(start.image, image())
        assert_false(has_key(start, "kind"))


def test_a_vm_job_with_mounts_is_sent_only_to_a_host_that_reports_vm_mounts() raises:
    var made = vm_records()
    var job = made[0].copy()
    var put = mount_of("/srv/put", "/work/out")
    put.mode = MountMode.ReadWrite
    job.spec.mounts = List[JobMount]()
    job.spec.mounts.append(mount_of("/srv/tree", "/work/src"))
    job.spec.mounts.append(put^)
    for layered in range(2):
        var refusal = refused_with(job, made[1], vm_host(_held(guest()), layered == 1, False))
        assert_equal(refusal, Unsendable.vm_mounts_not_reported(), msg=String(layered))
    for layered in range(2):
        var start = build_with(job, made[1], vm_host(_held(guest()), layered == 1, True))
        assert_true(start.kind == StartKind.Vm, msg=String(layered))
        assert_equal(mounts_text(start.mounts), mounts_text(job.spec.mounts), msg=String(layered))
        assert_equal(len(start.layers), 0, msg=String(layered))
    assert_equal(
        String(Unsendable.vm_mounts_not_reported()),
        "the job runs in a VM with mounts and the host does not report vm-mounts",
    )
    var plain = vm_records()
    _ = build_with(plain[0], made[1], vm_host(_held(guest()), False, False))
    var container = records()
    var host = container[0].copy()
    host.spec.mounts = List[JobMount]()
    host.spec.mounts.append(mount_of("/srv/tree", "/work/src"))
    assert_equal(
        refused_with(host, container[1], vm_host(List[VmImage](), False, True)),
        Unsendable.rootfs_not_reported(),
    )
    _ = build_with(host, container[1], vm_host(List[VmImage](), True, False))


def main() raises:
    test_a_vm_job_starts_as_kind_vm_with_its_guest_image_and_its_booking()
    test_a_vm_jobs_outputs_are_sent_in_its_start()
    test_a_vm_job_is_not_sent_to_a_host_that_does_not_report_its_image()
    test_a_container_job_starts_as_an_action_with_no_kind_on_the_wire()
    test_a_vm_job_with_mounts_is_sent_only_to_a_host_that_reports_vm_mounts()
    print("test_start_vm: PASS")
