# =============================================================================
# test_validate_vm.mojo: the checks of a job that runs in a VM (`spec.runtime`,
# `spec.vm`), called through js_job_service.validate.
#
# The port of crates/js-lease-server/src/job_api/validate_vm_tests.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs._wire_eq import job_mount_eq
from js_proto.job import Accelerator as AcceleratorMsg
from js_proto.job import Constraints as ConstraintsMsg
from js_proto.job import Isolation as IsolationMsg
from js_proto.job import JobFile as JobFileMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import MountMode as MountModeMsg
from js_proto.job import Needs as NeedsMsg
from js_proto.job import NetworkLevel as NetworkLevelMsg
from js_proto.job import Runtime as RuntimeMsg
from js_proto.job import VmSpec
from js_types import MAX_VM_OUTPUTS, VmImage
from js_wire import JobMount, MountMode, MountSource, Propagation

from js_job_service.validate import Fault
from js_job_service.validate_host import default_constraints, default_needs
from js_job_service.validate_rig import (
    caps_text,
    fault,
    fault_or_ok,
    forward,
    host_layers,
    image,
    mount_in,
    one_host_port,
    one_mount,
    provider_mount,
    read_only,
    repeat,
    valid,
    wire,
)


def guest() -> String:
    """The guest image reference every VM job of these tests names."""
    return String("guest@sha256:", repeat("c", 64))


def vm_of(outputs: List[String]) -> Optional[VmSpec]:
    """A VM job's `vm` message with the image of `guest()` and `outputs`."""
    return Optional[VmSpec](VmSpec(guest(), outputs.copy()))


def as_vm(mut spec: JobSpecMsg, outputs: List[String]):
    """Makes the job a VM job with `outputs`: runtime `vm`, the `vm` message,
    and no image."""
    spec.runtime = RuntimeMsg(RuntimeMsg.RUNTIME_VM)
    spec.vm = vm_of(outputs)
    spec.image = ""


def one_output() -> List[String]:
    return ["/out/a"]


def vm_spec() -> JobSpecMsg:
    """A VM job with one output."""
    var spec = wire("job-1")
    as_vm(spec, one_output())
    return spec^


def test_a_vm_job_is_recorded_with_its_image_and_outputs_and_needs_no_image() raises:
    var spec = wire("job-1")
    as_vm(spec, ["/out/b", "/out/a"])
    spec.command = "relative"
    var got = valid(spec)
    assert_true(got.spec.vm.value().image == VmImage.parse(guest()))
    assert_equal(len(got.spec.vm.value().outputs), 2)
    assert_equal(got.spec.vm.value().outputs[0], "/out/b")
    assert_equal(got.spec.vm.value().outputs[1], "/out/a")
    assert_false(Bool(got.spec.image))
    assert_equal(len(got.spec.layers), 0)
    var plain = wire("job-1")
    plain.runtime = RuntimeMsg(RuntimeMsg.RUNTIME_CONTAINER)
    assert_false(Bool(valid(plain).spec.vm))
    assert_false(Bool(valid(wire("job-1")).spec.vm))


def test_a_vm_job_may_name_no_outputs() raises:
    var spec = wire("job-1")
    as_vm(spec, List[String]())
    assert_equal(len(valid(spec).spec.vm.value().outputs), 0)


def test_the_runtime_and_the_vm_message_must_agree() raises:
    var no_vm = wire("job-1")
    no_vm.runtime = RuntimeMsg(RuntimeMsg.RUNTIME_VM)
    assert_equal(fault(no_vm), Fault.field("spec.vm"))
    var runtimes = [RuntimeMsg.RUNTIME_UNSPECIFIED, RuntimeMsg.RUNTIME_CONTAINER]
    for runtime in runtimes:
        var stray = wire("job-1")
        stray.runtime = RuntimeMsg(runtime)
        stray.vm = vm_of(List[String]())
        assert_equal(fault(stray), Fault.field("spec.vm"))
    var unknown = wire("job-1")
    unknown.runtime = RuntimeMsg(99)
    assert_equal(fault(unknown), Fault.field("spec.runtime"))


