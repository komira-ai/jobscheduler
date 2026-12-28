# =============================================================================
# test_memory_series_api.mojo: the well-formedness of a job's memory series,
# and the peak it gives.
#
# The ported cases of `a_well_formed_series_is_kept_as_given`,
# `a_series_that_is_not_well_formed_is_refused` and
# `the_peak_is_the_largest_point_in_bytes`
# (crates/js-types/tests/memory_series.rs), with the 128-point bound from both
# sides, a series built by its fields, and its swap flag.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    MEMORY_SERIES_BYTES_PER_POINT,
    MEMORY_SERIES_MAX_POINTS,
    MemorySeries,
)

comptime U32_MAX = UInt32(4294967295)


def _zeros(n: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(n):
        out.append(UInt32(0))
    return out^


def _of(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for v in values:
        out.append(v)
    return out^


def _series(var points: List[UInt32]) -> MemorySeries:
    return MemorySeries.new(1, points^, 1, False).value().copy()


def test_a_well_formed_series_is_kept_as_given() raises:
    var series = MemorySeries.new(
        4, _of(0, 16, U32_MAX), 11_500_000, True
    ).value().copy()
    assert_equal(series.granularity_secs, UInt32(4))
    assert_equal(len(series.points), 3)
    assert_equal(series.points[0], UInt32(0))
    assert_equal(series.points[1], UInt32(16))
    assert_equal(series.points[2], U32_MAX)
    assert_equal(series.run_usec, UInt64(11_500_000))
    assert_true(series.partial)
    assert_true(Bool(MemorySeries.new(1, List[UInt32](), 0, False)))
    assert_true(Bool(MemorySeries.new(32768, _of(1), 1, False)))
    assert_true(
        Bool(MemorySeries.new(1, _zeros(MEMORY_SERIES_MAX_POINTS), 1, False))
    )


def test_a_series_that_is_not_well_formed_is_refused() raises:
    for granularity in [0, 3, 6, 65536, 1 << 31]:
        assert_false(
            Bool(MemorySeries.new(UInt32(granularity), _of(1), 1, False))
        )
    assert_false(
        Bool(
            MemorySeries.new(
                1, _zeros(MEMORY_SERIES_MAX_POINTS + 1), 1, False
            )
        )
    )


def test_the_peak_is_the_largest_point_in_bytes() raises:
    assert_equal(MEMORY_SERIES_BYTES_PER_POINT, UInt64(1) << 20)
    assert_equal(_series(_of(3, 9, 2)).peak_bytes().value(), UInt64(9) << 20)
    assert_equal(_series(_of(9, 3)).peak_bytes().value(), UInt64(9) << 20)
    assert_equal(_series(_of(0)).peak_bytes().value(), UInt64(0))
    assert_false(Bool(_series(List[UInt32]()).peak_bytes()))
    assert_equal(
        _series(_of(U32_MAX)).peak_bytes().value(),
        UInt64(U32_MAX) << 20,
    )


def test_a_series_made_by_new_counts_no_swap() raises:
    assert_false(_series(_of(1)).counts_swap)


def test_the_bound_is_128_points() raises:
    assert_equal(MEMORY_SERIES_MAX_POINTS, 128)
    assert_true(Bool(MemorySeries.new(1, _zeros(127), 1, False)))
    assert_true(Bool(MemorySeries.new(1, _zeros(128), 1, False)))
    assert_false(Bool(MemorySeries.new(1, _zeros(129), 1, False)))


def test_a_series_built_by_its_fields_says_whether_it_is_well_formed() raises:
    var swapping = MemorySeries(
        granularity_secs=2,
        points=_of(5, 7),
        run_usec=9,
        partial=False,
        counts_swap=True,
    )
    assert_true(swapping.is_well_formed())
    assert_true(swapping.counts_swap)
    assert_equal(swapping.peak_bytes().value(), UInt64(7) << 20)
    var bad = MemorySeries(
        granularity_secs=3,
        points=_of(5),
        run_usec=9,
        partial=False,
        counts_swap=True,
    )
    assert_false(bad.is_well_formed())
    var too_wide = MemorySeries(
        granularity_secs=65536,
        points=_of(5),
        run_usec=9,
        partial=False,
        counts_swap=False,
    )
    assert_false(too_wide.is_well_formed())
    var too_long = MemorySeries(
        granularity_secs=1,
        points=_zeros(MEMORY_SERIES_MAX_POINTS + 1),
        run_usec=9,
        partial=False,
        counts_swap=False,
    )
    assert_false(too_long.is_well_formed())


def test_a_series_equals_one_of_the_same_fields() raises:
    var a = MemorySeries.new(2, _of(1), 5, True).value().copy()
    assert_true(a == MemorySeries.new(2, _of(1), 5, True).value())
    assert_false(a == MemorySeries.new(4, _of(1), 5, True).value())
    assert_false(a == MemorySeries.new(2, _of(2), 5, True).value())
    assert_false(a == MemorySeries.new(2, _of(1), 6, True).value())
    assert_false(a == MemorySeries.new(2, _of(1), 5, False).value())
    var swapping = a.copy()
    swapping.counts_swap = True
    assert_false(a == swapping)


def main() raises:
    test_a_well_formed_series_is_kept_as_given()
    test_a_series_that_is_not_well_formed_is_refused()
    test_the_peak_is_the_largest_point_in_bytes()
    test_a_series_made_by_new_counts_no_swap()
    test_the_bound_is_128_points()
    test_a_series_built_by_its_fields_says_whether_it_is_well_formed()
    test_a_series_equals_one_of_the_same_fields()
    print("test_memory_series_api: PASS")
