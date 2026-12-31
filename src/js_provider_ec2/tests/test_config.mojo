# =============================================================================
# test_config.mojo: how the provider is allowed to spend (the images, the
# configuration, the mode) and what a failed launch means for its acquire (the
# refusal table).
#
# The port of the unit test of crates/js-provider-ec2/src/config.rs, of
# images_are_found_by_the_architecture_an_offer_spells (crates/js-provider-ec2/
# tests/offline/config.rs) and of every_listed_cloud_error_maps_to_its_constant
# (crates/js-provider-ec2/tests/offline/refusal.rs). The second test of that
# file, a_refused_launch_frees_the_room_and_an_unknown_one_keeps_it, runs a
# provider over the fake cloud and is part of test_acquire.mojo.
#
# The API these tests assume (js_provider_ec2/config.mojo, refusal.mojo):
#   Mode comptime values DryRun and Live (Equatable, Writable as their names).
#   ConfigError.NoImage() (Equatable, Writable as the Rust text).
#   Images.new(arm64: Optional[ImageId], x86_64: Optional[ImageId]) raises
#     ConfigError -> Images; get(self, arch: String) -> Optional[ImageId].
#   Ec2Config.new(scheduler, region, images, max_machines: Int) with the public
#     fields scheduler, region, images, max_machines, enabled: Bool, mode: Mode,
#     unknown_hold_ns: UInt64 (nanoseconds), allowed: Optional[List[InstanceType]];
#     the builders enable(self), live(self), with_unknown_hold(self, ns: UInt64),
#     with_allowed(self, types: List[InstanceType]) each return a changed copy and
#     leave the receiver as it was.
#   launch_answer(error: ApiError) -> js_elastic.Acquired.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Reason, Refusal, RefusalCode, SchedulerId

from js_provider_ec2.config import ConfigError, Ec2Config, Images, Mode
from js_provider_ec2.error import ApiError
from js_provider_ec2.launch import ImageId
from js_provider_ec2.model import InstanceType, Region
from js_provider_ec2.refusal import launch_answer


comptime _TEN_MINUTES_NS: UInt64 = 600_000_000_000


def _image(text: String) raises -> ImageId:
    return ImageId.new(text).value()


def _no_images() -> Optional[ConfigError]:
    try:
        _ = Images.new(Optional[ImageId](), Optional[ImageId]())
    except e:
        return Optional[ConfigError](e^)
    return Optional[ConfigError]()


def test_images_are_found_by_the_architecture_an_offer_spells() raises:
    """Images must name at least one architecture; an image is found by the
    architecture an offer spells (`arm64` or `x86_64`) and by no other text; an
    architecture with no image has none."""
    var refused = _no_images()
    assert_true(Bool(refused))
    assert_true(refused.value() == ConfigError.NoImage())
    assert_equal(String(refused.value()), "images: must name an image for arm64 or x86_64")
    var both = Images.new(Optional[ImageId](_image("ami-01234567")), Optional[ImageId](_image("ami-89abcdef")))
    assert_true(both.get("arm64").value() == _image("ami-01234567"))
    assert_true(both.get("x86_64").value() == _image("ami-89abcdef"))
    assert_false(Bool(both.get("aarch64")))
    assert_false(Bool(both.get("")))
    assert_false(Bool(both.get("ARM64")))
    var arm_only = Images.new(Optional[ImageId](_image("ami-01234567")), Optional[ImageId]())
    assert_true(Bool(arm_only.get("arm64")))
    assert_false(Bool(arm_only.get("x86_64")))
    var x86_only = Images.new(Optional[ImageId](), Optional[ImageId](_image("ami-89abcdef")))
    assert_true(Bool(x86_only.get("x86_64")))
    assert_false(Bool(x86_only.get("arm64")))


def test_a_mode_names_itself() raises:
    """The two modes are different and print their names."""
    assert_true(Mode.Live != Mode.DryRun)
    assert_true(Mode.Live == Mode.Live)
    assert_equal(String(Mode.DryRun), "DryRun")
    assert_equal(String(Mode.Live), "Live")


def _base() raises -> Ec2Config:
    var images = Images.new(Optional[ImageId](), Optional[ImageId](_image("ami-01234567")))
    return Ec2Config.new(SchedulerId.new("one"), Region.new("region-a"), images^, 3)


