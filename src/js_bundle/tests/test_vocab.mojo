# =============================================================================
# test_vocab.mojo: dotted versions and the two closed vocabularies the Mac
# crates read, `ReadGrantKind` and `XcodeComponent`.
#
# The ported test of `versions_compare_numerically_and_normalise`
# (crates/js-bundle/tests/vocab.rs). The vocabularies have no Rust test of
# their own (the config golden pins their wire names); the tests here pin the
# names, the order of `ALL` and the derived order. Step J33 adds
# `network_levels_are_ordered` and `xcode_need_is_satisfied_by_version_and_components`
# of the same file, and the wire names of `NetworkLevel` and `EnvOp`.
# (`env_names_are_checked` is in test_env.mojo, `tree_names_follow_the_grammar`
# in test_names.mojo.)
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import DottedVersion, EnvOp, NetworkLevel, ReadGrantKind, XcodeComponent, XcodeNeed


def _v(text: String) raises -> DottedVersion:
    return DottedVersion.parse(text)


def _refusal(text: String) -> String:
    try:
        _ = DottedVersion.parse(text)
    except e:
        return String(e)
    return String("")


def test_versions_compare_numerically_and_normalise() raises:
    assert_true(_v("14.10") > _v("14.9"))
    assert_true(_v("14.0.1") > _v("14.0"))
    assert_true(_v("14.0") == _v("14.0.0"))
    var v = _v("27.1.3")
    assert_equal(v.major(), UInt32(27))
    assert_equal(v.minor(), UInt32(1))
    assert_equal(v.patch(), UInt32(3))
    assert_equal(_v("14.0.0").text(), "14.0")
    assert_equal(_v("14.2.0").text(), "14.2")
    assert_equal(_v("14.2.5").text(), "14.2.5")
    assert_true(_v("0.0") == _v("0.0.0"))
    var bad = List[String]()
    bad.append("")
    bad.append("14")
    bad.append("14.")
    bad.append(".1")
    bad.append("1.2.3.4")
    bad.append("01.2")
    bad.append("1.02")
    bad.append("1.-2")
    bad.append("+1.2")
    bad.append("1. 2")
    bad.append("a.b")
    bad.append("1234567890.1")
    bad.append("1..2")
    for text in bad:
        assert_equal(_refusal(text), 'invalid version: "' + text + '"')


def test_a_part_of_nine_digits_is_the_longest() raises:
    var v = _v("999999999.123456789.1")
    assert_equal(v.major(), UInt32(999999999))
    assert_equal(v.minor(), UInt32(123456789))
    assert_equal(v.patch(), UInt32(1))
    assert_equal(_refusal("1.2.1000000000"), 'invalid version: "1.2.1000000000"')
    assert_equal(_refusal("0.0.00"), 'invalid version: "0.0.00"')
    assert_equal(_v("0.10.0").text(), "0.10")
    assert_equal(_v("10.0.10").text(), "10.0.10")


def test_the_three_parts_order_major_then_minor_then_patch() raises:
    var low = _v("14.9.9")
    var high = _v("15.0.0")
    assert_true(low < high)
    assert_true(low <= high)
    assert_true(high > low)
    assert_true(high >= low)
    assert_false(high < low)
    assert_false(low > high)
    assert_true(_v("14.1.9") < _v("14.2.0"))
    assert_true(_v("14.2.0") > _v("14.1.9"))
    assert_true(_v("14.2.1") < _v("14.2.2"))
    assert_true(_v("14.2.2") > _v("14.2.1"))
    assert_true(_v("14.2.2") <= _v("14.2.2"))
    assert_true(_v("14.2.2") >= _v("14.2.2"))
    assert_false(_v("14.2.2") < _v("14.2.2"))
    assert_false(_v("14.2.2") > _v("14.2.2"))
    assert_true(_v("14.2.2") != _v("14.2.3"))
    assert_false(_v("14.2.2") != _v("14.2.2"))
    assert_true(_v("0.1") != _v("1.0"))


def test_a_version_writes_its_normal_text() raises:
    assert_equal(String(_v("14.0.0")), "14.0")
    assert_equal(String(_v("27.1.3")), "27.1.3")
    var built = DottedVersion(major=13, minor=3, patch=1)
    assert_equal(built.text(), "13.3.1")
    assert_true(built == _v("13.3.1"))


def test_read_grant_kinds_have_their_wire_names_in_the_order_of_the_format() raises:
    var all = ReadGrantKind.all()
    assert_equal(len(all), 5)
    var names = List[String]()
    names.append("system-certs")
    names.append("timezone")
    names.append("resolver-config")
    names.append("sysctl-info")
    names.append("locale")
    for i in range(5):
        assert_equal(all[i].as_str(), names[i])
        assert_equal(String(all[i]), names[i])
        assert_true(ReadGrantKind.parse(names[i]) == all[i])
    assert_true(all[0] == ReadGrantKind.SystemCerts)
    assert_true(all[1] == ReadGrantKind.Timezone)
    assert_true(all[2] == ReadGrantKind.ResolverConfig)
    assert_true(all[3] == ReadGrantKind.SysctlInfo)
    assert_true(all[4] == ReadGrantKind.Locale)


def test_read_grant_kinds_order_as_declared() raises:
    var all = ReadGrantKind.all()
    for i in range(5):
        for j in range(5):
            assert_equal(all[i] < all[j], i < j)
            assert_equal(all[i] <= all[j], i <= j)
            assert_equal(all[i] > all[j], i > j)
            assert_equal(all[i] >= all[j], i >= j)
            assert_equal(all[i] == all[j], i == j)
            assert_equal(all[i] != all[j], i != j)


