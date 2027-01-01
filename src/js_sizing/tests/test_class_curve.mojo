# =============================================================================
# test_class_curve.mojo: a class's curve (`ClassCurve`): the kept runs' own
# series at one period, read for a job of any age as, at each point, the
# weighted mean of the runs still running there for CPU, and for memory the
# largest such mean over the runs at least as long as each length the point is
# reached by.
#
# The ported tests of crates/js-sizing/src/tests/class_curve.rs:
# a_class_of_twenty_minute_runs_has_a_16_second_period_and_its_burst_is_in_the_sum_at_minute_15,
# a_class_of_3_second_runs_has_a_1_second_period_and_three_non_zero_points,
# the_period_is_the_smallest_power_of_two_that_holds_the_longest_run_and_its_coarsest_points,
# a_job_curve_is_at_each_point_the_largest_mean_of_the_runs_that_go_on_there,
# a_young_and_an_older_job_of_a_mixed_class_are_charged_the_same_at_each_moment_of_their_age,
# the_runs_of_a_class_weigh_by_the_age_of_their_end,
# runs_too_old_to_weigh_weigh_alike_only_when_every_run_is,
# runs_still_running_weigh_alike_when_none_has_a_weight,
# cpu_points_combine_to_the_period_by_their_largest_with_a_partial_last_point,
# cpu_of_a_run_folded_several_times_is_the_largest_of_its_points_in_each_period,
# a_mean_of_exactly_half_a_millicore_over_points_folded_to_the_period_rounds_up,
# jobs_of_a_class_at_different_ages_are_summed_at_their_own_ages_in_cpu_and_in_memory,
# memory_points_combine_to_the_period_by_their_maximum,
# a_cpu_burst_recorded_finer_than_the_period_is_held_whole_at_the_period,
# jobs_started_together_are_refused_once_their_summed_burst_passes_the_limit,
# a_figure_is_rounded_to_the_nearest_once_and_has_no_floor_or_margin and
# a_job_inside_a_point_holds_it_to_where_the_point_ends.
#
# Tests with no Rust counterpart: a_class_curve_is_equal_only_to_a_curve_of_the_same_runs
# (Rust derives its equality).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Binding,
    CPU_UNIT,
    ClassCurve,
    GIB,
    HALF_LIFE_MS,
    HostSum,
    JobCurve,
    JobTerm,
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


