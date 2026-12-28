# =============================================================================
# test_isa.mojo: the CPU vocabulary of `js_types.isa`: `Arch` and its alias,
# `normalise_arch`, the x86-64 and Armv8 level ladders, `IsaLevel` (what a
# level satisfies, the levels below it, the highest of a listed capability
# value) and the errors of the two parsers.
#
# The ported tests of crates/js-types/src/isa.rs, with the serde round trip of
# `Arch` ported against its text form (`name` and `parse`, the alias
# `aarch64` read as `arm64`), and the cases the Rust tests leave to the
# compiler (every error text, every name, every boundary of the ladders).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    Arch,
    ArmVersion,
    IsaLevel,
    UnknownArch,
    UnknownIsaLevel,
    X86Level,
    normalise_arch,
)


def _words(text: String) -> List[String]:
    """The pieces of `text` between `|`, none of them empty."""
    var out = List[String]()
    for piece in text.split("|"):
        out.append(String(piece))
    return out^


def _without(features: List[String], name: String) -> List[String]:
    var out = List[String]()
    for f in features:
        if f != name:
            out.append(f)
    return out^


def _extend(mut features: List[String], more: List[String]):
    for f in more:
        features.append(f)


def _x86(level: X86Level) -> IsaLevel:
    return IsaLevel.X86_64(level)


def _arm(version: ArmVersion) -> IsaLevel:
    return IsaLevel.Arm64(version)


def _same(a: Optional[IsaLevel], b: Optional[IsaLevel]) -> Bool:
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


def _listed(text: String) -> Optional[IsaLevel]:
    return IsaLevel.highest_listed(text)


def _arch_error(text: String) -> Optional[UnknownArch]:
    try:
        _ = Arch.parse(text)
    except e:
        return e.copy()
    return None


def _level_error(text: String) -> Optional[UnknownIsaLevel]:
    try:
        _ = IsaLevel.parse(text)
    except e:
        return e.copy()
    return None


def _all_levels() -> List[IsaLevel]:
    var out = List[IsaLevel]()
    for l in X86Level.all():
        out.append(_x86(l))
    for v in ArmVersion.all():
        out.append(_arm(v))
    return out^


def test_levels_are_cumulative() raises:
    var f = X86Level.V4.adds()
    _extend(f, X86Level.V3.adds())
    assert_true(not X86Level.highest(f))
    for l in X86Level.all():
        _extend(f, l.adds())
    var top = X86Level.highest(f)
    assert_true(Bool(top))
    assert_true(top.value() == X86Level.V4)


def test_a_gap_stops_the_ladder() raises:
    var f = List[String]()
    for l in X86Level.all():
        _extend(f, l.adds())
    f = _without(f, "popcnt")
    var top = X86Level.highest(f)
    assert_true(Bool(top))
    assert_true(top.value() == X86Level.V1)


def test_satisfies_is_at_least_within_a_family() raises:
    var v3 = _x86(X86Level.V3)
    var v4 = _x86(X86Level.V4)
    var a84 = _arm(ArmVersion.V8_4)
    assert_true(v4.satisfies(v3))
    assert_true(v3.satisfies(v3))
    assert_false(v3.satisfies(v4))
    assert_false(a84.satisfies(v3))
    assert_false(v4.satisfies(_arm(ArmVersion.V8_0)))


def test_names_round_trip() raises:
    for l in _all_levels():
        var back = IsaLevel.parse(String(l))
        assert_true(back == l)
    assert_true(Bool(_level_error("x86-64-v5")))
    assert_true(Bool(_level_error("armv8.5-a")))


def test_an_unknown_arch_still_passes_through_normalise() raises:
    assert_equal(normalise_arch("aarch64"), "arm64")
    assert_equal(normalise_arch("arm64"), "arm64")
    assert_equal(normalise_arch("x86_64"), "x86_64")
    assert_equal(normalise_arch("sparc"), "sparc")
    assert_equal(normalise_arch(""), "")
    assert_equal(normalise_arch("AARCH64"), "AARCH64")


def test_the_arch_parses_its_alias_and_prints_one_spelling() raises:
    assert_true(Arch.parse("x86_64") == Arch.X86_64)
    assert_true(Arch.parse("arm64") == Arch.Arm64)
    assert_true(Arch.parse("aarch64") == Arch.Arm64)
    assert_equal(String(Arch.Arm64), "arm64")
    assert_equal(String(Arch.X86_64), "x86_64")
    var bads = _words("sparc|ARM64|amd64")
    bads.append(String(""))
    for bad in bads:
        var err = _arch_error(bad)
        assert_true(Bool(err))
        assert_true(err.value() == UnknownArch(bad))
    assert_equal(String(UnknownArch("sparc")), 'unknown architecture "sparc"')


