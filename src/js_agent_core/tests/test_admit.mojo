# The admission of a start, ported from the admission tests of crates/js-agent/src/lifecycle/machine/mod.rs
# and exclusive.rs: the first rule a start breaks names its refusal, in the order the Rust agent judges
# them, and a start that breaks none is taken with its mounts resolved.
#
# Catches: a rule judged out of order (a tainted host answering "no capacity", a silence answering
# "host jobs not allowed"), a rule that lets its request through ignored (a bundle, a FUSE device, run files,
# host ports, a job file system), a fit judged against what is free where it must be judged against the
# shape, and a mount that leaves its root.

from std.os import mkdir
from std.os.path import realpath
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_types import JobNetwork
from js_wire import Isolation, JobSpec, Limits, Mount, NativeSpec, RunFile, RunSpec
from js_agent_core.admit import Given, Standing, admit
from js_agent_core.config import Capacity, MountRoots
from js_agent_core.exclusive import Hold
from js_agent_core.runtime import Refusal, ResolvedMount


def _spec() -> JobSpec:
    return JobSpec("r1", "lease-r1", Limits(1000, UInt64(1) << 30, None, None, 60_000), image="busybox")


def _standing() -> Standing:
    return Standing(
        False,
        None,
        None,
        False,
        False,
        None,
        Capacity(4000, UInt64(8) << 30, UInt64(1) << 30, [UInt32(0), UInt32(1)]),
        0,
        List[UInt32](),
        True,
    )


def _code(spec: JobSpec, given: Given, standing: Standing) -> String:
    var resolved = List[ResolvedMount]()
    var refused = admit(spec, given, standing, MountRoots(), resolved)
    if refused:
        return refused.value().code.copy()
    return String("taken")


def _why(spec: JobSpec, given: Given, standing: Standing) -> String:
    var resolved = List[ResolvedMount]()
    var refused = admit(spec, given, standing, MountRoots(), resolved)
    if refused:
        return refused.value().why.copy()
    return String()


def test_a_sound_start_is_taken() raises:
    assert_equal(_code(_spec(), Given.nothing(), _standing()), "taken")


def test_a_tainted_host_refuses_before_any_other_rule() raises:
    var standing = _standing()
    standing.tainted = True
    standing.silenced = UInt64(5)
    var spec = _spec()
    spec.isolation = Isolation.Host
    assert_equal(_code(spec, Given.nothing(), standing), "host-tainted")
    assert_equal(_why(spec, Given.nothing(), standing), "this host is tainted")


def test_a_silence_past_the_bound_refuses_with_the_silence() raises:
    var standing = _standing()
    standing.silenced = UInt64(300_000)
    assert_equal(_code(_spec(), Given.nothing(), standing), "silence-stop")
    assert_equal(_why(_spec(), Given.nothing(), standing), "the server was not heard for 300000 ms")


def test_a_bundle_is_refused_on_an_agent_without_a_store() raises:
    var spec = _spec()
    spec.bundle = String("b1")
    assert_equal(_code(spec, Given.nothing(), _standing()), "bundle-unsupported")


def test_a_vm_start_takes_the_runtimes_answer() raises:
    var vm = Given.nothing()
    vm.vm = True
    var standing = _standing()
    standing.vm_refusal = Refusal("vm-unavailable", "this agent runs no VMs")
    assert_equal(_code(_spec(), vm, standing), "vm-unavailable")
    standing.vm_refusal = None
    assert_equal(_code(_spec(), vm, standing), "taken")
    # A VM start's file system and network are the VM's: neither is refused.
    vm.rootfs = True
    var spec = _spec()
    spec.network = JobNetwork.Open
    assert_equal(_code(spec, vm, standing), "taken")


def test_a_container_start_asking_for_what_this_step_lacks_is_refused() raises:
    var xcode = Given.nothing()
    xcode.xcode = True
    assert_equal(_code(_spec(), xcode, _standing()), "xcode-not-held")
    var fuse = Given.nothing()
    fuse.fuse = True
    assert_equal(_code(_spec(), fuse, _standing()), "fuse-jobs-not-allowed")
    var device = Given.nothing()
    device.fuse_device = True
    assert_equal(_code(_spec(), device, _standing()), "fuse-device-not-allowed")
    var rootfs = Given.nothing()
    rootfs.rootfs = True
    assert_equal(_code(_spec(), rootfs, _standing()), "rootfs-unsupported-here")
    var ports = Given.nothing()
    ports.host_ports = True
    assert_equal(_code(_spec(), ports, _standing()), "input-not-allowed")
    var spec = _spec()
    spec.network = JobNetwork.Open
    assert_equal(_code(spec, Given.nothing(), _standing()), "egress-unchecked")
    var native = _spec()
    native.native = NativeSpec("/usr/bin/clang")
    assert_equal(_code(native, Given.nothing(), _standing()), "native-unsupported")
    var run = _spec()
    run.run = RunSpec("/bin/true")
    assert_equal(_code(run, Given.nothing(), _standing()), "run-unsupported")