def _v(*values: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _rep(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _u(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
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


def _lasting(points: List[UInt32], every: UInt32, run_usec: UInt64) -> RunSeries:
    """A series of `points` of `every` seconds whose run lasts `run_usec`."""
    return RunSeries(every, points.copy(), run_usec)


@fieldwise_init
struct _Ended(Copyable, Movable):
    """A series and when its run ended."""

    var series: RunSeries
    var ended_ms: UInt64


def _runs(*items: _Ended) -> List[_Ended]:
    var out = List[_Ended]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


struct _Class(Movable):
    """A profile in a unit that learned each run, and the series learned beside
    it."""

    var profile: Profile
    var curves: RunCurves

    def __init__(out self, unit: Unit, runs: List[_Ended]) raises:
        self.profile = Profile(unit)
        self.curves = RunCurves()
        for i in range(len(runs)):
            assert_true(self.profile.check_and_learn(runs[i].series, runs[i].ended_ms, True).learned)
            assert_true(self.curves.learn(runs[i].series, runs[i].ended_ms))


def _curve_of(unit: Unit, runs: List[_Ended], at_ms: UInt64) raises -> ClassCurve:
    """The curve of `runs` in `unit`, read at `at_ms`."""
    var class_ = _Class(unit, runs)
    var found = ClassCurve.of(class_.profile, class_.curves, TailSpans(), at_ms)
    assert_true(Bool(found))
    return found.take()


def _job(curve: ClassCurve, age_ms: UInt64) raises -> JobCurve:
    var found = curve.at(age_ms)
    assert_true(Bool(found))
    return found.take()


def _mib(n: UInt64) -> UInt64:
    return n * MIB


def _refusal(host: HostSum, new: JobCurve, start_ms: UInt64, limit: UInt64) -> Optional[Binding]:
    try:
        host.fit(new, start_ms, limit)
    except refused:
        return Optional[Binding](refused)
    return None


def _start(found: Optional[UInt64], want: UInt64) -> Bool:
    return Bool(found) and found.value() == want


def _burst_points() -> List[UInt32]:
    var points = _rep(16, 75)
    points[56] = 320
    return points^


def test_a_class_of_twenty_minute_runs_has_a_16_second_period_and_its_burst_is_in_the_sum_at_minute_15() raises:
    var points = _burst_points()
    var curve = _curve_of(CPU_UNIT, _runs(_Ended(_whole(points, 16), E)), E)
    assert_equal(curve.period_secs(), 16)
    assert_equal(curve.runs(), 1)
    var job = _job(curve, 0)
    assert_equal(job.period_ms(), 16000)
    assert_equal(job.value_at(0), 1000)
    assert_equal(job.value_at(895999), 1000)
    assert_equal(job.value_at(896000), 20000)
    assert_equal(job.value_at(900000), 20000)
    assert_equal(job.value_at(911999), 20000)
    assert_equal(job.value_at(912000), 1000)
    assert_equal(job.end_ms(), 1200000)
    assert_equal(job.value_at(1200000), 0)

    var terms = List[JobTerm]()
    terms.append(JobTerm(job^))
    var sum = HostSum(terms^, 0, 0)
    var new = JobCurve.held(1000, 1000)
    assert_false(Bool(_refusal(sum, new, 0, 20500)))
    assert_false(Bool(_refusal(sum, new, 600000, 20500)))
    assert_false(Bool(_refusal(sum, new, 912000, 20500)))
    var refused = _refusal(sum, new, 900000, 20500)
    assert_true(Bool(refused))
    assert_equal(refused.value().from_ms, 900000)
    assert_equal(refused.value().at_ms, 900000)
    assert_equal(refused.value().total, 20000)
    assert_equal(refused.value().new_term, 1000)
    assert_true(_start(sum.earliest_start_from(new, 20500, 0), 0))
    var burst = JobCurve.held(1000, 1000000)
    assert_true(_start(sum.earliest_start_from(burst, 20500, 0), 912000))


def test_a_class_of_3_second_runs_has_a_1_second_period_and_three_non_zero_points() raises:
    var curve = _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(32, 16, 48), 1), E)), E)
    assert_equal(curve.period_secs(), 1)
    var job = _job(curve, 0)
    assert_true(_same(job.values(), _u(2000, 1000, 3000)))
    assert_equal(job.period_ms(), 1000)
    assert_equal(job.end_ms(), 3000)

    var burst_early = _job(_curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(32), 1), E)), E), 0)
    var burst_late = _job(_curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(0, 32), 1), E)), E), 0)
    assert_true(_same(burst_late.values(), _u(0, 2000)))
    var early_terms = List[JobTerm]()
    early_terms.append(JobTerm(burst_early^))
    var sum = HostSum(early_terms^, 0, 0)
    assert_false(Bool(_refusal(sum, burst_late, 0, 2000)))
    var late_terms = List[JobTerm]()
    late_terms.append(JobTerm(burst_late.copy()))
    var same = HostSum(late_terms^, 0, 0)
    assert_true(Bool(_refusal(same, burst_late, 0, 2000)))


def _period(points: List[UInt32], every: UInt32, run_usec: UInt64) raises -> UInt16:
    var curve = _curve_of(MEMORY_UNIT, _runs(_Ended(_lasting(points, every, run_usec), E)), E)
    return curve.period_secs()


def test_the_period_is_the_smallest_power_of_two_that_holds_the_longest_run_and_its_coarsest_points() raises:
    assert_equal(_period(_rep(5, 128), 1, 128000000), 1)
    assert_equal(_period(_rep(5, 65), 2, 129000000), 2)
    assert_equal(_period(_rep(5, 3), 32, 96000000), 32)
    assert_equal(_period(_rep(5, 128), 1, 127000001), 1)
    assert_equal(_period(_rep(5, 100), 4, 400000000), 4)
    assert_equal(_period(_rep(5, 128), 16, 2048000000), 16)
    var empty = _Class(MEMORY_UNIT, List[_Ended]())
    assert_false(Bool(ClassCurve.of(empty.profile, empty.curves, TailSpans(), E)))


