# =============================================================================
# test_config.mojo: how the provider is allowed to spend: the images, and the
# settings that start safe.
#
# The port of the unit test of crates/js-provider-gce/src/config.rs
# (a_configuration_starts_safe_and_each_setting_changes_one_thing), split in
# the four cases below. The builder methods return a changed copy and leave
# the configuration they are called on as it was, as the Rust ones consume it.
# The unknown-insert hold is whole milliseconds (`hold_ms`, 600000 by
# default), and the allow-list is `allow_list`, an Optional list.
#
# Catches: a configuration that starts enabled or live, a setting that changes
# more than the one thing it names, an image answered for an architecture it is
# not for, an architecture alias read where only the offer's spelling is, and
# a machine cap of zero.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import SchedulerId

from js_provider_gce.config import ConfigError, GceConfig, Images, Mode
from js_provider_gce.launch import ImagePath, NetworkInterface
from js_provider_gce.model import MachineTypeName, Project

comptime _X86 = "projects/image-project/global/images/js-agent-x86"
comptime _ARM = "projects/image-project/global/images/family/js-agent-arm"


def _image(text: String) raises -> ImagePath:
    var made = ImagePath.new(text)
    assert_true(Bool(made), "an image path is expected: " + text)
    return made.value().copy()


def _network() -> NetworkInterface:
    return NetworkInterface(
        network="global/networks/default",
        subnetwork="regions/region-one/subnetworks/default",
    )


def _no_image_refused(arm64: Optional[ImagePath], x86_64: Optional[ImagePath]) -> Optional[ConfigError]:
    try:
        _ = Images.new(arm64.copy(), x86_64.copy())
    except e:
        return Optional[ConfigError](e^)
    return Optional[ConfigError]()


def _base(machines: Int) raises -> GceConfig:
    var images = Images.new(Optional[ImagePath](), Optional[ImagePath](_image(_X86)))
    return GceConfig.new(
        SchedulerId.new("one"),
        Project.new("sample-project"),
        images^,
        _network(),
        machines,
    )


def test_a_configuration_starts_safe_and_each_setting_changes_one_thing() raises:
    """A configuration starts disabled, in dry-run mode, holding an unknown
    insert for ten minutes and allowing every type; enabling changes only the
    enabled flag, going live only the mode, the hold only the hold and the
    allow-list only the list; none of them changes the configuration it is
    called on."""
    var base = _base(3)
    assert_false(base.enabled)
    assert_true(base.mode == Mode.DryRun)
    assert_equal(base.hold_ms, UInt64(600000))
    assert_false(Bool(base.allow_list))
    assert_equal(base.max_machines, 3)
    assert_equal(base.project.as_str(), "sample-project")
    assert_equal(base.scheduler.as_str(), "one")
    assert_equal(base.network.network, "global/networks/default")
    assert_equal(base.network.subnetwork, "regions/region-one/subnetworks/default")
    var enabled = base.enable()
    assert_true(enabled.enabled)
    assert_true(enabled.mode == Mode.DryRun)
    assert_equal(enabled.hold_ms, UInt64(600000))
    assert_false(base.enabled)
    var live = base.live()
    assert_false(live.enabled)
    assert_true(live.mode == Mode.Live)
    assert_true(base.mode == Mode.DryRun)
    var held = base.unknown_hold_ms(UInt64(5000))
    assert_equal(held.hold_ms, UInt64(5000))
    assert_false(held.enabled)
    assert_true(held.mode == Mode.DryRun)
    assert_equal(base.hold_ms, UInt64(600000))
    var only = List[MachineTypeName]()
    only.append(MachineTypeName("n2-standard-2"))
    var allowed = base.allowed(only^)
    assert_true(Bool(allowed.allow_list))
    assert_equal(len(allowed.allow_list.value()), 1)
    assert_true(allowed.allow_list.value()[0] == MachineTypeName("n2-standard-2"))
    assert_false(allowed.enabled)
    assert_false(Bool(base.allow_list))
    var both = base.enable().live()
    assert_true(both.enabled)
    assert_true(both.mode == Mode.Live)
    assert_true(Mode.Live != Mode.DryRun)
    assert_true(Mode.Live == Mode.Live)


def test_images_need_an_image_for_one_architecture() raises:
    """Images with neither an arm64 nor an x86_64 image are refused, in the
    words of the images key; one of the two, or both, is taken."""
    var refused = _no_image_refused(Optional[ImagePath](), Optional[ImagePath]())
    assert_true(Bool(refused))
    assert_true(refused.value() == ConfigError.NoImage())
    assert_equal(String(refused.value()), "images: must name an image for arm64 or x86_64")
    assert_false(Bool(_no_image_refused(Optional[ImagePath](_image(_ARM)), Optional[ImagePath]())))
    assert_false(Bool(_no_image_refused(Optional[ImagePath](), Optional[ImagePath](_image(_X86)))))
    assert_false(Bool(_no_image_refused(Optional[ImagePath](_image(_ARM)), Optional[ImagePath](_image(_X86)))))


def test_images_read_arm64_and_x86_64_and_nothing_else() raises:
    """The images answer the architecture each is for, as an offer spells it
    (`arm64`, `x86_64`), and nothing for an architecture with no image, for
    the cloud's own spellings (`aarch64`, `ARM64`, `X86_64`) or for any other
    text."""
    var x86 = _image(_X86)
    var arm = _image(_ARM)
    var only_x86 = Images.new(Optional[ImagePath](), Optional[ImagePath](x86.copy()))
    assert_true(only_x86.get("x86_64").value() == x86)
    assert_false(Bool(only_x86.get("arm64")))
    assert_false(Bool(only_x86.get("aarch64")))
    var only_arm = Images.new(Optional[ImagePath](arm.copy()), Optional[ImagePath]())
    assert_true(only_arm.get("arm64").value() == arm)
    assert_false(Bool(only_arm.get("x86_64")))
    var both = Images.new(Optional[ImagePath](arm.copy()), Optional[ImagePath](x86.copy()))
    assert_true(both.get("arm64").value() == arm)
    assert_true(both.get("x86_64").value() == x86)
    var other: List[String] = ["", "aarch64", "ARM64", "X86_64", "amd64", "x86", "arm64 "]
    for text in other:
        assert_false(Bool(both.get(text)), text)


def test_zero_machines_is_one() raises:
    """A machine cap below one is one: a configuration never holds a cap of
    zero, whatever number it is given."""
    assert_equal(_base(0).max_machines, 1)
    assert_equal(_base(-4).max_machines, 1)
    assert_equal(_base(1).max_machines, 1)
    assert_equal(_base(2).max_machines, 2)
    assert_equal(_base(1000).max_machines, 1000)


def main() raises:
    test_a_configuration_starts_safe_and_each_setting_changes_one_thing()
    test_images_need_an_image_for_one_architecture()
    test_images_read_arm64_and_x86_64_and_nothing_else()
    test_zero_machines_is_one()
    print("test_config: PASS")
