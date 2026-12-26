# =============================================================================
# test_profile_check.mojo: a profile checks each run against itself before it
# learns it: what is scored, when a run is learned, how many runs and scores
# are kept, and when a class is shaped.
#
# The ported tests of crates/js-sizing/src/tests/profile_check.rs:
# the_first_run_is_learned_and_not_scored, an_empty_series_changes_nothing,
# a_run_is_scored_from_eight_kept_runs, a_busier_run_is_scored_by_second,
# a_slot_predicts_its_mean_from_four_runs,
# tail_seconds_are_scored_against_the_tail,
# a_run_longer_than_the_class_scores_its_new_slots_against_the_level,
# a_run_checked_against_weightless_runs_is_scored_against_zero,
# the_profile_keeps_the_last_64_runs, the_window_keeps_the_last_16_scores,
# a_phased_class_becomes_shaped_after_24_runs,
# a_class_of_one_slot_stays_flat, a_constant_class_stays_flat,
# shaped_needs_each_of_its_four_conditions, the_fit_is_per_mille_of_flat,
# an_unclean_run_may_only_raise_the_class,
# an_unclean_run_is_not_learned_by_an_empty_profile,
# an_unlearned_run_is_still_scored,
# a_run_overruns_its_predicted_peak_above_a_quarter,
# the_overruns_window_drops_the_oldest_after_16 and
# tail_runs_counts_the_runs_past_128_seconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CHECK_RUNS,
    CPU_UNIT,
    Checked,
    HALF_LIFE_MS,
    MAX_RUNS,
    MIN_RUNS,
    Profile,
    RunSeries,
    Window,
    shaped_by,
)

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


def _cat(*parts: List[UInt32]) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points whose run lasts exactly its points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _learn(mut p: Profile, points: List[UInt32], n: Int):
    """Feeds `points` as `n` clean runs ending at `E`."""
    for _ in range(n):
        _ = p.check_and_learn(_pts(points), E, True)


def _class(points: List[UInt32], n: Int) -> Profile:
    """A profile of the CPU unit that learned `n` clean runs of `points`."""
    var p = Profile(CPU_UNIT)
    _learn(p, points, n)
    return p^


def _some32(found: Optional[UInt32], value: UInt32) -> Bool:
    return Bool(found) and found.value() == value


def _some64(found: Optional[UInt64], value: UInt64) -> Bool:
    return Bool(found) and found.value() == value


def _errors(c: Checked, curve: UInt64, flat: UInt64) -> Bool:
    """Whether the run was scored with exactly these two errors."""
    return _some64(c.curve_error, curve) and _some64(c.flat_error, flat)


def test_the_first_run_is_learned_and_not_scored() raises:
    var p = Profile(CPU_UNIT)
    var c = p.check_and_learn(_pts(_v(4, 8, 6, 2)), E, True)
    var want = Checked(True, 1, 5, 6, None, None, None, None, None, Window(), False)
    assert_true(c == want)


def test_an_empty_series_changes_nothing() raises:
    var p = _class(_v(10, 10, 10, 10), 9)
    var before = p.copy()
    var none = RunSeries(1, List[UInt32](), 7000000)
    for pass_index in range(2):
        var c = p.check_and_learn(none, E, pass_index == 0)
        assert_false(c.learned)
        assert_equal(c.runs, 9)
        assert_equal(c.actual_mean, 0)
        assert_equal(c.actual_peak, 0)
        assert_false(Bool(c.predicted_level))
        assert_false(Bool(c.predicted_peak))
        assert_false(Bool(c.curve_error))
        assert_false(Bool(c.flat_error))
        assert_true(c.window == p.window())
        assert_false(c.shaped)
    assert_true(p == before)


def test_a_run_is_scored_from_eight_kept_runs() raises:
    var p = Profile(CPU_UNIT)
    for _ in range(MIN_RUNS):
        var c = p.check_and_learn(_pts(_rep(10, 4)), E, True)
        assert_false(Bool(c.curve_error))
        assert_false(Bool(c.flat_error))
        assert_false(Bool(c.predicted_peak))
        assert_equal(c.window.runs, 0)
    var c = p.check_and_learn(_pts(_rep(10, 4)), E, True)
    assert_true(_errors(c, 0, 0))
    assert_true(_some32(c.predicted_level, 10))
    assert_true(_some32(c.predicted_peak, 10))
    assert_equal(c.window.runs, 1)
    assert_false(c.shaped)


