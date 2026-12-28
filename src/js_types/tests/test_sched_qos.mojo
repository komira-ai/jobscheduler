# =============================================================================
# test_sched_qos.mojo: QoS levels: order by urgency, preemption, the checks
# of a custom level, the parse of a built-in name, and the exact message of
# every QosError.
#
# Ports the tests of crates/js-types/src/sched/qos.rs. The Rust `Ord::cmp`
# is the `<` of the type; the Rust `assert_eq!(a.cmp(&b), Less)` is `a < b`
# with `not b < a`.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types.sched import Qos, QosError


def _custom(name: String, urgency: UInt16) raises -> Qos:
    return Qos.custom(name, urgency)


def _custom_error(name: String, urgency: UInt16) -> QosError:
    """The error `Qos.custom` refuses with; `Unknown("accepted")` if it builds."""
    try:
        _ = Qos.custom(name, urgency)
    except e:
        return e.copy()
    return QosError.Unknown(String("accepted"))


def _parse_error(name: String) -> QosError:
    """The error `Qos.parse` refuses with; `Unknown("accepted")` if it reads."""
    try:
        _ = Qos.parse(name)
    except e:
        return e.copy()
    return QosError.Unknown(String("accepted"))


def _sorted(var levels: List[Qos]) -> List[Qos]:
    """Insertion sort by the type's own order."""
    for i in range(1, len(levels)):
        var j = i
        while j > 0 and levels[j] < levels[j - 1]:
            var held = levels[j].copy()
            levels[j] = levels[j - 1].copy()
            levels[j - 1] = held^
            j -= 1
    return levels^


def test_orders_by_urgency() raises:
    var nightly = _custom("nightly", 50)
    var release = _custom("release", 150)
    var levels = List[Qos]()
    levels.append(Qos.Batch())
    levels.append(release.copy())
    levels.append(Qos.Interactive())
    levels.append(nightly.copy())
    levels.append(Qos.Ci())
    var got = _sorted(levels^)
    var want = List[Qos]()
    want.append(nightly.copy())
    want.append(Qos.Batch())
    want.append(release.copy())
    want.append(Qos.Ci())
    want.append(Qos.Interactive())
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_true(got[i] == want[i])


def test_equal_urgency_is_ordered_by_name() raises:
    var a = _custom("alpha", 150)
    var b = _custom("beta", 150)
    assert_true(a != b)
    assert_true(a < b)
    assert_false(b < a)
    assert_true(b > a)


def test_only_batch_and_below_are_preemptible() raises:
    assert_false(Qos.Interactive().is_preemptible())
    assert_false(Qos.Ci().is_preemptible())
    assert_true(Qos.Batch().is_preemptible())
    assert_true(_custom("nightly", 50).is_preemptible())
    assert_false(_custom("release", 150).is_preemptible())


def test_validates_custom_levels_and_parses_builtins() raises:
    assert_true(_custom_error("ci", 150) == QosError.BuiltinName(String("ci")))
    assert_true(_custom_error("release", 200) == QosError.BuiltinUrgency(200))
    var bad: List[String] = ["", "Release", "re lease", "réle"]
    for name in bad:
        assert_true(_custom_error(name, 150) == QosError.InvalidName(name))
    var builtin = List[Qos]()
    builtin.append(Qos.Interactive())
    builtin.append(Qos.Ci())
    builtin.append(Qos.Batch())
    for level in builtin:
        assert_true(Qos.parse(String(level)) == level)
    assert_true(
        _parse_error("nightly") == QosError.Unknown(String("nightly"))
    )


def test_custom_names_may_hold_digits_hyphens_and_underscores_but_no_other_punctuation() raises:
    var good: List[String] = ["nightly-2", "team_a", "0", "-", "_", "x-y_z9"]
    for name in good:
        var level = _custom(name, 150)
        assert_equal(level.name(), name)
        assert_true(_parse_error(name) == QosError.Unknown(name))
    var bad: List[String] = ["a.b", "a/b", "a+b", "a:b", "a b", "a\n", "A-b", "a@b"]
    for name in bad:
        assert_true(_custom_error(name, 150) == QosError.InvalidName(name))


def test_the_built_in_levels_have_their_names_and_urgencies() raises:
    assert_equal(Qos.INTERACTIVE_URGENCY, UInt16(300))
    assert_equal(Qos.CI_URGENCY, UInt16(200))
    assert_equal(Qos.BATCH_URGENCY, UInt16(100))
    assert_equal(Qos.Interactive().name(), "interactive")
    assert_equal(Qos.Ci().name(), "ci")
    assert_equal(Qos.Batch().name(), "batch")
    assert_equal(Qos.Interactive().urgency(), UInt16(300))
    assert_equal(Qos.Ci().urgency(), UInt16(200))
    assert_equal(Qos.Batch().urgency(), UInt16(100))


def test_a_custom_level_carries_its_name_and_urgency() raises:
    var level = _custom("nightly", 50)
    assert_equal(level.name(), "nightly")
    assert_equal(level.urgency(), UInt16(50))
    assert_true(level.is_custom())
    assert_false(Qos.Batch().is_custom())
    assert_true(Qos.Interactive().is_interactive())
    assert_true(Qos.Ci().is_ci())
    assert_true(Qos.Batch().is_batch())
    assert_false(Qos.Ci().is_batch())
    assert_false(level.is_ci())