def test_a_job_curve_is_at_each_point_the_largest_mean_of_the_runs_that_go_on_there() raises:
    var short = _rep(100, 10)
    var long = _rep(200, 30)
    var curve = _curve_of(MEMORY_UNIT, _runs(_Ended(_whole(short, 1), E), _Ended(_whole(long, 1), E)), E)
    var at_zero = _job(curve, 0)
    # The first 10 s are the long run alone, 200 MiB, above both runs' mean of
    # 150 MiB; the last 20 s it is the only run still running.
    var expected = List[UInt64]()
    for _ in range(30):
        expected.append(_mib(200))
    assert_true(_same(at_zero.values(), expected))
    assert_equal(at_zero.period_ms(), 1000)
    assert_equal(at_zero.into_first_ms(), 0)
    var twenty = List[UInt64]()
    for _ in range(20):
        twenty.append(_mib(200))
    var at_ten = _job(curve, 10000)
    assert_true(_same(at_ten.values(), twenty))
    assert_equal(at_ten.into_first_ms(), 0)
    var past_short = _job(curve, 10001)
    assert_true(_same(past_short.values(), twenty))
    assert_equal(past_short.into_first_ms(), 1)
    var at_the_end = _job(curve, 30000)
    assert_true(at_the_end.is_empty())
    assert_false(Bool(curve.at(30001)))
    assert_false(Bool(curve.at(18446744073709551615)))


def test_a_young_and_an_older_job_of_a_mixed_class_are_charged_the_same_at_each_moment_of_their_age() raises:
    var short = _rep(100, 20)
    var long = _rep(1000, 100)
    var runs = List[_Ended]()
    for n in range(9):
        runs.append(_Ended(_whole(short, 1), E + UInt64(n)))
    runs.append(_Ended(_whole(long, 1), E + 9))
    var curve = _curve_of(MEMORY_UNIT, runs, E + 9)
    var young = _job(curve, 0)
    # The long run it would be if it goes on, above the ten runs' mean of
    # 190 MiB, from its first second.
    assert_equal(young.value_at(0), _mib(1000))
    assert_equal(young.value_at(19999), _mib(1000))
    assert_equal(young.value_at(20000), _mib(1000))
    assert_equal(young.value_at(99999), _mib(1000))
    assert_equal(young.end_ms(), 100000)
    var older = _job(curve, 30000)
    assert_equal(older.value_at(0), _mib(1000))
    assert_equal(older.value_at(69999), _mib(1000))
    assert_equal(older.value_at(70000), 0)
    var diluted = curve.at_ended0(0)
    assert_true(Bool(diluted))
    assert_equal(diluted.value().value_at(0), _mib(190))
    assert_equal(diluted.value().value_at(20000), _mib(100))
    var ended0_older = curve.at_ended0(30000)
    assert_true(Bool(ended0_older))
    assert_equal(ended0_older.value().value_at(0), _mib(1000))
    assert_false(Bool(curve.at_ended0(100001)))


def test_the_runs_of_a_class_weigh_by_the_age_of_their_end() raises:
    var old = _rep(100, 4)
    var new = _rep(400, 4)
    var runs = _runs(_Ended(_whole(old, 1), E), _Ended(_whole(new, 1), E + HALF_LIFE_MS))
    var curve = _curve_of(MEMORY_UNIT, runs, E + HALF_LIFE_MS)
    var expected = _u(_mib(300), _mib(300), _mib(300), _mib(300))
    assert_true(_same(_job(curve, 0).values(), expected))


