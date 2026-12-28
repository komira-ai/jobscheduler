# =============================================================================
# test_caps.mojo: `PlatformCaps`, what a platform could ever run.
#
# Ports of the tests of `crates/js-platform/src/lib.rs`:
#   capabilities_admit_only_what_is_inside_them
#   gpu_models_are_compared_by_their_family
#   a_union_holds_both_sides
# and adds the refusals the Rust file leaves to its callers: a name that is no
# model compared as written, a request that names its GPUs by class and by
# need, the union with itself, and a copy that does not share its sets.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_platform import MemberSet, PlatformCaps
from js_types import (
    AcceleratorNeed,
    Arch,
    JobNetwork,
    Model,
    Os,
    Requirements,
    Resources,
)


def wanting(
    os: Optional[String],
    arch: Optional[String],
    gpus: UInt64,
    class_: Optional[String],
) raises -> Requirements:
    return Requirements(
        resources=Resources.new(1000, UInt64(1) << 30, gpus, class_.copy()),
        disk_bytes=Optional[UInt64](),
        os=os.copy(),
        arch=arch.copy(),
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def oses(*members: Os) -> MemberSet[Os]:
    var out = MemberSet[Os]()
    for m in members:
        _ = out.insert(m)
    return out^


def arches(*members: Arch) -> MemberSet[Arch]:
    var out = MemberSet[Arch]()
    for m in members:
        _ = out.insert(m)
    return out^


def names(*members: String) -> MemberSet[String]:
    var out = MemberSet[String]()
    for m in members:
        _ = out.insert(m)
    return out^


def linux_a10() -> PlatformCaps:
    return PlatformCaps.new(
        oses(Os.Linux), arches(Arch.X86_64), names("nvidia-a10"), False
    )


def test_capabilities_admit_only_what_is_inside_them() raises:
    """No os, arch or GPU named admits anything; a named os, arch and GPU
    class must each be in the sets; a name that is no os or arch is admitted
    by none."""
    var caps = linux_a10()
    var none = Optional[String]()
    assert_true(caps.admits(wanting(none, none, 0, none)))
    assert_true(caps.admits(wanting(String("linux"), String("x86_64"), 1, String("nvidia-a10"))))
    assert_true(caps.admits(wanting(none, none, 2, String("nvidia-a10"))))
    assert_false(caps.admits(wanting(String("macos"), none, 0, none)))
    assert_false(caps.admits(wanting(String("plan9"), none, 0, none)))
    assert_false(caps.admits(wanting(none, String("arm64"), 0, none)))
    assert_false(caps.admits(wanting(none, String("sparc"), 0, none)))
    assert_false(caps.admits(wanting(none, none, 1, String("nvidia-h100"))))
    assert_false(PlatformCaps().admits(wanting(none, none, 1, String("nvidia-a10"))))


def test_the_architecture_alias_is_read_as_arm64() raises:
    """A request that names `aarch64` is admitted by a platform that lists
    `arm64`, as the architecture parser reads it."""
    var arm = PlatformCaps.new(oses(Os.Linux), arches(Arch.Arm64), MemberSet[String](), False)
    var none = Optional[String]()
    assert_true(arm.admits(wanting(none, String("aarch64"), 0, none)))
    assert_false(linux_a10().admits(wanting(none, String("aarch64"), 0, none)))


def _a100(listed: String) -> PlatformCaps:
    return PlatformCaps.new(oses(Os.Linux), arches(Arch.X86_64), names(listed), False)


def test_gpu_models_are_compared_by_their_family() raises:
    """A request for a variant is admitted by a platform that lists another
    variant of its family or the family itself, a request for another family
    is not, the model of the request's accelerator need is used before its
    booked class, and a class that is not a model name is compared as
    written."""
    var none = Optional[String]()
    var variant = wanting(none, none, 1, String("nvidia-a100-sxm4-40gb"))
    assert_true(_a100("nvidia-a100-sxm4-80gb").admits(variant))
    assert_true(_a100("nvidia-a100").admits(variant))
    assert_false(_a100("nvidia-h100").admits(variant))
    var by_need = wanting(none, none, 0, none)
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse("nvidia-a100"))
    by_need.accelerator = Optional[AcceleratorNeed](need^)
    assert_true(_a100("nvidia-a100-sxm4-80gb").admits(by_need))
    assert_false(_a100("nvidia-h100").admits(by_need))
    var odd = wanting(none, none, 1, String("A100_X"))
    assert_true(_a100("A100_X").admits(odd))
    assert_false(_a100("A100_Y").admits(odd))


def test_an_accelerator_need_without_a_model_falls_back_to_the_booked_class() raises:
    """A need that names no model leaves the booked GPU class to decide, so
    a platform without that class refuses and one with it admits."""
    var none = Optional[String]()
    var asked = wanting(none, none, 1, String("nvidia-a10"))
    asked.accelerator = Optional[AcceleratorNeed](AcceleratorNeed.default())
    assert_true(linux_a10().admits(asked))
    assert_false(_a100("nvidia-a100").admits(asked))


def test_a_union_holds_both_sides() raises:
    """A union holds every member of both sides and a whole host when either
    has one, and the union with nothing changes nothing."""
    var mac = PlatformCaps.new(oses(Os.Macos), arches(Arch.Arm64), MemberSet[String](), True)
    var both = linux_a10().union(mac)
    assert_true(both.os == oses(Os.Linux, Os.Macos))
    assert_true(both.arch == arches(Arch.X86_64, Arch.Arm64))
    assert_true(both.accelerators == linux_a10().accelerators)
    assert_true(both.whole_host)
    assert_true(linux_a10().union(PlatformCaps()) == linux_a10())


def test_a_whole_host_of_the_receiver_survives_a_union() raises:
    """The union keeps a whole host the receiver already offers when the other
    side offers none."""
    var whole = PlatformCaps.new(MemberSet[Os](), MemberSet[Arch](), MemberSet[String](), True)
    assert_true(whole^.union(PlatformCaps()).whole_host)
    assert_false(PlatformCaps().union(PlatformCaps()).whole_host)


def test_capabilities_compare_by_every_field() raises:
    """Two capabilities are equal only when their os, arch, accelerators and
    whole-host flag all agree, and a copy does not share its sets."""
    var base = linux_a10()
    assert_true(base == base.copy())
    assert_false(base == PlatformCaps.new(oses(Os.Macos), arches(Arch.X86_64), names("nvidia-a10"), False))
    assert_false(base == PlatformCaps.new(oses(Os.Linux), arches(Arch.Arm64), names("nvidia-a10"), False))
    assert_false(base == PlatformCaps.new(oses(Os.Linux), arches(Arch.X86_64), names("nvidia-h100"), False))
    assert_false(base == PlatformCaps.new(oses(Os.Linux), arches(Arch.X86_64), names("nvidia-a10"), True))
    var copy = base.copy()
    _ = copy.os.insert(Os.Macos)
    assert_equal(len(base.os), 1)
    assert_equal(len(copy.os), 2)


def main() raises:
    test_capabilities_admit_only_what_is_inside_them()
    test_the_architecture_alias_is_read_as_arm64()
    test_gpu_models_are_compared_by_their_family()
    test_an_accelerator_need_without_a_model_falls_back_to_the_booked_class()
    test_a_union_holds_both_sides()
    test_a_whole_host_of_the_receiver_survives_a_union()
    test_capabilities_compare_by_every_field()
    print("test_caps: PASS")
