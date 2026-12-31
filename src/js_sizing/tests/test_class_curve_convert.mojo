# =============================================================================
# test_class_curve_convert.mojo: a class a server kept before it kept the
# runs' series: its curve is converted from the profile's own record of each
# kept run (`completed`), and replaced run by run as new runs are learned with
# their series.
#
# The ported tests of crates/js-sizing/src/tests/class_curve_convert.rs:
# a_memory_class_with_no_series_is_read_from_its_start_slots_and_its_tail_spans,
# a_memory_run_with_no_tail_spans_holds_its_tail_peak_over_its_tail,
# a_cpu_class_with_no_series_holds_its_mean_after_128_s_over_its_tail,
# a_short_old_run_keeps_its_slots_and_its_partial_last_slot,
# a_kept_series_is_read_for_its_own_run_and_the_others_are_converted,
# two_series_of_runs_that_ended_together_are_read_each_for_one_run_in_learning_order and
# a_long_old_run_is_folded_to_128_points.
#
# Tests with no Rust counterpart, for the corners of the conversion Rust reaches
# only with stored data a test cannot make by learning:
# a_converted_run_is_at_least_a_second_and_at_most_what_128_points_of_2_to_the_15_s_cover and
# a_run_whose_tail_spans_are_empty_holds_its_tail_peak.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CPU_UNIT,
    ClassCurve,
    Combine,
    HALF_LIFE_MS,
    Kept,
    MEMORY_UNIT,
    MIB,
    MAX_RUN_SECS,
    Profile,
    RunCurves,
    RunSeries,
    TailSpans,
    Unit,
    completed,
    converted,
)

# When the runs of these tests end, and when every class is read.
comptime E: UInt64 = 10 * HALF_LIFE_MS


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