def test_the_arch_crosses_the_wire_by_its_name() raises:
    # The serde form is the text form: each arch writes its name, the name
    # parses back, the alias reads as `arm64`, and the OCI name, an upper case
    # name and an unknown one are refused.
    var arches = List[Arch]()
    arches.append(Arch.X86_64)
    arches.append(Arch.Arm64)
    for arch in arches:
        var text = arch.name()
        assert_equal(String(arch), text)
        assert_true(Arch.parse(text) == arch)
    assert_equal(Arch.X86_64.name(), "x86_64")
    assert_equal(Arch.Arm64.name(), "arm64")
    assert_true(Arch.parse("aarch64") == Arch.Arm64)
    for bad in _words("amd64|ARM64|sparc"):
        assert_true(Bool(_arch_error(bad)))


def test_the_highest_listed_level_is_the_top_of_one_family() raises:
    var v3 = Optional[IsaLevel](_x86(X86Level.V3))
    assert_true(_same(_listed("x86-64-v3"), v3))
    assert_true(_same(_listed("x86-64-v1,x86-64-v2,x86-64-v3"), v3))
    assert_true(_same(_listed("x86-64-v3, x86-64-v1"), v3))
    var a82 = Optional[IsaLevel](_arm(ArmVersion.V8_2))
    assert_true(_same(_listed("armv8.0-a,armv8.2-a"), a82))
    assert_true(_same(_listed("x86-64-v3,x86-64-v3"), v3))
    assert_true(_same(_listed("armv8.2-a,armv8.2-a,armv8.0-a"), a82))
    var none = List[String]()
    none.append(String(""))
    none.append(String(" "))
    none.append(String(" , "))
    none.append(String(","))
    none.append(String(",x86-64-v3"))
    none.append(String("x86-64-v1,,x86-64-v3"))
    none.append(String("armv8.0-a, ,armv8.2-a"))
    none.append(String("x86-64-v9"))
    none.append(String("x86-64-v3,"))
    none.append(String("x86-64-v3,armv8.4-a"))
    none.append(String("armv8.4-a,x86-64-v1"))
    for text in none:
        assert_false(Bool(_listed(text)))


# ---- Behaviour beyond the Rust tests ----------------------------------------


def test_an_x86_level_has_its_psabi_name() raises:
    assert_equal(X86Level.V1.name(), "x86-64-v1")
    assert_equal(X86Level.V2.name(), "x86-64-v2")
    assert_equal(X86Level.V3.name(), "x86-64-v3")
    assert_equal(X86Level.V4.name(), "x86-64-v4")


def test_an_arm_version_has_its_compiler_name() raises:
    assert_equal(ArmVersion.V8_0.name(), "armv8.0-a")
    assert_equal(ArmVersion.V8_1.name(), "armv8.1-a")
    assert_equal(ArmVersion.V8_2.name(), "armv8.2-a")
    assert_equal(ArmVersion.V8_3.name(), "armv8.3-a")
    assert_equal(ArmVersion.V8_4.name(), "armv8.4-a")


def test_a_level_prints_its_name_and_a_family_enum_its_variant() raises:
    assert_equal(String(_x86(X86Level.V2)), "x86-64-v2")
    assert_equal(String(_arm(ArmVersion.V8_3)), "armv8.3-a")
    assert_equal(_x86(X86Level.V4).name(), "x86-64-v4")
    assert_equal(_arm(ArmVersion.V8_0).name(), "armv8.0-a")
    # The level enums have no Display in Rust; they write their variant.
    assert_equal(String(X86Level.V3), "V3")
    assert_equal(String(ArmVersion.V8_4), "V8_4")


def test_the_ladders_list_every_level_lowest_first() raises:
    var x = X86Level.all()
    assert_equal(len(x), 4)
    assert_true(x[0] == X86Level.V1)
    assert_true(x[3] == X86Level.V4)
    for i in range(len(x) - 1):
        assert_true(x[i] < x[i + 1])
    var a = ArmVersion.all()
    assert_equal(len(a), 5)
    assert_true(a[0] == ArmVersion.V8_0)
    assert_true(a[4] == ArmVersion.V8_4)
    for i in range(len(a) - 1):
        assert_true(a[i] < a[i + 1])