def test_a_busier_run_is_scored_by_second() raises:
    var p = _class(_rep(10, 4), 8)
    var c = p.check_and_learn(_pts(_rep(20, 4)), E, True)
    assert_true(c.learned)
    assert_equal(c.runs, 9)
    assert_equal(c.actual_mean, 20)
    assert_equal(c.actual_peak, 20)
    assert_true(_some32(c.predicted_level, 10))
    assert_true(_some32(c.predicted_peak, 10))
    assert_true(_errors(c, 40, 40))
    assert_true(c.window == Window(1, 40, 40))
    assert_true(c.window.fit_permille().value() == 1000)
    assert_true(_some32(p.level(E), 11))


def test_a_slot_predicts_its_mean_from_four_runs() raises:
    var long = _v(10, 10, 10, 10, 50, 50)
    var three = _class(_rep(10, 4), 5)
    _learn(three, long, 3)
    assert_equal(three.slot_runs(2), 3)
    assert_true(_some32(three.level(E), 16))
    var c = three.check_and_learn(_pts(long), E, True)
    assert_true(_errors(c, 68, 92))
    assert_true(_some32(c.predicted_peak, 50))

    var four = _class(_rep(10, 4), 4)
    _learn(four, long, 4)
    assert_equal(four.slot_runs(2), 4)
    assert_true(_some32(four.level(E), 18))
    var d = four.check_and_learn(_pts(long), E, True)
    assert_true(_errors(d, 0, 96))
    assert_true(_some32(d.predicted_peak, 50))


def test_tail_seconds_are_scored_against_the_tail() raises:
    var base = _cat(_rep(10, 128), _v(30, 50))
    var p = _class(base, 8)
    assert_true(_some32(p.tail(E), 40))
    assert_true(_some32(p.level(E), 10))
    var run = _cat(_rep(10, 128), _v(70, 90))
    var c = p.check_and_learn(_pts(run), E, True)
    assert_true(_errors(c, 80, 140))
    assert_equal(c.actual_mean, 11)
    assert_equal(c.actual_peak, 90)
    assert_true(_some32(c.predicted_peak, 10))


def test_a_run_longer_than_the_class_scores_its_new_slots_against_the_level() raises:
    var p = _class(_rep(10, 4), 8)
    var c = p.check_and_learn(_pts(_v(10, 10, 10, 10, 30, 30)), E, True)
    assert_true(_errors(c, 40, 40))
    assert_true(_some32(c.predicted_peak, 10))


def test_a_run_checked_against_weightless_runs_is_scored_against_zero() raises:
    var p = _class(_v(10, 10), 8)
    var c = p.check_and_learn(_pts(_v(10, 10)), E + 100 * HALF_LIFE_MS, True)
    assert_true(c.learned)
    assert_false(Bool(c.predicted_level))
    assert_true(_some32(c.predicted_peak, 0))
    assert_true(_errors(c, 20, 20))
    assert_equal(c.actual_mean, 10)


def test_the_profile_keeps_the_last_64_runs() raises:
    var p = _class(_v(10, 10), MAX_RUNS)
    assert_equal(p.runs(), MAX_RUNS)
    var c = p.check_and_learn(_pts(_v(1010, 1010)), E, True)
    assert_equal(c.runs, MAX_RUNS)
    assert_equal(p.runs(), MAX_RUNS)
    assert_true(_some32(p.level(E), 26))
    var q = Profile(CPU_UNIT)
    _ = q.check_and_learn(_pts(_v(1000, 1000)), E, True)
    _learn(q, _v(10, 10), MAX_RUNS)
    assert_equal(q.runs(), MAX_RUNS)
    assert_true(_some32(q.level(E), 10))


