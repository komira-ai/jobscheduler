# =============================================================================
# test_cpu_series_api.mojo: the well-formedness of a job's CPU series: which
# granularities and lengths are kept.
#
# The ported cases of `a_well_formed_series_is_kept_as_given` and
# `a_series_that_is_not_well_formed_is_refused`
# (crates/js-types/tests/cpu_series.rs), with every power of two a 16-bit
# granularity can be, the 128-point bound from both sides, and a series built
# by its fields.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import CPU_SERIES_MAX_POINTS, CpuSeries


def _zeros(n: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(n):
        out.append(UInt16(0))
    return out^


def _ones() -> List[UInt16]:
    var out = List[UInt16]()
    out.append(UInt16(1))
    return out^


def test_a_well_formed_series_is_kept_as_given() raises:
    var points = List[UInt16]()
    points.append(UInt16(0))
    points.append(UInt16(16))
    points.append(UInt16(65535))
    var series = CpuSeries.new(4, points^, 11_500_000, True).value().copy()
    assert_equal(series.granularity_secs, UInt32(4))
    assert_equal(len(series.points), 3)
    assert_equal(series.points[0], UInt16(0))
    assert_equal(series.points[1], UInt16(16))
    assert_equal(series.points[2], UInt16(65535))
    assert_equal(series.run_usec, UInt64(11_500_000))
    assert_true(series.partial)
    assert_true(Bool(CpuSeries.new(1, List[UInt16](), 0, False)))
    assert_true(Bool(CpuSeries.new(32768, _ones(), 1, False)))
    assert_true(Bool(CpuSeries.new(1, _zeros(CPU_SERIES_MAX_POINTS), 1, False)))


def test_a_series_that_is_not_well_formed_is_refused() raises:
    for granularity in [0, 3, 6, 65536, 1 << 31]:
        assert_false(Bool(CpuSeries.new(UInt32(granularity), _ones(), 1, False)))
    assert_false(
        Bool(CpuSeries.new(1, _zeros(CPU_SERIES_MAX_POINTS + 1), 1, False))
    )


def test_the_bound_is_128_points() raises:
    assert_equal(CPU_SERIES_MAX_POINTS, 128)
    assert_true(Bool(CpuSeries.new(1, _zeros(127), 1, False)))
    assert_true(Bool(CpuSeries.new(1, _zeros(128), 1, False)))
    assert_false(Bool(CpuSeries.new(1, _zeros(129), 1, False)))


def test_every_power_of_two_that_fits_sixteen_bits_is_a_granularity() raises:
    var g = UInt32(1)
    for _ in range(16):
        assert_true(Bool(CpuSeries.new(g, _ones(), 1, False)))
        assert_false(Bool(CpuSeries.new(g + 1 if g > 1 else UInt32(3), _ones(), 1, False)))
        g = g * 2
    assert_equal(g, UInt32(65536))
    assert_false(Bool(CpuSeries.new(g, _ones(), 1, False)))
    assert_false(Bool(CpuSeries.new(g * 2, _ones(), 1, False)))


def test_a_series_built_by_its_fields_says_whether_it_is_well_formed() raises:
    var good = CpuSeries(
        granularity_secs=8, points=_ones(), run_usec=3, partial=False
    )
    assert_true(good.is_well_formed())
    var bad_granularity = CpuSeries(
        granularity_secs=12, points=_ones(), run_usec=3, partial=False
    )
    assert_false(bad_granularity.is_well_formed())
    var too_long = CpuSeries(
        granularity_secs=1,
        points=_zeros(CPU_SERIES_MAX_POINTS + 1),
        run_usec=3,
        partial=True,
    )
    assert_false(too_long.is_well_formed())
    var too_wide = CpuSeries(
        granularity_secs=UInt32(1) << 31,
        points=_ones(),
        run_usec=3,
        partial=True,
    )
    assert_false(too_wide.is_well_formed())


def test_a_series_equals_one_of_the_same_fields() raises:
    var a = CpuSeries.new(2, _ones(), 5, True).value().copy()
    var b = CpuSeries.new(2, _ones(), 5, True).value().copy()
    assert_true(a == b)
    assert_false(a == CpuSeries.new(4, _ones(), 5, True).value())
    assert_false(a == CpuSeries.new(2, _zeros(1), 5, True).value())
    assert_false(a == CpuSeries.new(2, _ones(), 6, True).value())
    assert_false(a == CpuSeries.new(2, _ones(), 5, False).value())


def main() raises:
    test_a_well_formed_series_is_kept_as_given()
    test_a_series_that_is_not_well_formed_is_refused()
    test_the_bound_is_128_points()
    test_every_power_of_two_that_fits_sixteen_bits_is_a_granularity()
    test_a_series_built_by_its_fields_says_whether_it_is_well_formed()
    test_a_series_equals_one_of_the_same_fields()
    print("test_cpu_series_api: PASS")
