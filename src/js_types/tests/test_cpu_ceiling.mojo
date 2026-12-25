# =============================================================================
# test_cpu_ceiling.mojo: `CpuCeiling`, a job's CPU ceiling as a multiple of
# its booked CPU, and the text it is read from and written as.
#
# The ported cases of `a_ceiling_is_a_decimal_multiple_from_one_to_a_thousand`,
# `a_ceiling_shows_as_the_multiple_it_was_given` and
# `a_ceiling_is_the_booking_times_the_multiple_rounded_up`
# (crates/js-types/src/cpu_ceiling.rs), with the message of each refusal and
# the boundaries of 1, 1000 and what fits 32 bits.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import CpuCeiling, CpuCeilingError

comptime U64_MAX = UInt64(18446744073709551615)


def _ceiling(text: String) raises -> CpuCeiling:
    return CpuCeiling.parse(text)


def _refusal(text: String) -> CpuCeilingError:
    """The refusal `CpuCeiling.parse(text)` raises; `NotAMultiple` of the
    word `accepted` when it takes the text."""
    try:
        _ = CpuCeiling.parse(text)
    except e:
        return e.copy()
    return CpuCeilingError.NotAMultiple(String("accepted"))


def test_a_ceiling_is_a_decimal_multiple_from_one_to_a_thousand() raises:
    var accepted = List[Tuple[String, UInt32]]()
    accepted.append(Tuple[String, UInt32](String("1"), UInt32(1000)))
    accepted.append(Tuple[String, UInt32](String("1.5"), UInt32(1500)))
    accepted.append(Tuple[String, UInt32](String("2.25"), UInt32(2250)))
    accepted.append(Tuple[String, UInt32](String("1.125"), UInt32(1125)))
    accepted.append(Tuple[String, UInt32](String("01.50"), UInt32(1500)))
    accepted.append(Tuple[String, UInt32](String("1000"), UInt32(1_000_000)))
    for case in accepted:
        assert_equal(_ceiling(case[0]).permille(), case[1])
    for text in ["0.999", "0", "1000.001", "4294968", "4294967296"]:
        var refused = _refusal(String(text))
        assert_true(refused.is_out_of_range())
        assert_true(refused == CpuCeilingError.OutOfRange(String(text)))
    for text in ["", "1.", ".5", "1.2345", "-1", "1e3", "one", "1,5", " 1"]:
        var refused = _refusal(String(text))
        assert_true(refused.is_not_a_multiple())
        assert_true(refused == CpuCeilingError.NotAMultiple(String(text)))
    assert_false(Bool(CpuCeiling.from_permille(999)))


def test_a_ceiling_shows_as_the_multiple_it_was_given() raises:
    for text in ["1", "1.5", "2.25", "1.125", "1000"]:
        assert_equal(String(_ceiling(String(text))), String(text))


def test_a_ceiling_is_the_booking_times_the_multiple_rounded_up() raises:
    assert_equal(_ceiling("1").millis_of(500).value(), UInt64(500))
    assert_equal(_ceiling("2").millis_of(250).value(), UInt64(500))
    assert_equal(_ceiling("1.5").millis_of(1).value(), UInt64(2))
    assert_equal(_ceiling("1000").millis_of(U64_MAX).value(), U64_MAX)
    assert_false(Bool(_ceiling("2").millis_of(0)))


def test_the_refusals_write_their_messages() raises:
    assert_equal(
        String(_refusal("one")),
        '"one" is not a multiple of the booking such as 1, 1.5 or 2.25 (at most three decimals)',
    )
    assert_equal(
        String(_refusal("1\"x")),
        '"1\\"x" is not a multiple of the booking such as 1, 1.5 or 2.25 (at most three decimals)',
    )
    assert_equal(
        String(_refusal("0.5")),
        "a CPU ceiling is a multiple of the booking from 1 to 1000, not 0.5",
    )
    assert_equal(
        String(_refusal("1000.001")),
        "a CPU ceiling is a multiple of the booking from 1 to 1000, not 1000.001",
    )


