# =============================================================================
# test_time.mojo: the saturating arithmetic and `debug_duration` of
# js_jobs/_time.mojo, whose texts are those of Rust's `Duration` Debug.
#
# There is no Rust test this ports: the functions stand for `Duration`'s
# `saturating_add`, `saturating_sub`, `from_secs` and `{:?}`.
# =============================================================================

from std.testing import assert_equal

from js_jobs._time import debug_duration, sat_add, sat_mul, sat_sub, secs_ns

comptime _MAX: UInt64 = 18446744073709551615


def test_sat_add_stops_at_the_largest_span() raises:
    """A sum that fits is exact and one that does not is `UInt64.MAX`.

    Catches a sum that wraps to a small span.
    """
    assert_equal(sat_add(1, 2), UInt64(3))
    assert_equal(sat_add(_MAX, 1), _MAX)
    assert_equal(sat_add(_MAX - 1, 1), _MAX)
    assert_equal(sat_add(1, _MAX), _MAX)


def test_sat_sub_stops_at_zero() raises:
    """A difference of a larger from a smaller span is 0.

    Catches a difference that wraps to a huge span.
    """
    assert_equal(sat_sub(5, 3), UInt64(2))
    assert_equal(sat_sub(3, 3), UInt64(0))
    assert_equal(sat_sub(3, 5), UInt64(0))


def test_sat_mul_and_secs_ns_saturate() raises:
    """A product that fits is exact, one that does not is `UInt64.MAX`, and
    seconds become nanoseconds the same way.

    Catches a product that wraps, or a division by zero for a zero factor.
    """
    assert_equal(sat_mul(0, _MAX), UInt64(0))
    assert_equal(sat_mul(_MAX, 0), UInt64(0))
    assert_equal(sat_mul(6, 7), UInt64(42))
    assert_equal(sat_mul(_MAX, 2), _MAX)
    assert_equal(sat_mul(_MAX // 2, 2), _MAX - 1)
    assert_equal(secs_ns(90), UInt64(90_000_000_000))
    assert_equal(secs_ns(_MAX), _MAX)
    assert_equal(secs_ns(18446744073), UInt64(18446744073_000_000_000))
    assert_equal(secs_ns(18446744074), _MAX)


def test_debug_duration_matches_rusts_duration_debug() raises:
    """The text of a span is Rust's: unit by size, the fraction without
    trailing zeros.

    Catches a text that differs from Rust's in a unit, a fraction or a digit.
    """
    var micro = String(chr(0xB5))
    assert_equal(debug_duration(0), "0ns")
    assert_equal(debug_duration(1), "1ns")
    assert_equal(debug_duration(999), "999ns")
    assert_equal(debug_duration(1_000), "1" + micro + "s")
    assert_equal(debug_duration(1_500), "1.5" + micro + "s")
    assert_equal(debug_duration(1_000_000), "1ms")
    assert_equal(debug_duration(2_500_000), "2.5ms")
    assert_equal(debug_duration(1_000_000_000), "1s")
    assert_equal(debug_duration(1_500_000_000), "1.5s")
    assert_equal(debug_duration(secs_ns(30)), "30s")
    assert_equal(debug_duration(secs_ns(90)), "90s")
    assert_equal(debug_duration(1_000_000_001), "1.000000001s")
    assert_equal(debug_duration(_MAX), "18446744073.709551615s")


def main() raises:
    test_sat_add_stops_at_the_largest_span()
    test_sat_sub_stops_at_zero()
    test_sat_mul_and_secs_ns_saturate()
    test_debug_duration_matches_rusts_duration_debug()
    print("test_time: PASS")
