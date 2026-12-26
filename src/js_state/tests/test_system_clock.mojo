# =============================================================================
# test_system_clock.mojo: the wall clock a store that keeps expiry on disk runs
# on, and the store time read from any clock.
#
# The ported tests of crates/js-state/tests/system_clock.rs
# (`readings_are_since_the_epoch_and_never_decrease`,
# `a_reading_round_trips_through_a_duration`). Differences from the Rust code:
# a reading is a count of nanoseconds, so the round trip is through the
# seconds and nanoseconds of that count; one more test holds that the copies of
# a clock share one never-decreasing high-water mark, and one that `StoreTime.of`
# reads a clock as a manual clock is moved.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_state import StoreTime, SystemClock

comptime _NS_PER_SECOND = UInt64(1_000_000_000)


def test_readings_are_since_the_epoch_and_never_decrease() raises:
    """A reading is more than 1_700_000_000 seconds after the Unix epoch and
    1000 later readings never go back. Catches a clock whose origin is not the
    Unix epoch (a restart would change what a stored expiry means), and one
    that steps back."""
    var clock = SystemClock()
    var first = StoreTime.of(clock)
    assert_true(
        first.ns > UInt64(1_700_000_000) * _NS_PER_SECOND,
        "the origin is the Unix epoch, not the clock's creation",
    )
    var last = first
    for i in range(1000):
        var next = StoreTime.of(clock)
        assert_true(
            next >= last,
            "a reading went back from "
            + String(last.ns)
            + " to "
            + String(next.ns)
            + " at reading "
            + String(i),
        )
        last = next


def test_a_copy_of_the_clock_shares_the_high_water_mark() raises:
    """Readings taken alternately from a clock and its copy never decrease.
    Catches a copy that keeps a mark of its own, so that a reading through it
    can go below one through the other."""
    var clock = SystemClock()
    var copy = clock.copy()
    var last = StoreTime.of(clock)
    for _ in range(500):
        var from_copy = StoreTime.of(copy)
        assert_true(from_copy >= last, "the copy went back")
        last = from_copy
        var from_clock = StoreTime.of(clock)
        assert_true(from_clock >= last, "the clock went back")
        last = from_clock


def test_a_reading_keeps_its_seconds_and_nanoseconds() raises:
    """A reading of 1_800_000_000 seconds and 123_456_789 nanoseconds holds
    both parts exactly. Catches a conversion that loses precision, which a
    stored expiry would inherit."""
    var at = StoreTime(UInt64(1_800_000_000) * _NS_PER_SECOND + UInt64(123_456_789))
    assert_equal(at.ns // _NS_PER_SECOND, UInt64(1_800_000_000), "seconds")
    assert_equal(at.ns % _NS_PER_SECOND, UInt64(123_456_789), "nanoseconds")
    assert_true(
        StoreTime(at.ns) == at, "a reading made from the count is the reading"
    )
    assert_true(
        at.saturating_add(UInt64(1)).since(at) == UInt64(1),
        "one nanosecond is kept",
    )


def test_store_time_of_a_manual_clock_follows_the_clock() raises:
    """`StoreTime.of` reads the clock's nanoseconds, so a reading moves exactly
    as the clock is advanced. Catches a reading cached at creation."""
    var clock = ManualClock()
    assert_true(StoreTime.of(clock) == StoreTime.ZERO, "starts at the origin")
    clock.advance_ns(UInt64(1_500))
    assert_true(StoreTime.of(clock) == StoreTime(1_500), "moved by the advance")
    assert_equal(
        StoreTime.of(clock).since(StoreTime.ZERO), UInt64(1_500), "the gap"
    )


def test_a_lower_reading_after_a_higher_one_returns_the_mark() raises:
    """Feeding the clock 5_000 and then 3_000 returns 5_000 for both
    and a later 7_000 raises the mark. Catches a clock without
    a high-water mark, which would give 3_000 back."""
    var clock = SystemClock()
    assert_equal(clock._observe(UInt64(5_000)), UInt64(5_000), "a first reading")
    assert_equal(clock._observe(UInt64(3_000)), UInt64(5_000), "a lower one")
    assert_equal(clock._observe(UInt64(5_000)), UInt64(5_000), "an equal one")
    assert_equal(clock._observe(UInt64(7_000)), UInt64(7_000), "a higher one")
    assert_equal(clock._observe(UInt64(6_999)), UInt64(7_000), "below again")


def test_a_lower_reading_through_a_copy_returns_the_shared_mark() raises:
    """A reading of 9_000 through a clock and a lower one of 2_000 through its
    copy gives 9_000 on the copy, and the reverse order gives the same on the
    clock. Catches a copy with a mark of its own."""
    var clock = SystemClock()
    var copy = clock.copy()
    assert_equal(clock._observe(UInt64(9_000)), UInt64(9_000), "the clock")
    assert_equal(copy._observe(UInt64(2_000)), UInt64(9_000), "the copy")
    assert_equal(copy._observe(UInt64(12_000)), UInt64(12_000), "copy raises")
    assert_equal(clock._observe(UInt64(1_000)), UInt64(12_000), "clock sees it")


def main() raises:
    test_readings_are_since_the_epoch_and_never_decrease()
    test_a_copy_of_the_clock_shares_the_high_water_mark()
    test_a_lower_reading_after_a_higher_one_returns_the_mark()
    test_a_lower_reading_through_a_copy_returns_the_shared_mark()
    test_a_reading_keeps_its_seconds_and_nanoseconds()
    test_store_time_of_a_manual_clock_follows_the_clock()
    print("test_system_clock: PASS")