def test_a_vm_image_that_is_not_a_digest_reference_is_refused() raises:
    var images: List[String] = [
        "",
        "guest:latest",
        "guest@sha256:abc",
        String("Guest@sha256:", repeat("c", 64)),
    ]
    for given in images:
        var spec = vm_spec()
        spec.vm = Optional[VmSpec](VmSpec(given.copy(), List[String]()))
        assert_equal(fault(spec), Fault.field("spec.vm.image"))


def _paths(count: Int) -> List[String]:
    var out = List[String]()
    for at in range(count):
        out.append(String("/out/", at))
    return out^


def test_vm_outputs_are_at_most_64_absolute_distinct_paths() raises:
    assert_equal(MAX_VM_OUTPUTS, 64)
    var sixty_four = wire("job-1")
    as_vm(sixty_four, _paths(64))
    assert_false(Bool(fault_or_ok(sixty_four)))
    var sixty_five = wire("job-1")
    as_vm(sixty_five, _paths(65))
    assert_equal(fault_or_ok(sixty_five).value(), Fault.field("spec.vm.outputs"))
    var bad: List[List[String]] = [
        ["relative/path"],
        ["/out/../escape"],
        ["/out/a", "/out/a"],
        ["/out/a", "/OUT/A"],
    ]
    for outputs in bad:
        var spec = wire("job-1")
        as_vm(spec, outputs)
        assert_equal(fault(spec), Fault.field("spec.vm.outputs"))


def test_a_vm_job_is_refused_what_a_vm_cannot_give() raises:
    var with_image = vm_spec()
    with_image.image = image()
    assert_equal(fault(with_image), Fault.field("spec.image"))
    var with_layers = vm_spec()
    with_layers.layers = host_layers(1)
    assert_equal(fault(with_layers), Fault.field("spec.layers"))
    var no_command = vm_spec()
    no_command.command = ""
    assert_equal(fault(no_command), Fault.field("spec.command"))
    var gpus = vm_spec()
    var gpu_needs = default_needs()
    gpu_needs.gpus = 1
    gpu_needs.gpu_class = "nvidia-a100"
    gpus.needs = Optional[NeedsMsg](gpu_needs^)
    assert_equal(fault(gpus), Fault.field("spec.needs.gpus"))
    var accelerated = vm_spec()
    var accel = default_constraints()
    accel.accelerator = Optional[AcceleratorMsg](
        AcceleratorMsg(
            vendor=Optional[String]("nvidia"),
            model=None,
            count=None,
            memory_per_device_gib=None,
            interconnect=None,
            form_factor=None,
        )
    )
    accelerated.constraints = Optional[ConstraintsMsg](accel^)
    assert_equal(
        fault(accelerated), Fault.field("spec.constraints.accelerator")
    )
    var whole = vm_spec()
    var whole_needs = default_needs()
    whole_needs.whole_host = True
    whole.needs = Optional[NeedsMsg](whole_needs^)
    assert_equal(fault(whole), Fault.field("spec.needs.wholeHost"))
    var hosted = vm_spec()
    var host = default_constraints()
    host.isolation = IsolationMsg(IsolationMsg.ISOLATION_HOST)
    hosted.constraints = Optional[ConstraintsMsg](host^)
    assert_equal(fault(hosted), Fault.field("spec.constraints.isolation"))
    # Left to the host's admission: its network, a port and a file.
    var left = wire("job-1")
    as_vm(left, List[String]())
    left.network = NetworkLevelMsg(NetworkLevelMsg.NETWORK_LEVEL_OPEN)
    left.ports = [forward(8080, 80)]
    left.files = [JobFileMsg(String("token"), String("x"))]
    assert_true(Bool(valid(left).spec.vm))


