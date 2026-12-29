# =============================================================================
# test_whole_jobs.mojo: the clock conversions between the store and the scheduler.
#
# Covers `farm_of` and `store_of` of js_placer/whole_jobs.mojo.
# =============================================================================

from std.testing import assert_equal

from js_placer.whole_jobs import farm_of, store_of
from js_state import StoreTime
from js_types.sched import FarmTime


# Asserts that the store's nanoseconds become whole milliseconds, rounding down, and that
# milliseconds become nanoseconds. Catches a conversion by the wrong factor.
def test_the_clocks_convert_by_whole_milliseconds() raises:
    assert_equal(farm_of(StoreTime(UInt64(2_999_999))).as_millis(), UInt64(2))
    assert_equal(farm_of(StoreTime(UInt64(3_000_000))).as_millis(), UInt64(3))
    assert_equal(store_of(FarmTime.from_millis(UInt64(7))).ns, UInt64(7_000_000))


# Asserts that a scheduler time too large for the store's nanoseconds saturates at the largest
# store time, and the largest that fits converts exactly. Catches a wrap of a huge time to a
# small one.
def test_a_time_past_the_stores_range_saturates() raises:
    var fits = UInt64.MAX // UInt64(1_000_000)
    assert_equal(store_of(FarmTime.from_millis(fits)).ns, fits * UInt64(1_000_000))
    assert_equal(store_of(FarmTime.from_millis(fits + 1)).ns, UInt64.MAX)
    assert_equal(store_of(FarmTime.from_millis(UInt64.MAX)).ns, UInt64.MAX)


def main() raises:
    test_the_clocks_convert_by_whole_milliseconds()
    test_a_time_past_the_stores_range_saturates()
    print("test_whole_jobs: PASS")