def test_the_window_keeps_the_last_16_scores() raises:
    var p = Profile(CPU_UNIT)
    var curves = List[UInt64]()
    var flats = List[UInt64]()
    var any_error = False
    for i in range(40):
        var v = UInt32(10 + (i % 7) * 5)
        var c = p.check_and_learn(_pts(_rep(v, 4)), E, True)
        if c.curve_error and c.flat_error:
            curves.append(c.curve_error.value())
            flats.append(c.flat_error.value())
            if c.curve_error.value() > 0:
                any_error = True
        var first = 0
        if len(curves) > CHECK_RUNS:
            first = len(curves) - CHECK_RUNS
        var curve_sum = UInt64(0)
        var flat_sum = UInt64(0)
        for k in range(first, len(curves)):
            curve_sum += curves[k]
            flat_sum += flats[k]
        assert_equal(c.window.runs, len(curves) - first)
        assert_equal(c.window.curve_error, curve_sum)
        assert_equal(c.window.flat_error, flat_sum)
        assert_true(p.window() == c.window)
    assert_true(len(curves) > CHECK_RUNS)
    assert_true(any_error)


def test_a_phased_class_becomes_shaped_after_24_runs() raises:
    var run = List[UInt32]()
    for s in range(40):
        if s >= 20 and s < 24:
            run.append(100)
        else:
            run.append(10)
    var p = Profile(CPU_UNIT)
    for i in range(1, 31):
        var c = p.check_and_learn(_pts(run), E, True)
        assert_equal(c.shaped, i >= 24)
        assert_equal(p.shaped(), c.shaped)
    var w = p.window()
    assert_equal(w.runs, CHECK_RUNS)
    assert_equal(w.curve_error, 0)
    assert_true(w.flat_error > 0)
    assert_equal(w.fit_permille().value(), 0)


def test_a_class_of_one_slot_stays_flat() raises:
    var p = Profile(CPU_UNIT)
    for i in range(30):
        var v = UInt32(30)
        if i % 2 == 0:
            v = 10
        _ = p.check_and_learn(_pts(_v(v, v)), E, True)
    var w = p.window()
    assert_equal(w.runs, CHECK_RUNS)
    assert_true(w.flat_error > 0)
    assert_equal(w.fit_permille().value(), 1000)
    assert_false(p.shaped())


def test_a_constant_class_stays_flat() raises:
    var p = _class(_rep(10, 4), 30)
    var w = p.window()
    assert_equal(w.runs, CHECK_RUNS)
    assert_equal(w.curve_error, 0)
    assert_equal(w.flat_error, 0)
    assert_false(Bool(w.fit_permille()))
    assert_false(p.shaped())


def test_shaped_needs_each_of_its_four_conditions() raises:
    var full = Window(CHECK_RUNS, 800, 1000)
    assert_true(shaped_by(MIN_RUNS, full))
    assert_false(shaped_by(MIN_RUNS - 1, full))
    assert_false(shaped_by(MIN_RUNS, Window(CHECK_RUNS, 801, 1000)))
    assert_false(shaped_by(MIN_RUNS, Window(CHECK_RUNS - 1, 800, 1000)))
    assert_false(shaped_by(MIN_RUNS, Window(CHECK_RUNS, 0, 0)))
    assert_true(shaped_by(MIN_RUNS, Window(CHECK_RUNS, 0, 1)))


def test_the_fit_is_per_mille_of_flat() raises:
    var w = Window(CHECK_RUNS, 800, 1000)
    assert_equal(w.fit_permille().value(), 800)
    assert_false(Bool(Window(CHECK_RUNS, 800, 0).fit_permille()))
    var most = Window(CHECK_RUNS, 18446744073709551615, 1)
    assert_equal(most.fit_permille().value(), 18446744073709551615)


def test_an_unclean_run_may_only_raise_the_class() raises:
    var p = _class(_v(10, 10), 1)
    var below = p.check_and_learn(_pts(_v(5, 5)), E, False)
    assert_false(below.learned)
    assert_equal(below.runs, 1)
    assert_equal(below.actual_mean, 5)
    assert_true(_some32(below.predicted_level, 10))
    var equal = p.check_and_learn(_pts(_v(10, 10)), E, False)
    assert_false(equal.learned)
    assert_equal(p.runs(), 1)
    var above = p.check_and_learn(_pts(_v(20, 20)), E, False)
    assert_true(above.learned)
    assert_equal(above.runs, 2)
    assert_true(_some32(p.level(E), 15))