def test_a_vm_job_with_mounts_asks_for_vm_mounts_and_its_providers_not_a_layered_root() raises:
    var spec = wire("job-1")
    as_vm(spec, ["/work/.kbf-out/pack"])
    spec.mounts = [
        provider_mount("tierstore", "tree-1", "/work/src"),
        mount_in(MountModeMsg.MOUNT_MODE_READ_WRITE, "/work/.kbf-out"),
    ]
    var got = valid(spec)
    assert_equal(len(got.spec.mounts), 2)
    assert_true(
        job_mount_eq(
            got.spec.mounts[0],
            JobMount(
                source=MountSource.from_provider("tierstore", "tree-1"),
                target="/work/src",
                mode=MountMode.ReadOnly,
                sub_path=None,
                no_exec=False,
                propagation=Propagation.Private,
            ),
        )
    )
    assert_true(
        job_mount_eq(
            got.spec.mounts[1],
            JobMount(
                source=MountSource.from_host_path("/src/work/.kbf-out"),
                target="/work/.kbf-out",
                mode=MountMode.ReadWrite,
                sub_path=None,
                no_exec=False,
                propagation=Propagation.Private,
            ),
        )
    )
    assert_equal(caps_text(got), "mount-provider.tierstore=true;vm-mounts=true")
    assert_true(got.wanted.vm_mounts)
    assert_false(got.wanted.layered_rootfs)
    assert_equal(len(got.wanted.mount_providers), 1)
    assert_equal(got.wanted.mount_providers[0], "tierstore")
    assert_equal(got.spec.vm.value().outputs[0], "/work/.kbf-out/pack")


def test_only_a_vm_job_with_mounts_asks_for_vm_mounts() raises:
    var plain = wire("job-1")
    as_vm(plain, List[String]())
    var plain_got = valid(plain)
    assert_equal(caps_text(plain_got), "")
    assert_false(plain_got.wanted.vm_mounts or plain_got.wanted.layered_rootfs)
    var container = wire("job-1")
    container.mounts = one_mount()
    var container_got = valid(container)
    assert_equal(caps_text(container_got), "layered-rootfs=true")
    assert_false(container_got.wanted.vm_mounts)
    assert_true(container_got.wanted.layered_rootfs)
    var ported = wire("job-1")
    as_vm(ported, List[String]())
    ported.host_ports = one_host_port(8080, None)
    var ported_got = valid(ported)
    assert_equal(caps_text(ported_got), "layered-rootfs=true")
    assert_false(ported_got.wanted.vm_mounts)
    assert_true(ported_got.wanted.layered_rootfs)
    var both = wire("job-1")
    as_vm(both, List[String]())
    both.mounts = one_mount()
    both.host_ports = one_host_port(8080, None)
    var both_got = valid(both)
    assert_equal(caps_text(both_got), "layered-rootfs=true;vm-mounts=true")
    assert_true(both_got.wanted.vm_mounts and both_got.wanted.layered_rootfs)


def test_a_vm_job_names_at_most_eight_read_only_mounts() raises:
    var eight = wire("job-1")
    as_vm(eight, List[String]())
    eight.mounts = read_only(8)
    eight.mounts.insert(0, mount_in(MountModeMsg.MOUNT_MODE_READ_WRITE, "/work/out"))
    assert_equal(len(valid(eight).spec.mounts), 9)
    var nine = vm_spec()
    nine.mounts = read_only(9)
    nine.mounts.append(mount_in(MountModeMsg.MOUNT_MODE_READ_WRITE, "/work/out"))
    assert_equal(fault(nine), Fault.field("spec.mounts"))
    var container = wire("job-1")
    container.mounts = read_only(9)
    assert_equal(len(valid(container).spec.mounts), 9)


def test_a_vm_job_names_one_read_write_mount_and_no_copy_on_write_mount() raises:
    var rw_mode = MountModeMsg.MOUNT_MODE_READ_WRITE
    var cow_mode = MountModeMsg.MOUNT_MODE_COPY_ON_WRITE
    var second = vm_spec()
    second.mounts = [mount_in(rw_mode, "/work/a"), mount_in(rw_mode, "/work/b")]
    assert_equal(fault(second), Fault.entry("mounts", 1, "mode"))
    var later = vm_spec()
    later.mounts = read_only(2)
    later.mounts.append(mount_in(rw_mode, "/work/a"))
    later.mounts.append(mount_in(rw_mode, "/work/b"))
    assert_equal(fault(later), Fault.entry("mounts", 3, "mode"))
    var first = vm_spec()
    first.mounts = [mount_in(cow_mode, "/work/c")]
    assert_equal(fault(first), Fault.entry("mounts", 0, "mode"))
    var after = vm_spec()
    after.mounts = [mount_in(rw_mode, "/work/a"), mount_in(cow_mode, "/work/c")]
    assert_equal(fault(after), Fault.entry("mounts", 1, "mode"))
    var container = wire("job-1")
    container.mounts = [
        mount_in(rw_mode, "/a"),
        mount_in(rw_mode, "/b"),
        mount_in(cow_mode, "/c"),
    ]
    assert_equal(len(valid(container).spec.mounts), 3)