def test_a_configuration_starts_safe_and_each_setting_changes_one_thing() raises:
    """A configuration starts disabled, in dry-run mode, holding an unknown
    launch for ten minutes and allowing every type; each setting changes only
    what it names and leaves the configuration it was made from as it was."""
    var base = _base()
    assert_false(base.enabled)
    assert_true(base.mode == Mode.DryRun)
    assert_equal(base.unknown_hold_ns, _TEN_MINUTES_NS)
    assert_false(Bool(base.allowed))
    assert_equal(base.max_machines, 3)
    assert_equal(base.region.as_str(), "region-a")
    assert_equal(base.scheduler.as_str(), "one")
    var enabled = base.enable()
    assert_true(enabled.enabled)
    assert_true(enabled.mode == Mode.DryRun)
    assert_equal(enabled.unknown_hold_ns, _TEN_MINUTES_NS)
    var live = base.live()
    assert_false(live.enabled)
    assert_true(live.mode == Mode.Live)
    var held = base.with_unknown_hold(5_000_000_000)
    assert_equal(held.unknown_hold_ns, UInt64(5_000_000_000))
    assert_false(held.enabled)
    assert_true(held.mode == Mode.DryRun)
    var only = List[InstanceType]()
    only.append(InstanceType("m7.large"))
    var allowed = base.with_allowed(only)
    assert_equal(len(allowed.allowed.value()), 1)
    assert_true(allowed.allowed.value()[0] == InstanceType("m7.large"))
    assert_false(allowed.enabled)
    # The configuration the settings were made from is unchanged.
    assert_false(base.enabled)
    assert_true(base.mode == Mode.DryRun)
    assert_equal(base.unknown_hold_ns, _TEN_MINUTES_NS)
    assert_false(Bool(base.allowed))
    var everything = base.enable().live()
    assert_true(everything.enabled)
    assert_true(everything.mode == Mode.Live)


def _refused(code: RefusalCode, text: String) -> Acquired:
    return Acquired.Refused(Refusal(code, Reason.Api(text)))


def test_every_listed_cloud_error_maps_to_its_constant() raises:
    """Every cloud error code the launch answer lists is refused with its
    constant (capacity, quota, shape or denied) and carries the code as the
    reason; a missing credential is refused as denied under `NoCredential`; a
    throttle, a server fault, a code no row lists, and every error with no code
    (a transport error, a timeout, an unreadable and an incomplete answer) is
    unknown. It catches a table that maps by HTTP status or by an error's kind,
    which would turn a launch that may have landed into a refusal."""
    var codes: List[String] = [
        "InsufficientInstanceCapacity",
        "SpotMaxPriceTooLow",
        "InstanceLimitExceeded",
        "VcpuLimitExceeded",
        "MaxSpotInstanceCountExceeded",
        "InvalidAMIID.NotFound",
        "InvalidParameterValue",
        "Unsupported",
        "InsufficientFreeAddressesInSubnet",
        "UnauthorizedOperation",
        "AuthFailure",
        "OptInRequired",
    ]
    var constants: List[RefusalCode] = [
        RefusalCode.Capacity,
        RefusalCode.Capacity,
        RefusalCode.Quota,
        RefusalCode.Quota,
        RefusalCode.Quota,
        RefusalCode.Shape,
        RefusalCode.Shape,
        RefusalCode.Shape,
        RefusalCode.Shape,
        RefusalCode.Denied,
        RefusalCode.Denied,
        RefusalCode.Denied,
    ]
    for i in range(len(codes)):
        assert_true(launch_answer(ApiError.answered(codes[i])) == _refused(constants[i], codes[i]), codes[i])
    assert_true(launch_answer(ApiError.NoCredential()) == _refused(RefusalCode.Denied, "NoCredential"))
    var unknown = List[ApiError]()
    unknown.append(ApiError.answered("RequestLimitExceeded"))
    unknown.append(ApiError.answered("Throttling"))
    unknown.append(ApiError.answered("ServiceUnavailable"))
    unknown.append(ApiError.answered("InternalError"))
    unknown.append(ApiError.answered("SomethingNew"))
    unknown.append(ApiError.Transport("reset"))
    unknown.append(ApiError.Timeout())
    unknown.append(ApiError.Unreadable("x"))
    unknown.append(ApiError.Incomplete())
    for error in unknown:
        assert_true(launch_answer(error) == Acquired.Unknown(), String(error))


def test_the_other_denial_and_throttle_codes_of_the_cloud_are_not_in_the_table() raises:
    """`Blocked` and `AccessDeniedException` are denials of a call (see
    ApiError.answered) but not rows of the launch table: a launch they fail
    stays unknown, because only the listed codes say the launch did not land."""
    assert_true(launch_answer(ApiError.answered("Blocked")) == Acquired.Unknown())
    assert_true(launch_answer(ApiError.answered("AccessDeniedException")) == Acquired.Unknown())
    assert_true(launch_answer(ApiError.answered("InvalidInstanceID.NotFound")) == Acquired.Unknown())


def main() raises:
    test_images_are_found_by_the_architecture_an_offer_spells()
    test_a_mode_names_itself()
    test_a_configuration_starts_safe_and_each_setting_changes_one_thing()
    test_every_listed_cloud_error_maps_to_its_constant()
    test_the_other_denial_and_throttle_codes_of_the_cloud_are_not_in_the_table()
    print("test_config: PASS")