def test_a_read_grant_name_is_read_whole_and_in_lower_case() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("System-Certs")
    bad.append("system_certs")
    bad.append("system-certs ")
    bad.append("certs")
    bad.append("SystemCerts")
    for text in bad:
        var message = String("")
        try:
            _ = ReadGrantKind.parse(text)
        except e:
            message = String(e)
        assert_equal(message, 'invalid read grant: "' + text + '"')


def test_xcode_components_have_their_wire_names_in_declaration_order() raises:
    var all = XcodeComponent.all()
    assert_equal(len(all), 4)
    var names = List[String]()
    names.append("clang")
    names.append("swift")
    names.append("metal")
    names.append("simctl")
    for i in range(4):
        assert_equal(all[i].as_str(), names[i])
        assert_equal(String(all[i]), names[i])
        assert_true(XcodeComponent.parse(names[i]) == all[i])
    assert_true(all[0] == XcodeComponent.Clang)
    assert_true(all[1] == XcodeComponent.Swift)
    assert_true(all[2] == XcodeComponent.Metal)
    assert_true(all[3] == XcodeComponent.Simctl)


def test_xcode_components_order_as_declared() raises:
    var all = XcodeComponent.all()
    for i in range(4):
        for j in range(4):
            assert_equal(all[i] < all[j], i < j)
            assert_equal(all[i] <= all[j], i <= j)
            assert_equal(all[i] > all[j], i > j)
            assert_equal(all[i] >= all[j], i >= j)
            assert_equal(all[i] == all[j], i == j)
            assert_equal(all[i] != all[j], i != j)


def test_an_xcode_component_name_is_read_whole_and_in_lower_case() raises:
    var bad = List[String]()
    bad.append("")
    bad.append("Clang")
    bad.append("clang ")
    bad.append("clang++")
    bad.append("lldb")
    for text in bad:
        var message = String("")
        try:
            _ = XcodeComponent.parse(text)
        except e:
            message = String(e)
        assert_equal(message, 'invalid xcode component: "' + text + '"')


def test_network_levels_are_ordered() raises:
    assert_true(NetworkLevel.Off < NetworkLevel.Loopback)
    assert_true(NetworkLevel.Loopback < NetworkLevel.On)
    assert_true(NetworkLevel.Off < NetworkLevel.On)
    assert_false(NetworkLevel.On < NetworkLevel.Loopback)
    assert_true(NetworkLevel.On >= NetworkLevel.Loopback)
    assert_true(NetworkLevel.On <= NetworkLevel.On)
    assert_true(NetworkLevel.Off != NetworkLevel.On)
    # a clamp is the lesser of two
    var clamped = NetworkLevel.Loopback
    if NetworkLevel.On < clamped:
        clamped = NetworkLevel.On
    assert_true(clamped == NetworkLevel.Loopback)


def test_network_levels_and_env_ops_have_their_wire_names() raises:
    assert_equal(NetworkLevel.Off.as_str(), "off")
    assert_equal(NetworkLevel.Loopback.as_str(), "loopback")
    assert_equal(NetworkLevel.On.as_str(), "on")
    for level in NetworkLevel.all():
        assert_true(NetworkLevel.parse(level.as_str()) == level)
    assert_equal(EnvOp.Set.as_str(), "set")
    assert_equal(EnvOp.Prepend.as_str(), "prepend")
    assert_equal(EnvOp.Append.as_str(), "append")
    assert_equal(EnvOp.Default.as_str(), "default")
    for op in EnvOp.all():
        assert_true(EnvOp.parse(op.as_str()) == op)
    var level_message = String("")
    try:
        _ = NetworkLevel.parse("all")
    except e:
        level_message = String(e)
    assert_equal(level_message, 'invalid network level: "all"')
    var op_message = String("")
    try:
        _ = EnvOp.parse("remove")
    except e:
        op_message = String(e)
    assert_equal(op_message, 'invalid env op: "remove"')


def test_xcode_need_is_satisfied_by_version_and_components() raises:
    var need = XcodeNeed(
        min=_v("27.1"), components=List[XcodeComponent](XcodeComponent.Clang, XcodeComponent.Swift)
    )
    var both = List[XcodeComponent](XcodeComponent.Clang, XcodeComponent.Swift, XcodeComponent.Metal)
    assert_true(need.satisfied_by(_v("27.1"), both))
    assert_true(need.satisfied_by(_v("28.0"), List[XcodeComponent](XcodeComponent.Swift, XcodeComponent.Clang)))
    assert_false(need.satisfied_by(_v("27.0.9"), both))
    assert_false(need.satisfied_by(_v("27.1"), List[XcodeComponent](XcodeComponent.Clang)))
    assert_false(need.satisfied_by(_v("27.1"), List[XcodeComponent]()))
    # a need with no components is met by the version alone
    var bare = XcodeNeed(min=_v("27.1"), components=List[XcodeComponent]())
    assert_true(bare.satisfied_by(_v("27.1"), List[XcodeComponent]()))
    assert_false(bare.satisfied_by(_v("27.0"), both))


def main() raises:
    test_versions_compare_numerically_and_normalise()
    test_a_part_of_nine_digits_is_the_longest()
    test_the_three_parts_order_major_then_minor_then_patch()
    test_a_version_writes_its_normal_text()
    test_read_grant_kinds_have_their_wire_names_in_the_order_of_the_format()
    test_read_grant_kinds_order_as_declared()
    test_a_read_grant_name_is_read_whole_and_in_lower_case()
    test_xcode_components_have_their_wire_names_in_declaration_order()
    test_xcode_components_order_as_declared()
    test_an_xcode_component_name_is_read_whole_and_in_lower_case()
    test_network_levels_are_ordered()
    test_network_levels_and_env_ops_have_their_wire_names()
    test_xcode_need_is_satisfied_by_version_and_components()
    print("test_vocab: PASS")