def test_a_vm_mount_at_or_below_a_guest_place_is_refused() raises:
    var targets: List[String] = ["/inputs", "/inputs/a", "/outputs", "/outputs/m/0"]
    for at in range(len(targets)):
        var spec = vm_spec()
        spec.mounts = read_only(at)
        spec.mounts.append(
            mount_in(MountModeMsg.MOUNT_MODE_READ_ONLY, targets[at])
        )
        assert_equal(fault(spec), Fault.entry("mounts", at, "target"))
        var container = wire("job-1")
        container.mounts = [mount_in(MountModeMsg.MOUNT_MODE_READ_ONLY, targets[at])]
        assert_equal(len(valid(container).spec.mounts), 1)
    var near = wire("job-1")
    as_vm(near, List[String]())
    near.mounts = [
        mount_in(MountModeMsg.MOUNT_MODE_READ_ONLY, "/inputsx"),
        mount_in(MountModeMsg.MOUNT_MODE_READ_ONLY, "/outputs-old"),
        mount_in(MountModeMsg.MOUNT_MODE_READ_ONLY, "/work/inputs"),
    ]
    assert_equal(len(valid(near).spec.mounts), 3)


def test_a_vm_jobs_mounts_are_judged_in_order_after_its_other_fields() raises:
    var cow = MountModeMsg.MOUNT_MODE_COPY_ON_WRITE
    var ro = MountModeMsg.MOUNT_MODE_READ_ONLY
    var both = vm_spec()
    both.mounts = [mount_in(cow, "/inputs")]
    assert_equal(fault(both), Fault.entry("mounts", 0, "target"))
    var mode_first = vm_spec()
    mode_first.mounts = [mount_in(cow, "/work/a"), mount_in(ro, "/outputs")]
    assert_equal(fault(mode_first), Fault.entry("mounts", 0, "mode"))
    var layers = vm_spec()
    layers.layers = host_layers(1)
    layers.mounts = [mount_in(cow, "/work/a")]
    assert_equal(fault(layers), Fault.field("spec.layers"))


def test_a_vm_output_outside_the_put_mount_is_still_accepted() raises:
    var outside = wire("job-1")
    as_vm(outside, ["/elsewhere/pack"])
    outside.mounts = [mount_in(MountModeMsg.MOUNT_MODE_READ_WRITE, "/work/out")]
    assert_equal(len(valid(outside).spec.mounts), 1)
    var no_put = wire("job-1")
    as_vm(no_put, ["/work/out/pack"])
    no_put.mounts = read_only(1)
    assert_equal(len(valid(no_put).spec.mounts), 1)


def main() raises:
    test_a_vm_job_is_recorded_with_its_image_and_outputs_and_needs_no_image()
    test_a_vm_job_may_name_no_outputs()
    test_the_runtime_and_the_vm_message_must_agree()
    test_a_vm_image_that_is_not_a_digest_reference_is_refused()
    test_vm_outputs_are_at_most_64_absolute_distinct_paths()
    test_a_vm_job_is_refused_what_a_vm_cannot_give()
    test_a_vm_job_with_mounts_asks_for_vm_mounts_and_its_providers_not_a_layered_root()
    test_only_a_vm_job_with_mounts_asks_for_vm_mounts()
    test_a_vm_job_names_at_most_eight_read_only_mounts()
    test_a_vm_job_names_one_read_write_mount_and_no_copy_on_write_mount()
    test_a_vm_mount_at_or_below_a_guest_place_is_refused()
    test_a_vm_jobs_mounts_are_judged_in_order_after_its_other_fields()
    test_a_vm_output_outside_the_put_mount_is_still_accepted()
    print("test_validate_vm: PASS")