def test_a_host_start_needs_consent_and_takes_no_run_files() raises:
    var spec = _spec()
    spec.isolation = Isolation.Host
    spec.network = JobNetwork.Open
    assert_equal(_code(spec, Given.nothing(), _standing()), "host-jobs-not-allowed")
    var standing = _standing()
    standing.allow_host_jobs = True
    assert_equal(_code(spec, Given.nothing(), standing), "taken")
    spec.files.append(RunFile("f", "x"))
    assert_equal(_code(spec, Given.nothing(), standing), "files-need-container")
    var contained = _spec()
    contained.files.append(RunFile("f", "x"))
    assert_equal(_code(contained, Given.nothing(), standing), "files-unsupported")


def test_a_host_held_whole_takes_only_its_ready_lease() raises:
    var standing = _standing()
    standing.exclusive = Hold("whole", False, False)
    assert_equal(_why(_spec(), Given.nothing(), standing), "this host is held whole for another lease")
    var own = JobSpec("w1", "whole", Limits(1000, 1, None, None, 60_000), image="busybox")
    assert_equal(_why(own, Given.nothing(), standing), "this host is not ready for its whole-node lease")
    standing.exclusive = Hold("whole", True, False)
    assert_equal(_code(own, Given.nothing(), standing), "taken")


def test_a_gpu_is_judged_against_the_runtime_then_the_shape_then_what_is_free() raises:
    var spec = _spec()
    spec.gpu_indices = [UInt32(1)]
    assert_equal(_code(spec, Given.nothing(), _standing()), "gpu-unsupported")
    var standing = _standing()
    standing.supports_gpus = True
    assert_equal(_code(spec, Given.nothing(), standing), "taken")
    standing.used_gpus = [UInt32(1)]
    assert_equal(_code(spec, Given.nothing(), standing), "no-capacity")
    spec.gpu_indices = [UInt32(7)]
    assert_equal(_code(spec, Given.nothing(), standing), "limits-exceed-shape")


def test_the_shape_bounds_a_start_and_what_is_free_bounds_it_next() raises:
    var cpu = _spec()
    cpu.limits.cpu_millis = 4001
    assert_equal(_code(cpu, Given.nothing(), _standing()), "limits-exceed-shape")
    var memory = _spec()
    memory.limits.memory_bytes = (UInt64(8) << 30) + 1
    assert_equal(_why(memory, Given.nothing(), _standing()), "the job is larger than the machine")
    var disk = _spec()
    disk.limits.disk_bytes = (UInt64(1) << 30) + 1
    assert_equal(_code(disk, Given.nothing(), _standing()), "limits-exceed-shape")
    disk.limits.disk_bytes = UInt64(1) << 29
    var standing = _standing()
    standing.used_disk = (UInt64(1) << 29) + 1
    assert_equal(_why(disk, Given.nothing(), standing), "the job does not fit what is free")
    standing.used_disk = UInt64(2) << 30
    assert_equal(_code(disk, Given.nothing(), standing), "no-capacity")
    var full = _standing()
    full.has_room = False
    assert_equal(_code(_spec(), Given.nothing(), full), "no-capacity")


def test_a_mount_resolves_under_its_root_and_any_other_is_refused() raises:
    var root = realpath(mkdtemp())
    mkdir(root + "/input")
    var roots = MountRoots()
    roots.add("data", root)
    var spec = _spec()
    spec.mounts.append(Mount("data", "input", True))
    var resolved = List[ResolvedMount]()
    var refused = admit(spec, Given.nothing(), _standing(), roots, resolved)
    assert_false(Bool(refused))
    assert_equal(len(resolved), 1)
    assert_equal(resolved[0].host, root + "/input")
    assert_equal(resolved[0].target, "input")
    assert_true(resolved[0].ro)
    var other = _spec()
    other.mounts.append(Mount("logs", "input", True))
    resolved = List[ResolvedMount]()
    refused = admit(other, Given.nothing(), _standing(), roots, resolved)
    assert_equal(refused.value().code, "invalid-mount")
    assert_equal(refused.value().why, "the mount names no root of this agent: logs")
    var missing = _spec()
    missing.mounts.append(Mount("data", "absent", False))
    refused = admit(missing, Given.nothing(), _standing(), roots, resolved)
    assert_equal(refused.value().why, "the mount data/absent does not exist")
    var above = _spec()
    above.mounts.append(Mount("data", "..", True))
    refused = admit(above, Given.nothing(), _standing(), roots, resolved)
    assert_equal(refused.value().why, "the mount data/.. leaves its root")


def main() raises:
    test_a_sound_start_is_taken()
    test_a_tainted_host_refuses_before_any_other_rule()
    test_a_silence_past_the_bound_refuses_with_the_silence()
    test_a_bundle_is_refused_on_an_agent_without_a_store()
    test_a_vm_start_takes_the_runtimes_answer()
    test_a_container_start_asking_for_what_this_step_lacks_is_refused()
    test_a_host_start_needs_consent_and_takes_no_run_files()
    test_a_host_held_whole_takes_only_its_ready_lease()
    test_a_gpu_is_judged_against_the_runtime_then_the_shape_then_what_is_free()
    test_the_shape_bounds_a_start_and_what_is_free_bounds_it_next()
    test_a_mount_resolves_under_its_root_and_any_other_is_refused()
    print("test_admit: PASS")
