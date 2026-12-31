# =============================================================================
# test_model.mojo: the small value types of the cloud's answers: the region
# code, the instance type's name and family, the zone.
#
# The port of the region checks and the model-name checks that sit inside
# settings_are_checked_once_and_name_their_key and an_error_is_classified_by_its_code
# (crates/js-provider-ec2/tests/catalog.rs); the Rust crate has no test file of
# its own for crates/js-provider-ec2/src/model.rs.
#
# The API these tests assume (js_provider_ec2/model.mojo):
#   Region.new(code: String) raises SettingsError -> Region (lower-case letters,
#     digits and '-', 1 to 32 bytes; else SettingsError.Region()); as_str();
#     Writable as the code; Equatable and Comparable.
#   InstanceType(name) with as_str() and family() (the name before its first
#     '.', or the whole name); Zone(name) with as_str().
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_ec2.error import SettingsError
from js_provider_ec2.model import InstanceType, Region, Zone


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _refused(code: String) -> Optional[SettingsError]:
    try:
        _ = Region.new(code)
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def test_a_region_is_lower_case_letters_digits_and_dashes_of_1_to_32() raises:
    """A code of lower-case letters, digits and `-` is a region at both ends
    of the length range and reads back as given and as a display."""
    var good: List[String] = ["a", "region-a", "region-one", "a1-", "0", _rep("a", 32), _rep("a1-", 10)]
    for code in good:
        var region = Region.new(code)
        assert_equal(region.as_str(), code)
        assert_equal(String(region), code)
    assert_true(Region.new("region-one") == Region.new("region-one"))
    assert_true(Region.new("region-one") != Region.new("region-two"))


def test_a_text_that_is_not_a_region_code_is_refused() raises:
    """An empty text, an upper-case letter, an underscore, a dot, a space,
    a non-ASCII letter and 33 characters are each refused as
    `SettingsError.Region`, never rewritten."""
    var bad: List[String] = ["", "Region-One", "region_one", "region.one", "region one", "régión", _rep("a", 33)]
    for code in bad:
        var refused = _refused(code)
        assert_true(Bool(refused), code)
        assert_true(refused.value() == SettingsError.Region(), code)


def test_an_instance_type_names_its_family() raises:
    """The family is the name before its first `.` (`p5` of `p5.48xlarge`), or
    the whole name when it has none; the name reads back as given."""
    var p5 = InstanceType("p5.48xlarge")
    assert_equal(p5.as_str(), "p5.48xlarge")
    assert_equal(p5.family(), "p5")
    assert_equal(InstanceType("p5").family(), "p5")
    assert_equal(InstanceType("u-6tb1.metal").family(), "u-6tb1")
    assert_equal(InstanceType("a.b.c").family(), "a")
    assert_equal(InstanceType("").family(), "")
    assert_true(InstanceType("p5.48xlarge") == InstanceType("p5.48xlarge"))
    assert_true(InstanceType("p5.4xlarge") < InstanceType("p5.8xlarge"))


def test_a_zone_reads_back_as_given() raises:
    """A zone's name is kept as the cloud spells it."""
    assert_equal(Zone("zone-a1").as_str(), "zone-a1")
    assert_true(Zone("z") == Zone("z"))
    assert_true(Zone("z") != Zone("y"))


def main() raises:
    test_a_region_is_lower_case_letters_digits_and_dashes_of_1_to_32()
    test_a_text_that_is_not_a_region_code_is_refused()
    test_an_instance_type_names_its_family()
    test_a_zone_reads_back_as_given()
    print("test_model: PASS")