def test_each_level_adds_its_own_features() raises:
    assert_equal(len(X86Level.V1.adds()), 8)
    assert_equal(len(X86Level.V2.adds()), 7)
    assert_equal(len(X86Level.V3.adds()), 9)
    assert_equal(len(X86Level.V4.adds()), 5)
    assert_equal(X86Level.V2.adds()[2], "popcnt")
    assert_equal(X86Level.V4.adds()[0], "avx512f")
    assert_equal(len(ArmVersion.V8_0.adds()), 2)
    assert_equal(len(ArmVersion.V8_1.adds()), 3)
    assert_equal(len(ArmVersion.V8_2.adds()), 1)
    assert_equal(len(ArmVersion.V8_3.adds()), 5)
    assert_equal(len(ArmVersion.V8_4.adds()), 4)
    assert_equal(ArmVersion.V8_2.adds()[0], "dcpop")
    assert_equal(ArmVersion.V8_1.adds()[0], "atomics")


def test_no_features_state_no_x86_level() raises:
    assert_false(Bool(X86Level.highest(List[String]())))
    assert_false(Bool(ArmVersion.highest(List[String]())))


def test_one_missing_feature_of_v1_leaves_no_level() raises:
    var f = List[String]()
    for l in X86Level.all():
        _extend(f, l.adds())
    assert_false(Bool(X86Level.highest(_without(f, "sse2"))))


def test_the_arm_ladder_is_cumulative_and_stops_at_a_gap() raises:
    var f = List[String]()
    for v in ArmVersion.all():
        _extend(f, v.adds())
    var top = ArmVersion.highest(f)
    assert_true(Bool(top))
    assert_true(top.value() == ArmVersion.V8_4)
    # Without LRCPC the ladder stops at 8.2 though 8.4's own features are all there.
    var gap = ArmVersion.highest(_without(f, "lrcpc"))
    assert_true(Bool(gap))
    assert_true(gap.value() == ArmVersion.V8_2)
    # The features of 8.4 alone state nothing.
    assert_false(Bool(ArmVersion.highest(ArmVersion.V8_4.adds())))
    # 8.0 alone states 8.0.
    var base = ArmVersion.highest(ArmVersion.V8_0.adds())
    assert_true(Bool(base))
    assert_true(base.value() == ArmVersion.V8_0)


def test_satisfies_across_the_arm_ladder_and_between_families() raises:
    var a82 = _arm(ArmVersion.V8_2)
    assert_true(_arm(ArmVersion.V8_4).satisfies(a82))
    assert_true(a82.satisfies(a82))
    assert_false(_arm(ArmVersion.V8_1).satisfies(a82))
    assert_false(a82.satisfies(_x86(X86Level.V1)))


def test_with_lower_lists_the_level_and_those_below_it_lowest_first() raises:
    var x = _x86(X86Level.V3).with_lower()
    assert_equal(len(x), 3)
    assert_true(x[0] == _x86(X86Level.V1))
    assert_true(x[1] == _x86(X86Level.V2))
    assert_true(x[2] == _x86(X86Level.V3))
    assert_equal(len(_x86(X86Level.V1).with_lower()), 1)
    assert_equal(len(_x86(X86Level.V4).with_lower()), 4)
    var a = _arm(ArmVersion.V8_4).with_lower()
    assert_equal(len(a), 5)
    assert_true(a[0] == _arm(ArmVersion.V8_0))
    assert_true(a[4] == _arm(ArmVersion.V8_4))
    var low = _arm(ArmVersion.V8_0).with_lower()
    assert_equal(len(low), 1)
    assert_true(low[0] == _arm(ArmVersion.V8_0))


def test_a_listed_value_is_the_with_lower_list_read_back() raises:
    for l in _all_levels():
        var text = String("")
        var lower = l.with_lower()
        for i in range(len(lower)):
            if i > 0:
                text += ","
            text += lower[i].name()
        assert_true(_same(_listed(text), Optional[IsaLevel](l.copy())))


def test_a_listed_level_in_the_other_family_after_the_first_is_refused() raises:
    assert_false(Bool(_listed("armv8.0-a,x86-64-v1")))
    assert_false(Bool(_listed("x86-64-v1,x86-64-v2,armv8.0-a")))


def test_levels_of_two_families_are_unequal() raises:
    assert_false(_x86(X86Level.V1) == _arm(ArmVersion.V8_0))
    assert_true(_x86(X86Level.V1) == _x86(X86Level.V1))
    assert_false(_x86(X86Level.V1) == _x86(X86Level.V2))
    assert_false(_arm(ArmVersion.V8_1) == _arm(ArmVersion.V8_2))
    assert_true(_x86(X86Level.V1).is_x86_64())
    assert_false(_x86(X86Level.V1).is_arm64())
    assert_true(_arm(ArmVersion.V8_1).is_arm64())
    assert_false(_arm(ArmVersion.V8_1).is_x86_64())