def test_runs_too_old_to_weigh_weigh_alike_only_when_every_run_is() raises:
    var a = _rep(100, 4)
    var b = _rep(300, 4)
    var late = 33 * HALF_LIFE_MS
    var stale = _runs(_Ended(_whole(a, 1), 0), _Ended(_whole(b, 1), 1))
    var curve = _curve_of(MEMORY_UNIT, stale, late)
    assert_true(_same(_job(curve, 0).values(), _u(_mib(200), _mib(200), _mib(200), _mib(200))))
    var one_fresh = _runs(_Ended(_whole(a, 1), 0), _Ended(_whole(b, 1), late))
    var fresh = _curve_of(MEMORY_UNIT, one_fresh, late)
    assert_true(_same(_job(fresh, 0).values(), _u(_mib(300), _mib(300), _mib(300), _mib(300))))


def test_runs_still_running_weigh_alike_when_none_has_a_weight() raises:
    var stale = _rep(100, 30)
    var fresh = _rep(200, 10)
    var late = 33 * HALF_LIFE_MS
    var runs = _runs(_Ended(_whole(stale, 1), 0), _Ended(_whole(fresh, 1), late))
    var curve = _curve_of(MEMORY_UNIT, runs, late)
    var job = _job(curve, 0)
    assert_equal(job.value_at(0), _mib(200))
    assert_equal(job.value_at(10000), _mib(100))
    assert_equal(job.value_at(29999), _mib(100))
    assert_false(Bool(curve.at(30001)))
    var ended0 = curve.at_ended0(0)
    assert_true(Bool(ended0))
    assert_equal(ended0.value().value_at(0), _mib(200))
    assert_equal(ended0.value().value_at(10000), 0)


def test_cpu_points_combine_to_the_period_by_their_largest_with_a_partial_last_point() raises:
    var runs = _runs(
        _Ended(_lasting(_v(2, 4, 6, 12), 2, 7000000), E),
        _Ended(_lasting(_v(32), 4, 4000000), E),
    )
    var curve = _curve_of(CPU_UNIT, runs, E)
    assert_equal(curve.period_secs(), 4)
    var job = _job(curve, 0)
    assert_true(_same(job.values(), _u(1125, 750)))
    assert_equal(job.period_ms(), 4000)


def test_cpu_of_a_run_folded_several_times_is_the_largest_of_its_points_in_each_period() raises:
    var points = List[UInt32]()
    for n in range(75):
        points.append(UInt32(n % 5 + 1))
    var long = _rep(16, 100)
    var runs = _runs(
        _Ended(_lasting(points, 2, 149000000), E),
        _Ended(_lasting(long, 4, 400000000), E),
    )
    var job = _job(_curve_of(CPU_UNIT, runs, E), 0)
    var values = job.values()
    # 4 s point k is the larger of 2 s points 2k and 2k + 1 (both whole), in
    # sixteenths: the point is (largest * 1000 / 16 + 1000) / 2 millicores,
    # rounded half up.
    for k in range(37):
        var a = UInt64((2 * k) % 5 + 1)
        var b = UInt64((2 * k + 1) % 5 + 1)
        var largest = a if a > b else b
        var want = (largest * 1000 + 16016) // 32
        assert_equal(values[k], want, "point " + String(k))
    assert_equal(values[37], 656)
    assert_equal(values[38], 1000)
    assert_equal(values[99], 1000)
    assert_equal(len(values), 100)


def test_a_mean_of_exactly_half_a_millicore_over_points_folded_to_the_period_rounds_up() raises:
    var long_at = _u(1, 5)
    var wants = _u(104, 188)
    for trial in range(2):
        var one = _rep(0, 76)
        var other = _rep(0, 76)
        one[74] = 1
        one[75] = 2
        other[75] = 2
        var long = _rep(0, 100)
        long[37] = UInt32(long_at[trial])
        var runs = _runs(
            _Ended(_lasting(one, 2, 151000000), E),
            _Ended(_lasting(other, 2, 151000000), E),
            _Ended(_lasting(long, 4, 400000000), E),
        )
        var curve = _curve_of(CPU_UNIT, runs, E)
        assert_equal(curve.period_secs(), 4)
        var job = _job(curve, 0)
        var values = job.values()
        assert_equal(len(values), 38)
        assert_equal(values[37], wants[trial], String(long_at[trial]))