def test_the_two_refusals_differ() raises:
    assert_false(CpuCeilingError.NotAMultiple("1") == CpuCeilingError.OutOfRange("1"))
    assert_false(CpuCeilingError.NotAMultiple("1") == CpuCeilingError.NotAMultiple("2"))
    assert_false(CpuCeilingError.OutOfRange("1") == CpuCeilingError.OutOfRange("2"))
    assert_false(CpuCeilingError.NotAMultiple("1").is_out_of_range())
    assert_false(CpuCeilingError.OutOfRange("1").is_not_a_multiple())


def test_the_ends_of_the_range_are_one_and_a_thousand() raises:
    assert_equal(CpuCeiling.from_permille(1000).value().permille(), UInt32(1000))
    assert_equal(CpuCeiling.from_permille(1_000_000).value().permille(), UInt32(1_000_000))
    assert_false(Bool(CpuCeiling.from_permille(1_000_001)))
    assert_false(Bool(CpuCeiling.from_permille(0)))
    assert_equal(_ceiling("1000.000").permille(), UInt32(1_000_000))
    assert_true(_refusal("1000.0001").is_not_a_multiple())
    assert_true(_refusal("1000.001").is_out_of_range())
    assert_equal(_ceiling("1.000").permille(), UInt32(1000))
    assert_equal(_ceiling("1.0").permille(), UInt32(1000))
    assert_equal(_ceiling("1.050").permille(), UInt32(1050))


def test_a_decimal_point_needs_digits_each_side_and_nothing_else_does() raises:
    assert_true(_refusal(".").is_not_a_multiple())
    assert_true(_refusal("1.2.3").is_not_a_multiple())
    assert_true(_refusal("+1").is_not_a_multiple())
    assert_true(_refusal("1 ").is_not_a_multiple())
    assert_true(_refusal("1.5x").is_not_a_multiple())


def test_a_ceiling_writes_its_decimals_without_trailing_zeros() raises:
    assert_equal(String(CpuCeiling.from_permille(1001).value()), "1.001")
    assert_equal(String(CpuCeiling.from_permille(1010).value()), "1.01")
    assert_equal(String(CpuCeiling.from_permille(1100).value()), "1.1")
    assert_equal(String(CpuCeiling.from_permille(1_000_000).value()), "1000")


def test_ceilings_compare_by_their_multiple() raises:
    assert_true(_ceiling("1.5") == _ceiling("1.50"))
    assert_false(_ceiling("1.5") == _ceiling("2"))
    assert_true(_ceiling("1.5") < _ceiling("2"))
    assert_false(_ceiling("2") < _ceiling("1.5"))


def test_a_booking_rounds_up_by_a_part_of_a_milli_and_no_more() raises:
    assert_equal(_ceiling("1.001").millis_of(1).value(), UInt64(2))
    assert_equal(_ceiling("1.001").millis_of(1000).value(), UInt64(1001))
    assert_equal(_ceiling("1").millis_of(1).value(), UInt64(1))


def main() raises:
    test_a_ceiling_is_a_decimal_multiple_from_one_to_a_thousand()
    test_a_ceiling_shows_as_the_multiple_it_was_given()
    test_a_ceiling_is_the_booking_times_the_multiple_rounded_up()
    test_the_refusals_write_their_messages()
    test_the_two_refusals_differ()
    test_the_ends_of_the_range_are_one_and_a_thousand()
    test_a_decimal_point_needs_digits_each_side_and_nothing_else_does()
    test_a_ceiling_writes_its_decimals_without_trailing_zeros()
    test_ceilings_compare_by_their_multiple()
    test_a_booking_rounds_up_by_a_part_of_a_milli_and_no_more()
    print("test_cpu_ceiling: PASS")
