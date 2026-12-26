# =============================================================================
# test_memory_first_run.mojo: the memory curve a class is charged from its first
# kept run (`MemoryCurve.from_first_run`), beside the one of 16 scored runs
# (`MemoryCurve.of`) that the per-slot shadow reads.
#
# The ported tests of crates/js-sizing/src/tests/memory_first_run.rs:
# a_profile_with_no_kept_run_has_no_curve_from_its_first_run,
# one_kept_run_charges_its_own_values_with_the_margin_and_never_above_flat,
# two_kept_runs_charge_the_larger_of_their_values and
# the_first_run_curve_equals_the_scored_curve_once_sixteen_runs_are_scored.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    GIB,
    HALF_LIFE_MS,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Profile,
    RunSeries,
    TailSpans,
)

# When the runs of these tests end, and when every profile is read.
comptime E: UInt64 = 10 * HALF_LIFE_MS


def _rep(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _class(points: List[UInt32], n: Int) -> Profile:
    """A memory profile that learned `n` clean runs of `points`."""
    var p = Profile(MEMORY_UNIT)
    for _ in range(n):
        _ = p.check_and_learn(_pts(points), E, True)
    return p^


def _rising(secs: Int, rise: Int, low: UInt32, high: UInt32) -> List[UInt32]:
    """A run of `secs` seconds at `low` MiB for its first `rise` seconds, then
    at `high`."""
    var points = _rep(low, secs)
    for i in range(rise, secs):
        points[i] = high
    return points^


def _margined(mib: UInt64) -> UInt64:
    """`mib` with the margin of the flat memory booking, in bytes: `1.2 x mib +
    128 MiB`."""
    return (mib + (mib + 4) // 5 + 128) * MIB


def _first(p: Profile, flat: UInt64) -> MemoryCurve:
    var found = MemoryCurve.from_first_run(p, TailSpans(), flat, E)
    return found.take()


def test_a_profile_with_no_kept_run_has_no_curve_from_its_first_run() raises:
    var p = Profile(MEMORY_UNIT)
    assert_false(Bool(MemoryCurve.from_first_run(p, TailSpans(), 4 * GIB, E)))
    _ = p.check_and_learn(_pts(List[UInt32]()), E, True)
    assert_equal(p.runs(), 0)
    assert_false(Bool(MemoryCurve.from_first_run(p, TailSpans(), 4 * GIB, E)))
    _ = p.check_and_learn(_pts(_rep(500, 10)), E, True)
    assert_equal(p.runs(), 1)
    assert_true(Bool(MemoryCurve.from_first_run(p, TailSpans(), 4 * GIB, E)))


def test_one_kept_run_charges_its_own_values_with_the_margin_and_never_above_flat() raises:
    var p = _class(_rising(20, 10, 1000, 3000), 1)
    var curve = _first(p, 4 * GIB)
    assert_equal(curve.remaining_max(0), _margined(3000))
    assert_equal(curve.remaining_max(4000), _margined(3000))
    assert_equal(curve.remaining_max(12000), _margined(3000))
    assert_equal(curve.remaining_max(22000), 4 * GIB)
    assert_equal(curve.present(0), _margined(1000))
    assert_equal(curve.present(12000), _margined(3000))
    var capped = _first(p, 3 * GIB)
    assert_equal(capped.remaining_max(0), 3 * GIB)
    assert_equal(capped.present(0), _margined(1000))
    var small = _class(_rep(100, 10), 1)
    var low = _first(small, 2 * GIB)
    assert_equal(low.remaining_max(0), _margined(100))


def test_two_kept_runs_charge_the_larger_of_their_values() raises:
    var p = _class(_rep(500, 10), 1)
    _ = p.check_and_learn(_pts(_rep(900, 10)), E, True)
    var curve = _first(p, 4 * GIB)
    assert_equal(curve.remaining_max(0), _margined(900))
    assert_equal(curve.remaining_max(8000), _margined(900))


def test_the_first_run_curve_equals_the_scored_curve_once_sixteen_runs_are_scored() raises:
    var points = _rising(20, 10, 1000, 3000)
    var p = _class(points, 23)
    assert_false(Bool(MemoryCurve.of(p, TailSpans(), 4 * GIB, E)))
    assert_true(Bool(MemoryCurve.from_first_run(p, TailSpans(), 4 * GIB, E)))
    _ = p.check_and_learn(_pts(points), E, True)
    var scored = MemoryCurve.of(p, TailSpans(), 4 * GIB, E)
    var first = MemoryCurve.from_first_run(p, TailSpans(), 4 * GIB, E)
    assert_true(Bool(scored) and Bool(first))
    assert_true(first.value() == scored.value())


def main() raises:
    test_a_profile_with_no_kept_run_has_no_curve_from_its_first_run()
    test_one_kept_run_charges_its_own_values_with_the_margin_and_never_above_flat()
    test_two_kept_runs_charge_the_larger_of_their_values()
    test_the_first_run_curve_equals_the_scored_curve_once_sixteen_runs_are_scored()
    print("test_memory_first_run: PASS")