def test_jobs_of_a_class_at_different_ages_are_summed_at_their_own_ages_in_cpu_and_in_memory() raises:
    var at = _u(0, 11999, 12000, 15999, 16000, 27999, 28000, 31999, 32000, 43999, 44000, 47999, 48000, 63999, 64000)
    var want = _u(3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 3, 3, 4, 4, 0)
    for kind in range(2):
        var unit = CPU_UNIT
        var points = _v(16, 32, 48, 64)
        var one = UInt64(1000)
        if kind == 1:
            unit = MEMORY_UNIT
            points = _v(1, 2, 3, 4)
            one = MIB
        var curve = _curve_of(unit, _runs(_Ended(_whole(points, 16), E)), E)
        var older = _job(curve, 20000)
        assert_equal(older.into_first_ms(), 4000)
        assert_true(_same(older.values(), _u(2 * one, 3 * one, 4 * one)))
        var terms = List[JobTerm]()
        terms.append(JobTerm(older^))
        terms.append(JobTerm(_job(curve, 0)))
        var sum = HostSum(terms^, 0, 0)
        for i in range(len(at)):
            assert_equal(sum.total_at(at[i]), want[i] * one)


def test_memory_points_combine_to_the_period_by_their_maximum() raises:
    var runs = _runs(
        _Ended(_whole(_v(10, 50, 30, 20, 40, 5), 1), E),
        _Ended(_lasting(_v(8), 4, 4000000), E),
    )
    var curve = _curve_of(MEMORY_UNIT, runs, E)
    assert_equal(curve.period_secs(), 4)
    # The first run alone, the longer, is above both runs' mean of
    # (50 + 8) / 2 = 29 MiB at the first point; the second run has ended by the
    # second.
    assert_true(_same(_job(curve, 0).values(), _u(_mib(50), _mib(40))))


def test_a_cpu_burst_recorded_finer_than_the_period_is_held_whole_at_the_period() raises:
    var fine = _rep(4, 100)
    fine[11] = 640
    fine[12] = 640
    var coarse = _rep(4, 75)
    coarse[5] = 640
    coarse[6] = 640
    var runs = _runs(_Ended(_whole(fine, 2), E), _Ended(_whole(coarse, 4), E))
    var curve = _curve_of(CPU_UNIT, runs, E)
    assert_equal(curve.period_secs(), 4)
    var job = _job(curve, 0)
    var values = job.values()
    assert_equal(values[3], 250)
    assert_equal(values[4], 250)
    assert_equal(values[5], 40000)
    assert_equal(values[6], 40000)
    assert_equal(values[7], 250)
    assert_equal(values[8], 250)
    assert_equal(len(values), 75)


def test_jobs_started_together_are_refused_once_their_summed_burst_passes_the_limit() raises:
    for kind in range(2):
        var unit = CPU_UNIT
        var idle = UInt32(4)
        var burst = UInt32(640)
        var one = UInt64(40000)
        var limit = UInt64(88000)
        if kind == 1:
            unit = MEMORY_UNIT
            idle = 1 << 10
            burst = 100 << 10
            one = _mib(100 << 10)
            limit = 256 * GIB
        var fine = _rep(idle, 100)
        fine[11] = burst
        fine[12] = burst
        var coarse = _rep(idle, 75)
        coarse[5] = burst
        coarse[6] = burst
        var runs = _runs(_Ended(_whole(fine, 2), E), _Ended(_whole(coarse, 4), E))
        var job = _job(_curve_of(unit, runs, E), 0)
        var sum = HostSum(List[JobTerm](), 0, 0)
        for _ in range(2):
            assert_false(Bool(_refusal(sum, job, 0, limit)), String(kind))
            sum.add(JobTerm(job.copy()))
        var refused = _refusal(sum, job, 0, limit)
        assert_true(Bool(refused), String(kind))
        var want = Binding(5, 20000, 20000, 2 * one, one, 0, limit)
        assert_true(refused.value() == want, String(kind))