def _secs(points: List[UInt32]) -> RunSeries:
    """A series of one-second `points` whose run lasts exactly its points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _rep(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _parts(n1: Int, v1: UInt32, n2: Int = 0, v2: UInt32 = 0, n3: Int = 0, v3: UInt32 = 0) -> List[UInt32]:
    """`n` seconds at `value`, in order, for each of up to three parts."""
    var out = _rep(v1, n1)
    out.extend(_rep(v2, n2))
    out.extend(_rep(v3, n3))
    return out^


struct _Learned(Movable):
    """A profile in a unit that learned each series as ended at its time, and
    the memory tail spans learned beside it."""

    var profile: Profile
    var spans: TailSpans

    def __init__(out self, unit: Unit, runs: List[List[UInt32]], ended: List[UInt64]) raises:
        self.profile = Profile(unit)
        self.spans = TailSpans()
        for i in range(len(runs)):
            assert_true(self.profile.check_and_learn(_secs(runs[i]), ended[i], True).learned)
            self.spans.learn(_secs(runs[i]), ended[i])


def _one(unit: Unit, run: List[UInt32]) raises -> _Learned:
    var runs = List[List[UInt32]]()
    runs.append(run.copy())
    return _Learned(unit, runs, _u(E))


def _of(learned: _Learned, curves: RunCurves, spans: TailSpans) raises -> ClassCurve:
    var found = ClassCurve.of(learned.profile, curves, spans, E)
    assert_true(Bool(found))
    return found.take()


def _mib(n: UInt64) -> UInt64:
    return n * MIB


def test_a_memory_class_with_no_series_is_read_from_its_start_slots_and_its_tail_spans() raises:
    var run = _parts(128, 100, 32, 300, 140, 200)
    var learned = _one(MEMORY_UNIT, run)
    var curve = _of(learned, RunCurves(), learned.spans)
    assert_equal(curve.period_secs(), 4)
    var job = curve.at(0)
    assert_true(Bool(job))
    assert_equal(job.value().period_ms(), 4000)
    var expected = List[UInt64]()
    for k in range(75):
        if k < 32:
            expected.append(_mib(100))
        elif k < 40:
            expected.append(_mib(300))
        else:
            expected.append(_mib(200))
    assert_true(_same(job.value().values(), expected))
    assert_equal(job.value().end_ms(), 300000)


def test_a_memory_run_with_no_tail_spans_holds_its_tail_peak_over_its_tail() raises:
    var run = _parts(128, 100, 32, 300, 140, 200)
    var learned = _one(MEMORY_UNIT, run)
    var curve = _of(learned, RunCurves(), TailSpans())
    var job = curve.at(0)
    assert_true(Bool(job))
    assert_equal(job.value().value_at(127999), _mib(100))
    assert_equal(job.value().value_at(128000), _mib(300))
    assert_equal(job.value().value_at(299999), _mib(300))
    var short = TailSpans()
    short.learn(_secs(_parts(128, 1, 32, 250)), E)
    var with_short = _of(learned, RunCurves(), short)
    var held = with_short.at(0)
    assert_true(Bool(held))
    assert_equal(held.value().value_at(128000), _mib(250))
    assert_equal(held.value().value_at(299999), _mib(250))


def test_a_cpu_class_with_no_series_holds_its_mean_after_128_s_over_its_tail() raises:
    var run = _parts(128, 16, 32, 32, 140, 16)
    var learned = _one(CPU_UNIT, run)
    var curve = _of(learned, RunCurves(), learned.spans)
    assert_equal(curve.period_secs(), 4)
    var job = curve.at(0)
    assert_true(Bool(job))
    assert_equal(job.value().value_at(0), 1000)
    assert_equal(job.value().value_at(127999), 1000)
    assert_equal(job.value().value_at(128000), 1188)
    assert_equal(job.value().value_at(299999), 1188)
    assert_equal(job.value().end_ms(), 300000)


def test_a_short_old_run_keeps_its_slots_and_its_partial_last_slot() raises:
    var run = _parts(4, 4, 1, 12)
    var learned = _one(CPU_UNIT, run)
    var curve = _of(learned, RunCurves(), learned.spans)
    assert_equal(curve.period_secs(), 2)
    var job = curve.at(0)
    assert_true(Bool(job))
    assert_true(_same(job.value().values(), _u(250, 250, 750)))
    assert_equal(job.value().period_ms(), 2000)
    assert_equal(job.value().end_ms(), 6000)
    assert_false(Bool(curve.at(5001)))
    var last = curve.at(5000)
    assert_true(Bool(last))
    assert_true(_same(last.value().values(), _u(750)))
    assert_equal(last.value().into_first_ms(), 1000)


def test_a_kept_series_is_read_for_its_own_run_and_the_others_are_converted() raises:
    var runs = List[List[UInt32]]()
    runs.append(_rep(100, 6))
    runs.append(_rep(200, 40))
    var learned = _Learned(MEMORY_UNIT, runs, _u(E, E))
    var curves = RunCurves()
    var own = RunSeries(2, _rep(300, 3), 6000000)
    assert_true(curves.learn(own, E))
    var curve = _of(learned, curves, learned.spans)
    var job = curve.at(0)
    assert_true(Bool(job))
    assert_equal(job.value().value_at(0), _mib(250))
    assert_equal(job.value().value_at(6000), _mib(200))
    assert_equal(job.value().end_ms(), 40000)
    # A series kept for a run the profile no longer keeps is not read, and
    # completing drops it.
    var stale = RunCurves()
    assert_true(stale.learn(own, E + 1))
    var done = completed(stale, learned.profile, learned.spans)
    assert_equal(done.len(), 2)
    var again = completed(curves, learned.profile, learned.spans)
    assert_true(again == completed(again, learned.profile, learned.spans))
    var with_stale = ClassCurve.of(learned.profile, done, learned.spans, E)
    var without = ClassCurve.of(learned.profile, RunCurves(), learned.spans, E)
    assert_true(Bool(with_stale) and Bool(without) and with_stale.value() == without.value())


def test_two_series_of_runs_that_ended_together_are_read_each_for_one_run_in_learning_order() raises:
    var runs = List[List[UInt32]]()
    runs.append(_rep(100, 6))
    runs.append(_rep(200, 40))
    var learned = _Learned(MEMORY_UNIT, runs, _u(E, E))
    var curves = RunCurves()
    assert_true(curves.learn(RunSeries(2, _rep(300, 3), 6000000), E))
    assert_true(curves.learn(RunSeries(2, _rep(400, 20), 40000000), E))
    var job = _of(learned, curves, learned.spans).at(0)
    assert_true(Bool(job))
    # The largest of the 40 s run alone, 400 MiB, and the mean of the two,
    # 350 MiB: the runs that go on weigh in first.
    assert_equal(job.value().value_at(0), _mib(400))
    assert_equal(job.value().value_at(6000), _mib(400))
    assert_equal(job.value().end_ms(), 40000)


def test_a_long_old_run_is_folded_to_128_points() raises:
    var learned = _one(MEMORY_UNIT, _rep(64, 1000))
    var curve = _of(learned, RunCurves(), learned.spans)
    assert_equal(curve.period_secs(), 8)
    var job = curve.at(0)
    assert_true(Bool(job))
    assert_equal(len(job.value().values()), 125)
    assert_equal(job.value().value_at(999999), _mib(64))
    assert_equal(job.value().end_ms(), 1000000)


def _kept(slots: List[UInt32], covered_last: UInt8, tail_sum: UInt64, tail_secs: UInt64, tail_peak: UInt32) -> Kept:
    var start_sum = UInt64(0)
    for i in range(len(slots)):
        start_sum += UInt64(slots[i]) * 2
    return Kept(E, slots.copy(), covered_last, start_sum, tail_sum, tail_secs, tail_peak)


def test_a_converted_run_is_at_least_a_second_and_at_most_what_128_points_of_2_to_the_15_s_cover() raises:
    var none = Optional[List[UInt32]]()
    # A kept run with no slot and no seconds lasts one second.
    var empty = converted(_kept(List[UInt32](), 0, 0, 0, 0), Combine.Max, none)
    assert_equal(empty.run_ms, 1000)
    assert_equal(len(empty.points), 1)
    # A tail of more seconds than 128 points of 2^15 s cover is clamped to them.
    var huge = converted(_kept(_rep(5, 64), 2, 0, 1 << 40, 7), Combine.Max, none)
    assert_equal(huge.run_ms, MAX_RUN_SECS * 1000)
    assert_equal(huge.granularity_secs, 1 << 15)
    assert_equal(len(huge.points), 128)
    assert_equal(huge.points[0], 7)
    assert_equal(huge.points[127], 7)
    assert_true(huge.valid())


def test_a_run_whose_tail_spans_are_empty_holds_its_tail_peak() raises:
    var spans = Optional[List[UInt32]](List[UInt32]())
    var run = converted(_kept(_rep(5, 64), 2, 200, 100, 9), Combine.Max, spans)
    assert_equal(run.points[63], 5)
    assert_equal(run.points[64], 9)
    var held = Optional[List[UInt32]](_rep(3, 2))
    var spanned = converted(_kept(_rep(5, 64), 2, 200, 100, 9), Combine.Max, held)
    assert_equal(spanned.points[64], 3)
    assert_equal(spanned.points[65], 3)
    assert_equal(spanned.points[100], 3)


def main() raises:
    test_a_memory_class_with_no_series_is_read_from_its_start_slots_and_its_tail_spans()
    test_a_memory_run_with_no_tail_spans_holds_its_tail_peak_over_its_tail()
    test_a_cpu_class_with_no_series_holds_its_mean_after_128_s_over_its_tail()
    test_a_short_old_run_keeps_its_slots_and_its_partial_last_slot()
    test_a_kept_series_is_read_for_its_own_run_and_the_others_are_converted()
    test_two_series_of_runs_that_ended_together_are_read_each_for_one_run_in_learning_order()
    test_a_long_old_run_is_folded_to_128_points()
    test_a_converted_run_is_at_least_a_second_and_at_most_what_128_points_of_2_to_the_15_s_cover()
    test_a_run_whose_tail_spans_are_empty_holds_its_tail_peak()
    print("test_class_curve_convert: PASS")
