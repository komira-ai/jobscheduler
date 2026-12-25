# =============================================================================
# test_memory.mojo: `MemoryPercent`, the share of a host's memory a pool
# books, and `MemoryHeadroom`, the three figures an operator reads off a
# status.
#
# The ported cases of `only_one_to_a_hundred_is_a_percent`,
# `the_booked_part_rounds_down` and `the_headroom_reports_three_figures`
# (crates/js-types/src/memory.rs), with the message of the refusal, the
# boundaries of 100 and 101 and of what fits a byte, and the text and the
# order of a percent.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    MEMORY_PERCENT_KEY,
    MemoryHeadroom,
    MemoryPercent,
    MemoryPercentError,
)

comptime GIB = UInt64(1) << 30
comptime U64_MAX = UInt64(18446744073709551615)
comptime REFUSAL = "memory_schedulable_percent must be from 1 to 100"


def _percent(n: UInt64) raises -> MemoryPercent:
    return MemoryPercent.new(n)


def _refusal(n: UInt64) -> String:
    """The message of the refusal `MemoryPercent.new(n)` raises; `accepted`
    when it takes `n`."""
    try:
        _ = MemoryPercent.new(n)
    except e:
        return String(e)
    return String("accepted")


def test_only_one_to_a_hundred_is_a_percent() raises:
    for good in [1, 50, 100]:
        assert_equal(_percent(UInt64(good)).get(), UInt8(good))
    for bad in [UInt64(0), 101, 256, 357, U64_MAX]:
        assert_equal(_refusal(bad), REFUSAL)
    assert_true(MemoryPercent.default() == MemoryPercent.POOL_DEFAULT)
    assert_equal(MemoryPercent.POOL_DEFAULT.get(), UInt8(100))
    assert_equal(String(MemoryPercent.FULL), "100")


def test_the_booked_part_rounds_down() raises:
    var ninety = _percent(90)
    assert_equal(ninety.of(251 * GIB), 251 * GIB * 90 // 100)
    assert_equal(ninety.of(251 * GIB), UInt64(242_558_278_041))
    assert_equal(_percent(33).of(10), UInt64(3))
    assert_equal(_percent(1).of(99), UInt64(0))
    assert_equal(MemoryPercent.FULL.of(U64_MAX), U64_MAX)
    assert_equal(ninety.of(U64_MAX), U64_MAX // 100 * 90 + 13)


def test_the_headroom_reports_three_figures() raises:
    var headroom = MemoryHeadroom.new(10 * GIB, _percent(80))
    assert_equal(headroom.configured_bytes(), 10 * GIB)
    assert_equal(headroom.percent().get(), UInt8(80))
    assert_equal(headroom.bookable_bytes(), 8 * GIB)
    var full = MemoryHeadroom.full(7)
    assert_true(full.percent() == MemoryPercent.FULL)
    assert_equal(full.bookable_bytes(), UInt64(7))


def test_the_key_names_the_configuration_setting() raises:
    assert_equal(String(MEMORY_PERCENT_KEY), "memory_schedulable_percent")


def test_the_refusal_is_a_value_that_writes_its_message() raises:
    assert_equal(String(MemoryPercentError()), REFUSAL)
    assert_true(MemoryPercentError() == MemoryPercentError())


def test_the_ends_of_a_byte_are_the_ends_of_the_refusal() raises:
    assert_equal(_refusal(100), "accepted")
    assert_equal(_refusal(101), REFUSAL)
    assert_equal(_refusal(255), REFUSAL)
    assert_equal(_refusal(256), REFUSAL)
    assert_equal(_refusal(1), "accepted")
    assert_equal(_refusal(0), REFUSAL)


def test_a_percent_writes_its_number_and_compares_by_it() raises:
    assert_equal(String(_percent(7)), "7")
    assert_true(_percent(7) == _percent(7))
    assert_false(_percent(7) == _percent(8))
    assert_true(_percent(7) < _percent(8))
    assert_false(_percent(8) < _percent(8))
    assert_true(_percent(9) > _percent(8))


def test_a_percent_of_nothing_is_nothing() raises:
    assert_equal(_percent(50).of(0), UInt64(0))
    assert_equal(MemoryPercent.FULL.of(0), UInt64(0))
    assert_equal(_percent(50).of(1), UInt64(0))
    assert_equal(_percent(50).of(3), UInt64(1))


def test_a_headroom_of_every_figure_compares_equal() raises:
    assert_true(MemoryHeadroom.new(5, _percent(80)) == MemoryHeadroom.new(5, _percent(80)))
    assert_false(MemoryHeadroom.new(5, _percent(80)) == MemoryHeadroom.new(6, _percent(80)))
    assert_false(MemoryHeadroom.new(5, _percent(80)) == MemoryHeadroom.new(5, _percent(81)))
    assert_true(MemoryHeadroom.full(5) == MemoryHeadroom.new(5, MemoryPercent.FULL))


def main() raises:
    test_only_one_to_a_hundred_is_a_percent()
    test_the_booked_part_rounds_down()
    test_the_headroom_reports_three_figures()
    test_the_key_names_the_configuration_setting()
    test_the_refusal_is_a_value_that_writes_its_message()
    test_the_ends_of_a_byte_are_the_ends_of_the_refusal()
    test_a_percent_writes_its_number_and_compares_by_it()
    test_a_percent_of_nothing_is_nothing()
    test_a_headroom_of_every_figure_compares_equal()
    print("test_memory: PASS")
