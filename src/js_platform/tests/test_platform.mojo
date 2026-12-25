# =============================================================================
# test_platform.mojo: the three required calls of `ContainerPlatform`.
#
# The Rust test `undeclared_operations_answer_not_built`
# (crates/js-platform/tests/trait_defaults.rs) checks the five hostless calls,
# which the port does not carry; its last three assertions (a platform that
# implements only the three required calls answers its id, its capabilities
# and `can_ever_serve`) are ported here as
# `test_a_platform_answers_its_three_calls`.
# =============================================================================

from std.testing import assert_false, assert_true

from js_platform import ContainerPlatform, MemberSet, PlatformCaps, PlatformId
from js_types import JobNetwork, Requirements, Resources


@fieldwise_init
struct Minimal(ContainerPlatform, Copyable, Movable):
    """A platform that implements only the three required calls."""

    def id(self) -> PlatformId:
        return PlatformId("minimal")

    def capabilities(self) -> PlatformCaps:
        return PlatformCaps()

    def can_ever_serve(self, r: Requirements) -> Bool:
        return False


def _requirements() raises -> Requirements:
    return Requirements(
        resources=Resources.new(1000, UInt64(1) << 30, 0, Optional[String]()),
        disk_bytes=None,
        os=None,
        arch=None,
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


def _serves[P: ContainerPlatform](platform: P, r: Requirements) -> Bool:
    return platform.can_ever_serve(r)


def test_a_platform_answers_its_three_calls() raises:
    """A platform answers its name, its capabilities and whether it could ever
    serve a requirement, through the trait."""
    var platform = Minimal()
    assert_true(platform.id() == PlatformId("minimal"))
    assert_true(platform.capabilities() == PlatformCaps())
    assert_false(_serves(platform.copy(), _requirements()))


def main() raises:
    test_a_platform_answers_its_three_calls()
    print("test_platform: PASS")
