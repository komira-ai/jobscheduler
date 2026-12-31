# =============================================================================
# test_hours.mojo: the hour a wall minute falls in and the hours a range of
# minutes touches.
#
# The port of the tests of crates/js-usage/src/lib.rs:
# an_hour_ends_at_its_sixtieth_minute and a_range_counts_the_hours_it_touches.
#
# Catches: an hour boundary off by one, a span that counts the minutes and not
# the hours, and one that underflows when the range is reversed.
# =============================================================================

from std.testing import assert_equal

from js_usage import MINUTES_PER_HOUR, hour_of, hours_spanned


def test_an_hour_ends_at_its_sixtieth_minute() raises:  # (ported)
    assert_equal(MINUTES_PER_HOUR, UInt64(60))
    assert_equal(hour_of(0), UInt64(0))
    assert_equal(hour_of(59), UInt64(0))
    assert_equal(hour_of(60), UInt64(1))
    assert_equal(hour_of(UInt64.MAX), UInt64.MAX // 60)


def test_a_range_counts_the_hours_it_touches() raises:  # (ported)
    assert_equal(hours_spanned(59, 60), UInt64(2))
    assert_equal(hours_spanned(60, 119), UInt64(1))
    assert_equal(hours_spanned(5, 5), UInt64(1))
    assert_equal(hours_spanned(6, 5), UInt64(0))


def main() raises:
    test_an_hour_ends_at_its_sixtieth_minute()
    test_a_range_counts_the_hours_it_touches()
    print("test_hours: PASS")