def test_a_level_prints_as_its_name() raises:
    assert_equal(String(Qos.Interactive()), "interactive")
    assert_equal(String(Qos.Ci()), "ci")
    assert_equal(String(Qos.Batch()), "batch")
    assert_equal(String(_custom("team_a", 7)), "team_a")


def test_levels_equal_only_when_tag_and_payload_agree() raises:
    assert_true(Qos.Ci() == Qos.Ci())
    assert_true(Qos.Ci() != Qos.Batch())
    assert_true(_custom("a", 150) == _custom("a", 150))
    assert_true(_custom("a", 150) != _custom("a", 151))
    assert_true(_custom("a", 150) != _custom("b", 150))
    assert_true(_custom("batch-2", 100 + 1) != Qos.Batch())


def test_urgency_zero_and_the_largest_are_valid_custom_urgencies() raises:
    assert_equal(_custom("floor", 0).urgency(), UInt16(0))
    assert_true(_custom("floor", 0).is_preemptible())
    assert_equal(_custom("top", UInt16.MAX).urgency(), UInt16(65535))
    assert_false(_custom("top", UInt16.MAX).is_preemptible())
    assert_true(_custom("top", UInt16.MAX) > Qos.Interactive())


def test_preemption_changes_exactly_at_the_batch_urgency() raises:
    assert_true(_custom("at", 100 - 1).is_preemptible())
    assert_false(_custom("over", 100 + 1).is_preemptible())


def test_each_builtin_urgency_is_refused_for_a_custom_level() raises:
    assert_true(_custom_error("x", 300) == QosError.BuiltinUrgency(300))
    assert_true(_custom_error("x", 200) == QosError.BuiltinUrgency(200))
    assert_true(_custom_error("x", 100) == QosError.BuiltinUrgency(100))
    assert_equal(_custom("x", 299).urgency(), UInt16(299))


def test_the_name_is_checked_before_the_urgency() raises:
    # A bad name with a built-in urgency is an invalid name; a built-in name
    # with a built-in urgency is a built-in name.
    assert_true(_custom_error("Bad", 300) == QosError.InvalidName(String("Bad")))
    assert_true(_custom_error("ci", 300) == QosError.BuiltinName(String("ci")))
    assert_true(
        _custom_error("batch", 150) == QosError.BuiltinName(String("batch"))
    )
    assert_true(
        _custom_error("interactive", 150)
        == QosError.BuiltinName(String("interactive"))
    )


def test_parse_reads_only_the_exact_built_in_names() raises:
    var bad: List[String] = ["", "Ci", "CI", "batch ", " batch", "interactive\n"]
    for name in bad:
        assert_true(_parse_error(name) == QosError.Unknown(name))


def test_each_error_says_what_it_refused() raises:
    assert_equal(
        String(QosError.InvalidName(String("Release"))),
        "QoS name \"Release\" must be non-empty and use only a-z, 0-9, '-' and '_'",
    )
    assert_equal(
        String(QosError.InvalidName(String("a\n"))),
        "QoS name \"a\\n\" must be non-empty and use only a-z, 0-9, '-' and '_'",
    )
    assert_equal(
        String(QosError.BuiltinName(String("ci"))),
        "QoS name \"ci\" is a built-in level",
    )
    assert_equal(
        String(QosError.BuiltinUrgency(200)),
        "QoS urgency 200 belongs to a built-in level",
    )
    assert_equal(
        String(QosError.Unknown(String("nightly"))),
        "unknown QoS level \"nightly\"",
    )


def test_each_error_is_its_own_variant() raises:
    assert_true(QosError.InvalidName(String("a")).is_invalid_name())
    assert_true(QosError.BuiltinName(String("a")).is_builtin_name())
    assert_true(QosError.BuiltinUrgency(1).is_builtin_urgency())
    assert_true(QosError.Unknown(String("a")).is_unknown())
    assert_false(QosError.Unknown(String("a")).is_invalid_name())
    assert_false(QosError.BuiltinName(String("a")).is_unknown())
    assert_true(QosError.BuiltinUrgency(1) != QosError.BuiltinUrgency(2))
    assert_true(
        QosError.InvalidName(String("a")) != QosError.BuiltinName(String("a"))
    )


def test_levels_compare_both_ways() raises:
    assert_true(Qos.Ci() <= Qos.Ci())
    assert_true(Qos.Ci() >= Qos.Ci())
    assert_true(Qos.Batch() <= Qos.Ci())
    assert_false(Qos.Batch() >= Qos.Ci())
    assert_true(Qos.Interactive() > Qos.Ci())


def main() raises:
    test_orders_by_urgency()
    test_equal_urgency_is_ordered_by_name()
    test_only_batch_and_below_are_preemptible()
    test_validates_custom_levels_and_parses_builtins()
    test_custom_names_may_hold_digits_hyphens_and_underscores_but_no_other_punctuation()
    test_the_built_in_levels_have_their_names_and_urgencies()
    test_a_custom_level_carries_its_name_and_urgency()
    test_a_level_prints_as_its_name()
    test_levels_equal_only_when_tag_and_payload_agree()
    test_urgency_zero_and_the_largest_are_valid_custom_urgencies()
    test_preemption_changes_exactly_at_the_batch_urgency()
    test_each_builtin_urgency_is_refused_for_a_custom_level()
    test_the_name_is_checked_before_the_urgency()
    test_parse_reads_only_the_exact_built_in_names()
    test_each_error_says_what_it_refused()
    test_each_error_is_its_own_variant()
    test_levels_compare_both_ways()
    print("test_sched_qos: PASS")
