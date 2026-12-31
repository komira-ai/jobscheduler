# =============================================================================
# test_class_curve_young.mojo: a memory curve of a class whose runs end at
# different ages (`ClassCurve`): a point is the largest, over the lengths the
# kept runs reach past it, of the weighted mean of the point over the runs at
# least that long. A young job is charged at its first points what the runs
# that go on to its later points held there, not a mean that the runs which end
# first pull down. A CPU curve keeps the mean of the runs still running at each
# point.
#
# The ported tests of crates/js-sizing/src/tests/class_curve_young.rs:
# a_young_job_of_nine_short_small_runs_and_one_long_large_run_is_charged_the_long_run_from_its_start,
# a_point_is_the_mean_of_the_runs_still_running_there_when_the_longer_runs_hold_less,
# a_point_is_the_largest_mean_over_the_runs_at_least_as_long_as_a_later_point,
# the_runs_that_go_on_weigh_by_the_age_of_their_end,
# the_runs_that_go_on_weigh_alike_when_none_has_a_weight,
# a_class_whose_runs_end_together_is_charged_the_mean_of_its_runs_at_every_point,
# a_cpu_point_is_the_mean_of_the_runs_still_running_there and
# a_cpu_point_weighs_the_runs_still_running_there_alike_when_none_has_a_weight.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sizing import (
    CPU_UNIT,
    ClassCurve,
    HALF_LIFE_MS,
    JobCurve,
    MEMORY_UNIT,
    MIB,
    Profile,
    RunCurves,
    RunSeries,
    TailSpans,
    Unit,
)

# When the runs of these tests end, and when every class is read: each run
# weighs the same.
comptime E: UInt64 = 10 * HALF_LIFE_MS