def test_an_unknown_level_is_refused_naming_the_text_as_sent() raises:
    var cases = List[String]()
    cases.append(String(""))
    cases.append(String("X86-64-V1"))
    cases.append(String(" x86-64-v1"))
    cases.append(String("armv8.5-a"))
    cases.append(String("x86-64-v5"))
    for text in cases:
        var err = _level_error(text)
        assert_true(Bool(err))
        assert_true(err.value() == UnknownIsaLevel(text))
    assert_equal(
        String(UnknownIsaLevel("x86-64-v5")), 'unknown ISA level "x86-64-v5"'
    )
    assert_equal(String(UnknownIsaLevel("a\"b")), 'unknown ISA level "a\\"b"')


def test_an_arch_text_is_refused_with_its_own_spelling_not_the_alias() raises:
    var err = _arch_error("AARCH64")
    assert_true(Bool(err))
    assert_equal(String(err.value()), 'unknown architecture "AARCH64"')


def test_the_arch_orders_x86_before_arm() raises:
    assert_true(Arch.X86_64 < Arch.Arm64)
    assert_false(Arch.Arm64 < Arch.X86_64)
    assert_false(Arch.X86_64 == Arch.Arm64)


def test_the_enums_compare_in_every_direction() raises:
    assert_true(Arch.Arm64 > Arch.X86_64)
    assert_true(Arch.Arm64 >= Arch.Arm64)
    assert_true(Arch.X86_64 <= Arch.Arm64)
    assert_true(Arch.X86_64 != Arch.Arm64)
    assert_true(X86Level.V2 > X86Level.V1)
    assert_true(X86Level.V2 >= X86Level.V2)
    assert_true(X86Level.V2 <= X86Level.V3)
    assert_true(X86Level.V2 != X86Level.V3)
    assert_true(X86Level.V2 == X86Level.V2)
    assert_true(ArmVersion.V8_2 > ArmVersion.V8_1)
    assert_true(ArmVersion.V8_2 >= ArmVersion.V8_2)
    assert_true(ArmVersion.V8_2 <= ArmVersion.V8_3)
    assert_true(ArmVersion.V8_2 != ArmVersion.V8_3)
    assert_true(ArmVersion.V8_2 == ArmVersion.V8_2)


def test_the_error_values_compare_by_their_text() raises:
    assert_true(UnknownArch("a") == UnknownArch("a"))
    assert_true(UnknownArch("a") != UnknownArch("b"))
    assert_true(UnknownIsaLevel("a") == UnknownIsaLevel("a"))
    assert_true(UnknownIsaLevel("a") != UnknownIsaLevel("b"))
    assert_true(_x86(X86Level.V1) != _x86(X86Level.V2))


def test_a_level_of_one_family_does_not_satisfy_the_other_from_either_side() raises:
    assert_false(_x86(X86Level.V4).satisfies(_arm(ArmVersion.V8_0)))
    assert_false(_arm(ArmVersion.V8_4).satisfies(_x86(X86Level.V1)))


def main() raises:
    test_levels_are_cumulative()
    test_a_gap_stops_the_ladder()
    test_satisfies_is_at_least_within_a_family()
    test_names_round_trip()
    test_an_unknown_arch_still_passes_through_normalise()
    test_the_arch_parses_its_alias_and_prints_one_spelling()
    test_the_arch_crosses_the_wire_by_its_name()
    test_the_highest_listed_level_is_the_top_of_one_family()
    test_an_x86_level_has_its_psabi_name()
    test_an_arm_version_has_its_compiler_name()
    test_a_level_prints_its_name_and_a_family_enum_its_variant()
    test_the_ladders_list_every_level_lowest_first()
    test_each_level_adds_its_own_features()
    test_no_features_state_no_x86_level()
    test_one_missing_feature_of_v1_leaves_no_level()
    test_the_arm_ladder_is_cumulative_and_stops_at_a_gap()
    test_satisfies_across_the_arm_ladder_and_between_families()
    test_with_lower_lists_the_level_and_those_below_it_lowest_first()
    test_a_listed_value_is_the_with_lower_list_read_back()
    test_a_listed_level_in_the_other_family_after_the_first_is_refused()
    test_levels_of_two_families_are_unequal()
    test_an_unknown_level_is_refused_naming_the_text_as_sent()
    test_an_arch_text_is_refused_with_its_own_spelling_not_the_alias()
    test_the_arch_orders_x86_before_arm()
    test_the_enums_compare_in_every_direction()
    test_the_error_values_compare_by_their_text()
    test_a_level_of_one_family_does_not_satisfy_the_other_from_either_side()