def test_an_unclean_run_is_not_learned_by_an_empty_profile() raises:
    var p = Profile(CPU_UNIT)
    var c = p.check_and_learn(_pts(_v(20, 20)), E, False)
    assert_false(c.learned)
    assert_equal(c.runs, 0)
    assert_equal(c.actual_mean, 20)
    assert_false(Bool(c.predicted_level))
    assert_equal(p.runs(), 0)


def test_an_unlearned_run_is_still_scored() raises:
    var p = _class(_rep(10, 4), 8)
    var c = p.check_and_learn(_pts(_rep(5, 4)), E, False)
    assert_false(c.learned)
    assert_true(_errors(c, 20, 20))
    assert_equal(c.window.runs, 1)
    assert_equal(p.runs(), 8)


def test_a_run_overruns_its_predicted_peak_above_a_quarter() raises:
    var peaks = _v(16, 20, 21, 40)
    var overran = List[Bool]()
    overran.append(False)
    overran.append(False)
    overran.append(True)
    overran.append(True)
    for i in range(4):
        var p = _class(_rep(16, 4), 8)
        var c = p.check_and_learn(_pts(_rep(peaks[i], 4)), E, True)
        assert_true(_some32(c.predicted_peak, 16))
        assert_true(Bool(c.overran) and c.overran.value() == overran[i])
        var want = 0
        if overran[i]:
            want = 1
        assert_equal(p.overruns(), want)
    var q = _class(_rep(16, 4), MIN_RUNS - 1)
    var c = q.check_and_learn(_pts(_rep(40, 4)), E, True)
    assert_false(Bool(c.predicted_peak))
    assert_false(Bool(c.overran))
    assert_equal(q.overruns(), 0)


def test_the_overruns_window_drops_the_oldest_after_16() raises:
    var p = _class(_rep(16, 4), 8)
    var c = p.check_and_learn(_pts(_v(60, 0, 0, 0)), E, False)
    assert_false(c.learned)
    assert_true(Bool(c.overran) and c.overran.value())
    assert_equal(p.overruns(), 1)
    for i in range(1, CHECK_RUNS):
        var d = p.check_and_learn(_pts(_rep(16, 4)), E, False)
        assert_false(d.learned)
        assert_true(Bool(d.overran) and not d.overran.value())
        assert_equal(p.window().runs, i + 1)
        assert_equal(p.overruns(), 1)
    _ = p.check_and_learn(_pts(_rep(16, 4)), E, False)
    assert_equal(p.window().runs, CHECK_RUNS)
    assert_equal(p.overruns(), 0)


def test_tail_runs_counts_the_runs_past_128_seconds() raises:
    var p = _class(_rep(16, 128), 2)
    assert_equal(p.tail_runs(), 0)
    _learn(p, _rep(16, 129), 3)
    assert_equal(p.tail_runs(), 3)
    assert_equal(p.runs(), 5)


def main() raises:
    test_the_first_run_is_learned_and_not_scored()
    test_an_empty_series_changes_nothing()
    test_a_run_is_scored_from_eight_kept_runs()
    test_a_busier_run_is_scored_by_second()
    test_a_slot_predicts_its_mean_from_four_runs()
    test_tail_seconds_are_scored_against_the_tail()
    test_a_run_longer_than_the_class_scores_its_new_slots_against_the_level()
    test_a_run_checked_against_weightless_runs_is_scored_against_zero()
    test_the_profile_keeps_the_last_64_runs()
    test_the_window_keeps_the_last_16_scores()
    test_a_phased_class_becomes_shaped_after_24_runs()
    test_a_class_of_one_slot_stays_flat()
    test_a_constant_class_stays_flat()
    test_shaped_needs_each_of_its_four_conditions()
    test_the_fit_is_per_mille_of_flat()
    test_an_unclean_run_may_only_raise_the_class()
    test_an_unclean_run_is_not_learned_by_an_empty_profile()
    test_an_unlearned_run_is_still_scored()
    test_a_run_overruns_its_predicted_peak_above_a_quarter()
    test_the_overruns_window_drops_the_oldest_after_16()
    test_tail_runs_counts_the_runs_past_128_seconds()
    print("test_profile_check: PASS")
