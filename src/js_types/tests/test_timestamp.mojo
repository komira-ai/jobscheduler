# =============================================================================
# test_timestamp.mojo: `Timestamp`, a wall-clock instant in milliseconds since
# the Unix epoch, and its saturation at `Timestamp.MAX`.
#
# The ported case of `timestamps_saturate_at_the_top`
# (crates/js-types/src/clock.rs). The Rust tests of `ManualClock` and of the
# `Monotonic` clock behind an `Arc` are not ported: the clocks are replaced by
# komira's clock package.
#
# `plus` takes nanoseconds as a `UInt64`, so `Duration::MAX` is `UInt64.MAX`
# (18446744073709 whole milliseconds), and a duration is rounded down to whole
# milliseconds as `Duration::as_millis` rounds it. The Rust case
# `at(1).plus(Duration::from_millis(u64::MAX))` has no counterpart in
# nanoseconds of a `UInt64`; the cases here reach the top with the sums below.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Timestamp

comptime MAX_MILLIS: UInt64 = 9223372036854775807
comptime NS_PER_MS: UInt64 = 1000000
# `UInt64.MAX` nanoseconds, in whole milliseconds.
comptime MAX_NS_AS_MS: UInt64 = 18446744073709


def _at(millis: UInt64) -> Timestamp:
    return Timestamp.from_millis(millis)


def _ms(millis: UInt64) -> UInt64:
    """`millis` milliseconds as nanoseconds."""
    return millis * NS_PER_MS


def test_timestamps_saturate_at_the_top() raises:
    """A timestamp saturates instead of wrapping, at `MAX` and past it, and a
    sum below the top is exact."""
    var top = Timestamp.from_millis(UInt64.MAX)
    assert_equal(top.millis(), MAX_MILLIS)
    assert_true(top == Timestamp.MAX)
    assert_true(top.plus(UInt64.MAX) == top)
    assert_true(_at(5).plus(_ms(7)) == _at(12))
    assert_true(_at(5).plus(0) == _at(5))


def test_the_largest_duration_adds_its_whole_milliseconds() raises:
    """`UInt64.MAX` nanoseconds add 18446744073709 milliseconds, and a sum
    that reaches the top is held there."""
    assert_equal(_at(1).plus(UInt64.MAX).millis(), 1 + MAX_NS_AS_MS)
    assert_equal(_at(0).plus(UInt64.MAX).millis(), MAX_NS_AS_MS)
    assert_true(Timestamp.MAX.plus(UInt64.MAX) == Timestamp.MAX)
    assert_true(_at(MAX_MILLIS - MAX_NS_AS_MS).plus(UInt64.MAX) == Timestamp.MAX)
    assert_equal(
        _at(MAX_MILLIS - MAX_NS_AS_MS - 1).plus(UInt64.MAX).millis(),
        MAX_MILLIS - 1,
    )


def test_from_millis_is_exact_up_to_the_top_and_saturates_past_it() raises:
    """0, 1 and the largest millisecond count are kept; one past it and the
    largest u64 are held at the largest."""
    assert_equal(_at(0).millis(), 0)
    assert_equal(_at(1).millis(), 1)
    assert_equal(_at(MAX_MILLIS - 1).millis(), MAX_MILLIS - 1)
    assert_equal(_at(MAX_MILLIS).millis(), MAX_MILLIS)
    assert_equal(_at(MAX_MILLIS + 1).millis(), MAX_MILLIS)
    assert_equal(_at(UInt64.MAX).millis(), MAX_MILLIS)
    assert_equal(Timestamp.MAX.millis(), MAX_MILLIS)


def test_plus_rounds_a_duration_down_to_whole_milliseconds() raises:
    """Less than a millisecond adds nothing; 1 ms, and 1.999999 ms, add one;
    2 ms add two."""
    assert_true(_at(10).plus(0) == _at(10))
    assert_true(_at(10).plus(1) == _at(10))
    assert_true(_at(10).plus(999999) == _at(10))
    assert_true(_at(10).plus(1000000) == _at(11))
    assert_true(_at(10).plus(1999999) == _at(11))
    assert_true(_at(10).plus(2000000) == _at(12))


def test_plus_stops_at_the_top_by_one_millisecond() raises:
    """The instant one millisecond below the top plus one millisecond is the
    top, plus two milliseconds is still the top, and plus under a millisecond
    stays below it."""
    var below = _at(MAX_MILLIS - 1)
    assert_true(below.plus(_ms(1)) == Timestamp.MAX)
    assert_true(below.plus(_ms(2)) == Timestamp.MAX)
    assert_true(below.plus(999999) == below)
    assert_true(Timestamp.MAX.plus(0) == Timestamp.MAX)
    assert_true(Timestamp.MAX.plus(1) == Timestamp.MAX)


def test_plus_leaves_the_instant_it_was_called_on_unchanged() raises:
    """`plus` returns a new instant and does not move the one it is called
    on."""
    var start = _at(100)
    var later = start.plus(_ms(50))
    assert_equal(start.millis(), 100)
    assert_equal(later.millis(), 150)


def test_timestamps_compare_and_order_by_milliseconds() raises:
    """Two timestamps of one millisecond count are equal; they order by it."""
    assert_true(_at(3) == _at(3))
    assert_false(_at(3) == _at(4))
    assert_true(_at(3) != _at(4))
    assert_true(_at(3) < _at(4))
    assert_false(_at(4) < _at(3))
    assert_false(_at(3) < _at(3))
    assert_true(_at(3) <= _at(3))
    assert_true(_at(4) > _at(3))
    assert_true(_at(3) < Timestamp.MAX)
    assert_true(_at(UInt64.MAX) == Timestamp.MAX)


def test_a_timestamp_writes_its_milliseconds_and_orders_with_ge() raises:
    """A timestamp writes `Timestamp(<millis>)` as the Rust `Debug` does, and
    `>=` follows the milliseconds."""
    assert_equal(String(_at(12)), "Timestamp(12)")
    assert_true(_at(4) >= _at(4))
    assert_false(_at(3) >= _at(4))


def main() raises:
    test_timestamps_saturate_at_the_top()
    test_the_largest_duration_adds_its_whole_milliseconds()
    test_from_millis_is_exact_up_to_the_top_and_saturates_past_it()
    test_plus_rounds_a_duration_down_to_whole_milliseconds()
    test_plus_stops_at_the_top_by_one_millisecond()
    test_plus_leaves_the_instant_it_was_called_on_unchanged()
    test_timestamps_compare_and_order_by_milliseconds()
    test_a_timestamp_writes_its_milliseconds_and_orders_with_ge()
    print("test_timestamp: PASS")
