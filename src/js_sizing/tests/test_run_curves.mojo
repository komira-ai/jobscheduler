# =============================================================================
# test_run_curves.mojo: a class's kept runs' series (`RunCurves`), learned
# beside the profile with the same end times and the same eviction; and the
# folding of their points to a period (`fold_points`, `period_of`).
#
# The ported tests of crates/js-sizing/src/tests/run_curves.rs:
# a_series_a_class_cannot_keep_is_not_learned,
# a_run_is_as_long_as_its_wall_time_within_its_last_point,
# the_oldest_series_leaves_with_the_oldest_run and
# completing_keeps_one_series_for_each_run_the_profile_keeps.
#
# Tests with no Rust counterpart, for the pieces Rust reaches only through
# those: points_fold_by_mean_for_cpu_and_by_maximum_for_memory,
# a_point_rounds_half_up_and_a_point_of_no_time_is_0 and
# a_series_equals_only_a_series_of_the_same_points.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    ClassCurve,
    Combine,
    EndedRun,
    MEMORY_UNIT,
    Profile,
    Pt,
    RunCurves,
    RunPoints,
    RunSeries,
    TailSpans,
    completed,
    fold_points,
    period_of,
)


def _rep(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _v(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _series(points: List[UInt32], every: UInt32, run_usec: UInt64) -> RunSeries:
    """A series of `points` of `every` seconds whose run lasts `run_usec`."""
    return RunSeries(every, points.copy(), run_usec)


def _last_age_with_a_curve(run_usec: UInt64) raises -> Optional[UInt64]:
    """The oldest age from 3000 to 6999 ms at which a class of one run of three
    points of 2 s lasting `run_usec` still has a curve."""
    var curves = RunCurves()
    var run = _series(_v(5, 5, 5), 2, run_usec)
    assert_true(curves.learn(run, 1))
    var profile = Profile(MEMORY_UNIT)
    assert_true(profile.check_and_learn(run, 1, True).learned)
    var class_curve = ClassCurve.of(profile, curves, TailSpans(), 1)
    assert_true(Bool(class_curve))
    var age = UInt64(6999)
    while age >= 3000:
        if Bool(class_curve.value().at(age)):
            return Optional[UInt64](age)
        age -= 1
    return None


def test_a_series_a_class_cannot_keep_is_not_learned() raises:
    var curves = RunCurves()
    assert_true(curves.is_empty())
    assert_false(curves.learn(_series(List[UInt32](), 1, 1000000), 1))
    assert_false(curves.learn(_series(_rep(1, 129), 1, 129000000), 2))
    assert_false(curves.learn(_series(_rep(1, 4), 3, 12000000), 3))
    assert_false(curves.learn(_series(_rep(1, 4), 1 << 16, 1000000), 4))
    assert_true(curves.is_empty())
    assert_equal(curves.period_secs(), 1)
    assert_true(curves.learn(_series(_rep(1, 128), 1, 128000000), 5))
    assert_true(curves.learn(_series(_rep(1, 4), 0, 4000000), 6))
    assert_true(curves.learn(_series(_rep(1, 1), 1 << 15, 1000000), 7))
    assert_equal(curves.len(), 3)
    assert_equal(curves.period_secs(), 1 << 15)


def test_a_run_is_as_long_as_its_wall_time_within_its_last_point() raises:
    var five = _last_age_with_a_curve(5000000)
    assert_true(Bool(five) and five.value() == 5000)
    var rounded = _last_age_with_a_curve(4999001)
    assert_true(Bool(rounded) and rounded.value() == 5000)
    var short = _last_age_with_a_curve(1000000)
    assert_true(Bool(short) and short.value() == 4001)
    var long = _last_age_with_a_curve(9000000)
    assert_true(Bool(long) and long.value() == 6000)


def test_the_oldest_series_leaves_with_the_oldest_run() raises:
    var curves = RunCurves()
    assert_equal(curves.heap_bytes(), 0)
    assert_true(curves.learn(_series(_rep(1, 100), 16, 1600000000), 0))
    assert_equal(curves.period_secs(), 16)
    for n in range(1, 64):
        assert_true(curves.learn(_series(_v(1, 2), 1, 2000000), UInt64(n)))
    assert_equal(curves.len(), 64)
    assert_equal(curves.period_secs(), 16)
    assert_true(curves.learn(_series(_v(1, 2), 1, 2000000), 64))
    assert_equal(curves.len(), 64)
    assert_equal(curves.period_secs(), 1)
    assert_true(curves.heap_bytes() > 0)
    assert_true(curves.heap_bytes() <= 64 * (48 + 128 * 4))


def test_completing_keeps_one_series_for_each_run_the_profile_keeps() raises:
    var profile = Profile(MEMORY_UNIT)
    var curves = RunCurves()
    for ended in range(1, 4):
        var run = _series(_v(8, 8), 1, 2000000)
        assert_true(profile.check_and_learn(run, UInt64(ended), True).learned)
        assert_true(curves.learn(run, UInt64(ended) + 100))
    var own = _series(_v(9, 9, 9), 1, 3000000)
    assert_true(curves.learn(own, 2))
    assert_equal(curves.len(), 4)
    var done = completed(curves, profile, TailSpans())
    assert_equal(done.len(), 3)
    assert_true(done != curves)
    var used = List[Bool]()
    for _ in range(3):
        used.append(False)
    var kept = done.take(2, used)
    assert_true(Bool(kept))
    assert_equal(kept.value().granularity_secs, 1)
    assert_equal(len(kept.value().points), 3)
    assert_equal(kept.value().points[0], 9)
    assert_equal(kept.value().points[1], 9)
    assert_equal(kept.value().points[2], 9)
    var fresh = List[Bool]()
    for _ in range(3):
        fresh.append(False)
    assert_false(Bool(done.take(101, fresh)))


def test_points_fold_by_mean_for_cpu_and_by_maximum_for_memory() raises:
    # Four points of 2 s, the last covering 1 s of a 7 s run, folded in pairs.
    var cpu = fold_points(4, 2, 7000, 2, Combine.Mean, _v(2, 4, 6, 12))
    assert_equal(len(cpu), 2)
    assert_true(cpu[0] == Pt(2 * 2000 + 4 * 2000, 4000))
    assert_true(cpu[1] == Pt(6 * 2000 + 12 * 1000, 3000))
    var memory = fold_points(5, 1, 5000, 2, Combine.Max, _v(10, 50, 30, 20, 40))
    assert_equal(len(memory), 3)
    assert_true(memory[0] == Pt(50, 1))
    assert_true(memory[1] == Pt(30, 1))
    assert_true(memory[2] == Pt(40, 1))
    var capped = fold_points(1, 1, 1000, 1, Combine.Mean, _v(70000))
    assert_true(capped[0] == Pt(65535 * 1000, 1000))
    var lone = fold_points(3, 4, 12000, 4, Combine.Max, _v(1, 2, 3))
    assert_equal(len(lone), 1)
    assert_true(lone[0] == Pt(3, 1))


def test_a_point_rounds_half_up_and_a_point_of_no_time_is_0() raises:
    assert_equal(Pt(1, 2).rounded(), 1)
    assert_equal(Pt(1, 3).rounded(), 0)
    assert_equal(Pt(5, 1).rounded(), 5)
    assert_equal(Pt(7, 0).rounded(), 0)
    assert_equal(Pt(100000000000, 1).rounded(), 4294967295)
    assert_true(Pt(1, 2) != Pt(1, 3))
    assert_true(Pt(1, 2) != Pt(2, 2))
    var none = List[EndedRun]()
    assert_equal(period_of(none), 1)


def test_a_series_equals_only_a_series_of_the_same_points() raises:
    var base = RunPoints(1, 2000, _v(3, 4))
    assert_true(base == RunPoints(1, 2000, _v(3, 4)))
    assert_false(base != RunPoints(1, 2000, _v(3, 4)))
    assert_true(base != RunPoints(2, 2000, _v(3, 4)))
    assert_true(base != RunPoints(1, 2001, _v(3, 4)))
    assert_true(base != RunPoints(1, 2000, _v(3, 5)))
    assert_true(base != RunPoints(1, 2000, _v(3, 4, 5)))
    assert_true(EndedRun(1, RunPoints(1, 2000, _v(3, 4))) == EndedRun(1, RunPoints(1, 2000, _v(3, 4))))
    assert_true(EndedRun(1, RunPoints(1, 2000, _v(3, 4))) != EndedRun(2, RunPoints(1, 2000, _v(3, 4))))
    assert_true(EndedRun(1, RunPoints(1, 2000, _v(3, 4))) != EndedRun(1, RunPoints(1, 2000, _v(3, 9))))
    var one = RunCurves()
    var two = RunCurves()
    assert_true(one == two)
    assert_true(one.learn(_series(_v(1), 1, 1000000), 1))
    assert_true(one != two)
    assert_true(two.learn(_series(_v(1), 1, 1000000), 1))
    assert_true(one == two)
    assert_true(two.learn(_series(_v(1), 1, 1000000), 2))
    assert_true(one.learn(_series(_v(1), 1, 1000000), 3))
    assert_true(one != two)
    # A run kept for an end time is taken once.
    var used = List[Bool]()
    used.append(False)
    assert_true(Bool(one.take(1, used)))
    assert_false(Bool(one.take(1, used)))
    # `used` shorter than the runs reads only the runs it covers.
    assert_false(Bool(one.take(3, used)))


def main() raises:
    test_a_series_a_class_cannot_keep_is_not_learned()
    test_a_run_is_as_long_as_its_wall_time_within_its_last_point()
    test_the_oldest_series_leaves_with_the_oldest_run()
    test_completing_keeps_one_series_for_each_run_the_profile_keeps()
    test_points_fold_by_mean_for_cpu_and_by_maximum_for_memory()
    test_a_point_rounds_half_up_and_a_point_of_no_time_is_0()
    test_a_series_equals_only_a_series_of_the_same_points()
    print("test_run_curves: PASS")
