# =============================================================================
# test_sched_time.mojo: FarmTime arithmetic saturates instead of wrapping, and
# drops the sub-millisecond part of a duration.
#
# Ports the test of crates/js-types/src/sched/time.rs. Durations are UInt64
# nanoseconds here, so the Rust case `Duration::MAX` becomes the largest
# duration a UInt64 holds (UInt64.MAX nanoseconds, 18446744073709 whole
# milliseconds), which still lands far below the largest time.
# =============================================================================

from std.testing import assert_equal, assert_true, assert_false

from js_types.sched import FarmTime

comptime MS: UInt64 = 1_000_000
comptime SEC: UInt64 = 1_000_000_000


def test_arithmetic_saturates() raises:
    var t = FarmTime.from_millis(1_000)
    assert_equal(t.saturating_add(500 * MS).as_millis(), UInt64(1_500))
    assert_equal(
        FarmTime.from_millis(UInt64.MAX - 1).saturating_add(SEC).as_millis(),
        UInt64.MAX,
    )
    # The largest duration a UInt64 holds, in whole milliseconds.
    assert_equal(
        FarmTime.from_millis(0).saturating_add(UInt64.MAX).as_millis(),
        UInt64(18_446_744_073_709),
    )
    var later = FarmTime.from_millis(1_250)
    assert_equal(later.saturating_duration_since(t), 250 * MS)
    assert_equal(t.saturating_duration_since(later), UInt64(0))
    assert_true(t < later)


def test_a_duration_added_to_the_largest_time_stays_there() raises:
    var top = FarmTime.from_millis(UInt64.MAX)
    assert_equal(top.saturating_add(UInt64.MAX).as_millis(), UInt64.MAX)
    assert_equal(top.saturating_add(0).as_millis(), UInt64.MAX)


def test_sub_millisecond_parts_of_a_duration_are_dropped() raises:
    var t = FarmTime.from_millis(10)
    assert_equal(t.saturating_add(999_999).as_millis(), UInt64(10))
    assert_equal(t.saturating_add(1_000_000).as_millis(), UInt64(11))
    assert_equal(t.saturating_add(1_999_999).as_millis(), UInt64(11))
    assert_equal(t.saturating_add(0).as_millis(), UInt64(10))


def test_an_elapsed_time_too_long_for_nanoseconds_saturates() raises:
    var far = FarmTime.from_millis(UInt64.MAX)
    var zero = FarmTime.from_millis(0)
    assert_equal(far.saturating_duration_since(zero), UInt64.MAX)
    # One whole second fits exactly.
    assert_equal(
        FarmTime.from_millis(1_000).saturating_duration_since(zero), SEC
    )
    # The same time is no time apart.
    assert_equal(far.saturating_duration_since(far), UInt64(0))


def test_times_compare_by_their_milliseconds() raises:
    var a = FarmTime.from_millis(5)
    var b = FarmTime.from_millis(6)
    assert_true(a < b)
    assert_true(b > a)
    assert_true(a <= a)
    assert_true(a >= a)
    assert_true(a == FarmTime.from_millis(5))
    assert_true(a != b)
    assert_false(b < a)
    assert_equal(a.as_millis(), UInt64(5))


def test_the_default_time_is_the_epoch() raises:
    assert_equal(FarmTime.default().as_millis(), UInt64(0))
    assert_true(FarmTime.default() == FarmTime.from_millis(0))


def test_a_time_writes_its_debug_form() raises:
    assert_equal(String(FarmTime.from_millis(1_250)), "FarmTime(1250)")


def main() raises:
    test_arithmetic_saturates()
    test_a_duration_added_to_the_largest_time_stays_there()
    test_sub_millisecond_parts_of_a_duration_are_dropped()
    test_an_elapsed_time_too_long_for_nanoseconds_saturates()
    test_times_compare_by_their_milliseconds()
    test_the_default_time_is_the_epoch()
    test_a_time_writes_its_debug_form()
    print("test_sched_time: PASS")