def test_a_figure_is_rounded_to_the_nearest_once_and_has_no_floor_or_margin() raises:
    var cpu = _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(1, 3, 8), 1), E)), E)
    assert_true(_same(_job(cpu, 0).values(), _u(63, 188, 500)))
    var memory = _curve_of(MEMORY_UNIT, _runs(_Ended(_whole(_v(1, 7), 1), E)), E)
    assert_true(_same(_job(memory, 0).values(), _u(MIB, 7 * MIB)))
    var both = _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(1), 1), E), _Ended(_whole(_v(2), 1), E)), E)
    assert_true(_same(_job(both, 0).values(), _u(94)))


def test_a_job_inside_a_point_holds_it_to_where_the_point_ends() raises:
    var points = _burst_points()
    var curve = _curve_of(CPU_UNIT, _runs(_Ended(_whole(points, 16), E)), E)
    var job = _job(curve, 905000)
    assert_equal(job.into_first_ms(), 9000)
    assert_equal(job.value_at(0), 20000)
    assert_equal(job.value_at(6999), 20000)
    assert_equal(job.value_at(7000), 1000)
    assert_equal(job.end_ms(), 1200000 - 905000)


def test_a_class_curve_is_equal_only_to_a_curve_of_the_same_runs() raises:
    var base = _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(16, 32), 1), E)), E)
    assert_true(base == _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(16, 32), 1), E)), E))
    assert_false(base != _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(16, 32), 1), E)), E))
    assert_true(base != _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(16, 33), 1), E)), E))
    assert_true(base != _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(16, 32, 1), 1), E)), E))
    assert_true(base != _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(16, 32), 2), E)), E))
    var two = _runs(_Ended(_whole(_v(16, 32), 1), E), _Ended(_whole(_v(16, 32), 1), E))
    assert_true(base != _curve_of(CPU_UNIT, two, E))
    assert_true(base != _curve_of(MEMORY_UNIT, _runs(_Ended(_whole(_v(16, 32), 1), E)), E))
    assert_true(base != _curve_of(CPU_UNIT, _runs(_Ended(_whole(_v(16, 32), 1), E)), E + HALF_LIFE_MS))


def main() raises:
    test_a_class_of_twenty_minute_runs_has_a_16_second_period_and_its_burst_is_in_the_sum_at_minute_15()
    test_a_class_of_3_second_runs_has_a_1_second_period_and_three_non_zero_points()
    test_the_period_is_the_smallest_power_of_two_that_holds_the_longest_run_and_its_coarsest_points()
    test_a_job_curve_is_at_each_point_the_largest_mean_of_the_runs_that_go_on_there()
    test_a_young_and_an_older_job_of_a_mixed_class_are_charged_the_same_at_each_moment_of_their_age()
    test_the_runs_of_a_class_weigh_by_the_age_of_their_end()
    test_runs_too_old_to_weigh_weigh_alike_only_when_every_run_is()
    test_runs_still_running_weigh_alike_when_none_has_a_weight()
    test_cpu_points_combine_to_the_period_by_their_largest_with_a_partial_last_point()
    test_cpu_of_a_run_folded_several_times_is_the_largest_of_its_points_in_each_period()
    test_a_mean_of_exactly_half_a_millicore_over_points_folded_to_the_period_rounds_up()
    test_jobs_of_a_class_at_different_ages_are_summed_at_their_own_ages_in_cpu_and_in_memory()
    test_memory_points_combine_to_the_period_by_their_maximum()
    test_a_cpu_burst_recorded_finer_than_the_period_is_held_whole_at_the_period()
    test_jobs_started_together_are_refused_once_their_summed_burst_passes_the_limit()
    test_a_figure_is_rounded_to_the_nearest_once_and_has_no_floor_or_margin()
    test_a_job_inside_a_point_holds_it_to_where_the_point_ends()
    test_a_class_curve_is_equal_only_to_a_curve_of_the_same_runs()
    print("test_class_curve: PASS")