def _rep(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _points(count: Int, value: UInt64) -> List[UInt64]:
    """`count` points of `value`."""
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _then(first: List[UInt64], second: List[UInt64]) -> List[UInt64]:
    """`first` followed by `second`."""
    var out = first.copy()
    for i in range(len(second)):
        out.append(second[i])
    return out^


def _same(a: List[UInt64], b: List[UInt64]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _whole(points: List[UInt32], every: UInt32) -> RunSeries:
    """A series of `points` of `every` seconds whose run lasts exactly its
    points."""
    return RunSeries(every, points.copy(), UInt64(len(points)) * UInt64(every) * 1000000)


@fieldwise_init
struct _Ended(Copyable, Movable):
    """A series and when its run ended."""

    var series: RunSeries
    var ended_ms: UInt64


def _curve_of(unit: Unit, runs: List[_Ended], at_ms: UInt64) raises -> ClassCurve:
    """The curve in `unit` of a class that learned each of `runs` as ended at
    its time, read at `at_ms`."""
    var profile = Profile(unit)
    var curves = RunCurves()
    for i in range(len(runs)):
        assert_true(profile.check_and_learn(runs[i].series, runs[i].ended_ms, True).learned)
        assert_true(curves.learn(runs[i].series, runs[i].ended_ms))
    var found = ClassCurve.of(profile, curves, TailSpans(), at_ms)
    assert_true(Bool(found))
    return found.take()


def _job(curve: ClassCurve, age_ms: UInt64) raises -> JobCurve:
    var found = curve.at(age_ms)
    assert_true(Bool(found))
    return found.take()


def _mib(n: UInt64) -> UInt64:
    return n * MIB


def test_a_young_job_of_nine_short_small_runs_and_one_long_large_run_is_charged_the_long_run_from_its_start() raises:
    var short = _rep(1024, 2)
    var long = _rep(47616, 40)
    var runs = List[_Ended]()
    for _ in range(9):
        runs.append(_Ended(_whole(short, 1), E))
    runs.append(_Ended(_whole(long, 1), E))
    var curve = _curve_of(MEMORY_UNIT, runs, E)
    assert_equal(curve.period_secs(), 1)
    var new = _job(curve, 0)
    assert_true(_same(new.values(), _points(40, _mib(47616))))
    assert_equal(new.end_ms(), 40000)
    var second = _job(curve, 1000)
    assert_true(_same(second.values(), _points(39, _mib(47616))))
    # The reading placement once used: (9 x 1024 + 47616) / 10 MiB.
    var ended0 = curve.at_ended0(0)
    assert_true(Bool(ended0))
    assert_equal(ended0.value().value_at(0), 5959267123)


def test_a_point_is_the_mean_of_the_runs_still_running_there_when_the_longer_runs_hold_less() raises:
    var short = _rep(300, 10)
    var long = _rep(100, 30)
    var runs = List[_Ended]()
    runs.append(_Ended(_whole(short, 1), E))
    runs.append(_Ended(_whole(long, 1), E))
    var new = _job(_curve_of(MEMORY_UNIT, runs, E), 0)
    assert_true(_same(new.values(), _then(_points(10, _mib(200)), _points(20, _mib(100)))))


def test_a_point_is_the_largest_mean_over_the_runs_at_least_as_long_as_a_later_point() raises:
    var a = _rep(100, 10)
    var b = _rep(400, 20)
    var c = _rep(100, 30)
    var runs = List[_Ended]()
    runs.append(_Ended(_whole(a, 1), E))
    runs.append(_Ended(_whole(b, 1), E))
    runs.append(_Ended(_whole(c, 1), E))
    var curve = _curve_of(MEMORY_UNIT, runs, E)
    var new = _job(curve, 0)
    assert_true(_same(new.values(), _then(_points(20, _mib(250)), _points(10, _mib(100)))))
    # Two runs reach 15 s: the job there is 250 MiB for 5 s, then 100 MiB.
    var older = _job(curve, 15000)
    assert_true(_same(older.values(), _then(_points(5, _mib(250)), _points(10, _mib(100)))))


def test_the_runs_that_go_on_weigh_by_the_age_of_their_end() raises:
    var short = _rep(100, 5)
    var old = _rep(400, 20)
    var new = _rep(100, 20)
    var at = E + HALF_LIFE_MS
    var runs = List[_Ended]()
    runs.append(_Ended(_whole(old, 1), E))
    runs.append(_Ended(_whole(short, 1), at))
    runs.append(_Ended(_whole(new, 1), at))
    var job = _job(_curve_of(MEMORY_UNIT, runs, at), 0)
    assert_true(_same(job.values(), _points(20, _mib(200))))


def test_the_runs_that_go_on_weigh_alike_when_none_has_a_weight() raises:
    var fresh = _rep(100, 10)
    var low = _rep(200, 30)
    var high = _rep(400, 30)
    var late = 33 * HALF_LIFE_MS
    var runs = List[_Ended]()
    runs.append(_Ended(_whole(low, 1), 0))
    runs.append(_Ended(_whole(high, 1), 1))
    runs.append(_Ended(_whole(fresh, 1), late))
    var job = _job(_curve_of(MEMORY_UNIT, runs, late), 0)
    assert_true(_same(job.values(), _points(30, _mib(300))))


def test_a_class_whose_runs_end_together_is_charged_the_mean_of_its_runs_at_every_point() raises:
    var low = _rep(100, 20)
    var high = _rep(400, 20)
    var at = E + HALF_LIFE_MS
    var runs = List[_Ended]()
    runs.append(_Ended(_whole(low, 1), E))
    runs.append(_Ended(_whole(high, 1), at))
    var curve = _curve_of(MEMORY_UNIT, runs, at)
    var new = _job(curve, 0)
    assert_true(_same(new.values(), _points(20, _mib(300))))
    var older = _job(curve, 10000)
    assert_true(_same(older.values(), _points(10, _mib(300))))
    # The comparison reading (each point the weighted mean over every kept run)
    # gives the same.
    var compared = curve.at_ended0(0)
    assert_true(Bool(compared))
    assert_true(_same(compared.value().values(), new.values()))


def test_a_cpu_point_is_the_mean_of_the_runs_still_running_there() raises:
    var short = _rep(16, 10)
    var long = _rep(32, 30)
    var runs = List[_Ended]()
    runs.append(_Ended(_whole(short, 1), E))
    runs.append(_Ended(_whole(long, 1), E))
    var new = _job(_curve_of(CPU_UNIT, runs, E), 0)
    assert_true(_same(new.values(), _then(_points(10, 1500), _points(20, 2000))))


def test_a_cpu_point_weighs_the_runs_still_running_there_alike_when_none_has_a_weight() raises:
    var fresh = _rep(48, 5)
    var short = _rep(16, 10)
    var long = _rep(32, 30)
    var late = 33 * HALF_LIFE_MS
    var runs = List[_Ended]()
    runs.append(_Ended(_whole(short, 1), 0))
    runs.append(_Ended(_whole(long, 1), 1))
    runs.append(_Ended(_whole(fresh, 1), late))
    var new = _job(_curve_of(CPU_UNIT, runs, late), 0)
    var want = _then(_points(5, 3000), _points(5, 1500))
    assert_true(_same(new.values(), _then(want, _points(20, 2000))))


def main() raises:
    test_a_young_job_of_nine_short_small_runs_and_one_long_large_run_is_charged_the_long_run_from_its_start()
    test_a_point_is_the_mean_of_the_runs_still_running_there_when_the_longer_runs_hold_less()
    test_a_point_is_the_largest_mean_over_the_runs_at_least_as_long_as_a_later_point()
    test_the_runs_that_go_on_weigh_by_the_age_of_their_end()
    test_the_runs_that_go_on_weigh_alike_when_none_has_a_weight()
    test_a_class_whose_runs_end_together_is_charged_the_mean_of_its_runs_at_every_point()
    test_a_cpu_point_is_the_mean_of_the_runs_still_running_there()
    test_a_cpu_point_weighs_the_runs_still_running_there_alike_when_none_has_a_weight()
    print("test_class_curve_young: PASS")
