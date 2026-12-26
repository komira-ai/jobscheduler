# =============================================================================
# test_curve.mojo: the booked curve of a class: the slot an age falls in, the
# four checks, what each slot books and what a running job is still charged
# ahead of it.
#
# The ported tests of crates/js-sizing/src/tests/curve.rs:
# an_age_falls_in_its_two_second_slot,
# the_series_window_keeps_the_last_16_runs,
# a_class_that_meets_every_bound_passes_the_checks,
# check_one_needs_sixteen_scored_runs, check_two_is_the_fit_at_800_per_mille,
# check_three_allows_three_overruns, check_four_needs_twelve_usable_series,
# a_class_passes_only_when_all_four_checks_hold,
# a_slot_books_its_mean_from_one_run,
# a_slot_books_the_mean_of_its_runs_not_their_percentile,
# the_tail_books_its_mean_from_one_run, a_class_with_one_clean_run_books_a_curve,
# adding_runs_changes_the_slots, an_overrunning_class_keeps_its_curve,
# a_slot_past_the_tail_reads_the_tail, every_slot_is_held_to_the_clamp,
# sixteenths_round_up_to_millicores, the_peak_is_the_largest_booking,
# a_running_job_is_charged_what_the_runs_still_running_used,
# the_charge_is_the_booking_of_the_slot,
# a_job_past_the_recorded_runs_is_charged_flat,
# a_job_past_128_seconds_is_charged_the_tail,
# a_slot_ahead_past_the_start_slots_is_the_tail,
# a_level_books_its_flat_number_at_every_slot_and_reaches_what_the_runs_reached,
# a_running_job_of_a_level_is_charged_its_flat_number_where_its_runs_reached,
# a_job_of_a_level_past_the_recorded_runs_is_charged_the_flat_it_is_given and
# a_job_of_a_level_in_the_tail_is_charged_the_flat_number.
#
# `Checks.pass` of the Rust tests is `Checks.pass_all` here (`pass` is a
# keyword of Mojo).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CHECK_RUNS,
    CPU_UNIT,
    CURVE_SLOTS,
    Checks,
    Clamp,
    Curve,
    HALF_LIFE_MS,
    Profile,
    RunSeries,
    SeriesWindow,
    TAIL_SLOT,
    age_slot,
)

comptime E: UInt64 = 10 * HALF_LIFE_MS
comptime WIDE = Clamp(0, 100000)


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


def _series(usable: Int) -> SeriesWindow:
    """A window of 16 runs of which `usable` were usable."""
    var w = SeriesWindow()
    for i in range(CHECK_RUNS):
        w.push(i < usable)
    return w^


def _scored(fits: Int, spikes: Int) -> Profile:
    """A class of 8 runs that each used 0 for 2 s then 180 for 2 s, then `fits`
    scored runs whose error is 800 per mille of flat's and `spikes` scored runs
    that overran its predicted peak of 180. The scored runs are not learned:
    their mean is not above the level."""
    var p = _class(_v(0, 0, 180, 180), 8)
    for _ in range(fits):
        _ = p.check_and_learn(_pts(_v(40, 40, 140, 140)), E, False)
    var spike = _v(0, 0, 226, 226, 0, 0, 0, 0, 0, 0, 0, 0)
    for _ in range(spikes):
        _ = p.check_and_learn(_pts(spike), E, False)
    return p^


def _checks(scored: Bool, shaped: Bool, calibrated: Bool, usable: Bool) -> Checks:
    return Checks(scored, shaped, calibrated, usable)


def test_an_age_falls_in_its_two_second_slot() raises:
    assert_equal(age_slot(0), 0)
    assert_equal(age_slot(1999), 0)
    assert_equal(age_slot(2000), 1)
    assert_equal(age_slot(127999), 63)
    assert_equal(age_slot(128000), TAIL_SLOT)
    assert_equal(age_slot(18446744073709551615), TAIL_SLOT)
    assert_equal(TAIL_SLOT, 64)
    assert_equal(CURVE_SLOTS, 65)


def test_the_series_window_keeps_the_last_16_runs() raises:
    var w = SeriesWindow()
    assert_equal(w.runs(), 0)
    assert_equal(w.usable(), 0)
    w.push(True)
    for _ in range(1, CHECK_RUNS):
        w.push(False)
    assert_equal(w.runs(), CHECK_RUNS)
    assert_equal(w.usable(), 1)
    w.push(False)
    assert_equal(w.runs(), CHECK_RUNS)
    assert_equal(w.usable(), 0)
    w.push(True)
    assert_equal(w.runs(), CHECK_RUNS)
    assert_equal(w.usable(), 1)


def test_a_class_that_meets_every_bound_passes_the_checks() raises:
    var p = _scored(13, 3)
    assert_equal(p.overruns(), 3)
    var c = Checks.of(p, _series(12))
    assert_true(c == _checks(True, True, True, True))
    assert_true(c.pass_all())


def test_check_one_needs_sixteen_scored_runs() raises:
    assert_true(Checks.of(_scored(16, 0), _series(16)).scored)
    var c = Checks.of(_scored(15, 0), _series(16))
    assert_false(c.scored)
    assert_false(c.pass_all())


def _fit(d: UInt32) -> Profile:
    var c = _class(_v(0, 0, 180, 180), 8)
    for i in range(CHECK_RUNS):
        var at = UInt32(40)
        if i == 0:
            at = d
        _ = c.check_and_learn(_pts(_v(at, at, 180 - at, 180 - at)), E, False)
    return c^


def test_check_two_is_the_fit_at_800_per_mille() raises:
    assert_equal(_fit(40).window().fit_permille().value(), 800)
    assert_true(Checks.of(_fit(40), _series(16)).shaped)
    assert_true(Checks.of(_fit(39), _series(16)).shaped)
    var over = _fit(41)
    assert_equal(over.window().fit_permille().value(), 802)
    var c = Checks.of(over, _series(16))
    assert_false(c.shaped)
    assert_true(c.scored and c.calibrated and c.usable)
    assert_false(c.pass_all())


def test_check_three_allows_three_overruns() raises:
    assert_true(Checks.of(_scored(13, 3), _series(16)).calibrated)
    var c = Checks.of(_scored(12, 4), _series(16))
    assert_false(c.calibrated)
    assert_false(c.pass_all())


def test_check_four_needs_twelve_usable_series() raises:
    var p = _scored(16, 0)
    assert_true(Checks.of(p, _series(12)).usable)
    var c = Checks.of(p, _series(11))
    assert_false(c.usable)
    assert_false(c.pass_all())
    assert_false(Checks.of(p, SeriesWindow()).usable)


def test_a_class_passes_only_when_all_four_checks_hold() raises:
    assert_true(_checks(True, True, True, True).pass_all())
    assert_false(_checks(False, True, True, True).pass_all())
    assert_false(_checks(True, False, True, True).pass_all())
    assert_false(_checks(True, True, False, True).pass_all())
    assert_false(_checks(True, True, True, False).pass_all())


def _two_cores(long: Int) -> Profile:
    """A class of runs of 2 cores: `long` runs of 6 s and the rest of 8 of 4 s.
    Slots 0 and 1 are reached by 8 runs, slot 2 by `long`."""
    var p = _class(_rep(32, 4), 8 - long)
    _learn(p, _rep(32, 6), long)
    return p^


def test_a_slot_books_its_mean_from_one_run() raises:
    var one = Curve.of(_two_cores(1), 1500, WIDE, E)
    assert_equal(one.booking(0), 2000)
    assert_equal(one.booking(1), 2000)
    assert_equal(one.booking(2), 2000)
    assert_equal(one.reach(0), 8)
    assert_equal(one.reach(2), 1)
    assert_equal(one.reach(3), 0)
    assert_equal(one.booking(3), 1500)
    assert_equal(one.booking(TAIL_SLOT), 1500)
    assert_equal(one.reach(TAIL_SLOT), 0)


def test_a_slot_books_the_mean_of_its_runs_not_their_percentile() raises:
    var p = _class(_v(16, 16), 8)
    _learn(p, _v(160, 160), 1)
    assert_equal(p.runs(), 9)
    assert_equal(p.overruns(), 1)
    assert_equal(p.slot_p90(0, E).value(), 160)
    var c = Curve.of(p, 1500, WIDE, E)
    assert_equal(c.booking(0), 2000)


def _tail(long: Int, exact: Int) -> Curve:
    var p = _class(_rep(32, 128), exact)
    _learn(p, _rep(32, 130), long)
    return Curve.of(p, 1500, WIDE, E)


def test_the_tail_books_its_mean_from_one_run() raises:
    var one = _tail(1, 7)
    assert_equal(one.booking(TAIL_SLOT), 2000)
    assert_equal(one.reach(TAIL_SLOT), 1)
    var none = _tail(0, 8)
    assert_equal(none.booking(TAIL_SLOT), 1500)
    assert_equal(none.reach(TAIL_SLOT), 0)
    assert_equal(one.booking(63), 2000)
    assert_equal(one.reach(63), 8)


def _burst(at: Int, length: Int) -> List[UInt32]:
    """A run of `length` seconds at 0.5 cores but for a burst of 6 cores in the
    four seconds from second `at`."""
    var points = _rep(8, length)
    for i in range(at, at + 4):
        points[i] = 96
    return points^


def test_a_class_with_one_clean_run_books_a_curve() raises:
    var c = Curve.of(_class(_burst(20, 60), 1), 1500, WIDE, E)
    var slots = _v(0, 9, 10, 11, 12, 29, 30, 64)
    var want = List[UInt64]()
    for v in [500, 500, 6000, 6000, 500, 500, 1500, 1500]:
        want.append(UInt64(v))
    for i in range(len(slots)):
        assert_equal(c.booking(Int(slots[i])), want[i])
    assert_equal(c.peak(), 6000)


def test_adding_runs_changes_the_slots() raises:
    var p = _class(_burst(20, 60), 1)
    var before = Curve.of(p, 1500, WIDE, E)
    _learn(p, _burst(36, 80), 1)
    var after = Curve.of(p, 1500, WIDE, E)
    assert_equal(before.booking(10), 6000)
    assert_equal(before.booking(12), 500)
    assert_equal(before.booking(18), 500)
    assert_equal(before.booking(35), 1500)
    assert_equal(after.booking(10), 3250)
    assert_equal(after.booking(12), 500)
    assert_equal(after.booking(18), 3250)
    assert_equal(after.booking(35), 500)
    assert_equal(after.reach(10), 2)
    assert_equal(after.reach(35), 1)


def test_an_overrunning_class_keeps_its_curve() raises:
    var p = _scored(11, 5)
    assert_false(Checks.of(p, _series(16)).calibrated)
    var c = Curve.of(p, 1500, WIDE, E)
    assert_equal(c.booking(0), 0)
    assert_equal(c.booking(1), 11250)
    assert_equal(c.booking(2), 1500)
    assert_true(Curve.of(_scored(13, 3), 1500, WIDE, E) == c)


def test_a_slot_past_the_tail_reads_the_tail() raises:
    var p = _class(_rep(32, 128), 4)
    _learn(p, _rep(32, 130), 4)
    var c = Curve.of(p, 1500, WIDE, E)
    assert_equal(c.booking(TAIL_SLOT + 1), c.booking(TAIL_SLOT))
    assert_equal(c.booking(9223372036854775807), 2000)
    assert_equal(c.reach(TAIL_SLOT + 1), 4)
    assert_equal(c.reach(9223372036854775807), 4)


def test_every_slot_is_held_to_the_clamp() raises:
    var p = _two_cores(4)
    var c = Curve.of(p, 5000, Clamp(250, 1800), E)
    assert_equal(c.booking(0), 1800)
    assert_equal(c.booking(2), 1800)
    assert_equal(c.booking(3), 1800)
    assert_equal(c.booking(TAIL_SLOT), 1800)
    var d = Curve.of(p, 100, Clamp(2500, 9000), E)
    assert_equal(d.booking(0), 2500)
    assert_equal(d.booking(3), 2500)
    assert_equal(Curve.of(p, 100, Clamp(2000, 2000), E).booking(0), 2000)
    assert_equal(Curve.of(p, 100, Clamp(250, 2000), E).booking(0), 2000)
    assert_equal(Curve.of(p, 100, Clamp(250, 1999), E).booking(0), 1999)
    assert_equal(Curve.of(p, 100, Clamp(2001, 9000), E).booking(0), 2001)
    assert_equal(Curve.of(p, 100, Clamp(2000, 9000), E).booking(0), 2000)


def test_sixteenths_round_up_to_millicores() raises:
    var sixteenths = _v(1, 2, 3, 16, 17)
    var millis = List[UInt64]()
    for m in [63, 125, 188, 1000, 1063]:
        millis.append(UInt64(m))
    for i in range(len(sixteenths)):
        var c = Curve.of(_class(_rep(sixteenths[i], 4), 4), 0, WIDE, E)
        assert_equal(c.booking(0), millis[i])


def test_the_peak_is_the_largest_booking() raises:
    var p = _class(_v(16, 16, 48, 48), 8)
    assert_equal(Curve.of(p, 100, WIDE, E).peak(), 3000)
    var quiet = _class(_rep(16, 4), 4)
    assert_equal(Curve.of(quiet, 4000, WIDE, E).peak(), 4000)
    var burst = _cat(_rep(16, 128), _rep(160, 2))
    var c = Curve.of(_class(burst, 4), 100, WIDE, E)
    assert_equal(c.booking(0), 1000)
    assert_equal(c.booking(TAIL_SLOT), 10000)
    assert_equal(c.peak(), 10000)


def test_a_running_job_is_charged_what_the_runs_still_running_used() raises:
    var p = _class(_rep(32, 40), 4)
    _learn(p, _rep(32, 80), 4)
    var c = Curve.of(p, 1500, WIDE, E)
    assert_equal(c.charge(0, 0, 777), 2000)
    assert_equal(c.charge(0, 19, 777), 2000)
    assert_equal(c.charge(0, 20, 777), 2000)
    assert_equal(c.charge(0, 39, 777), 2000)
    assert_equal(c.charge(0, 40, 777), 0)
    assert_equal(c.charge(0, 45, 777), 0)
    var all = Curve.of(_class(_rep(32, 40), 8), 1500, WIDE, E)
    assert_equal(all.charge(0, 19, 777), 2000)
    assert_equal(all.charge(0, 20, 777), 0)
    assert_equal(all.charge(0, TAIL_SLOT, 777), 0)


def test_the_charge_is_the_booking_of_the_slot() raises:
    var p = _class(_rep(1, 4), 3)
    _learn(p, _rep(1, 6), 5)
    var c = Curve.of(p, 1500, WIDE, E)
    assert_equal(c.booking(2), 63)
    assert_equal(c.charge(0, 2, 777), 63)
    assert_equal(c.charge(0, 1, 777), 63)


def test_a_job_past_the_recorded_runs_is_charged_flat() raises:
    var gone = Curve.of(_two_cores(3), 1500, WIDE, E)
    var ks = List[Int]()
    ks.append(0)
    ks.append(1)
    ks.append(5)
    ks.append(TAIL_SLOT)
    ks.append(TAIL_SLOT + 7)
    for i in range(len(ks)):
        assert_equal(gone.charge(6000, ks[i], 777), 777)
    var three = Curve.of(_two_cores(3), 1500, WIDE, E)
    assert_equal(three.reach(2), 3)
    assert_equal(three.charge(4000, 0, 777), 2000)
    assert_equal(three.charge(4000, 1, 777), 0)
    assert_equal(three.charge(4000, TAIL_SLOT, 777), 0)
    var four = Curve.of(_two_cores(4), 1500, WIDE, E)
    assert_equal(four.charge(4000, 0, 777), 2000)
    assert_equal(four.charge(4000, 1, 777), 0)
    assert_equal(four.charge(4000, TAIL_SLOT, 777), 0)
    assert_equal(four.charge(3999, 0, 777), 2000)
    assert_equal(four.charge(3999, 1, 777), 2000)
    assert_equal(four.charge(8000, 0, 777), 777)


def test_a_job_past_128_seconds_is_charged_the_tail() raises:
    var p = _class(_rep(32, 128), 4)
    _learn(p, _rep(32, 130), 4)
    var c = Curve.of(p, 1500, WIDE, E)
    var ages = List[UInt64]()
    ages.append(128000)
    ages.append(500000)
    var ks = List[Int]()
    ks.append(0)
    ks.append(1)
    ks.append(40)
    ks.append(TAIL_SLOT)
    ks.append(TAIL_SLOT + 3)
    for a in range(len(ages)):
        for i in range(len(ks)):
            assert_equal(c.charge(ages[a], ks[i], 777), 2000)
    var thin = Curve.of(_class(_rep(32, 130), 1), 1500, WIDE, E)
    assert_equal(thin.charge(200000, 0, 777), 2000)
    var short = Curve.of(_class(_rep(32, 100), 1), 1500, WIDE, E)
    assert_equal(short.charge(200000, 0, 777), 1500)


def test_a_slot_ahead_past_the_start_slots_is_the_tail() raises:
    var p = _class(_rep(32, 128), 4)
    _learn(p, _rep(32, 130), 4)
    var c = Curve.of(p, 1500, WIDE, E)
    assert_equal(c.charge(0, 63, 777), 2000)
    assert_equal(c.charge(2000, 62, 777), 2000)
    assert_equal(c.charge(2000, 63, 777), 2000)
    assert_equal(c.charge(126000, 0, 777), 2000)
    assert_equal(c.charge(126000, 1, 777), 2000)
    assert_equal(c.charge(0, TAIL_SLOT, 777), 2000)
    assert_equal(c.charge(0, TAIL_SLOT + 5, 777), 2000)
    assert_equal(c.charge(2000, 9223372036854775807, 777), 2000)


def _lasting(long: Int) -> Profile:
    """A class of 4 runs of 40 s, 4 of 80 s and `long` of 130 s, all clean."""
    var p = _class(_rep(32, 40), 4)
    _learn(p, _rep(32, 80), 4)
    _learn(p, _rep(32, 130), long)
    return p^


def test_a_level_books_its_flat_number_at_every_slot_and_reaches_what_the_runs_reached() raises:
    var p = _lasting(4)
    var c = Curve.level(p, 1000)
    for s in range(CURVE_SLOTS):
        assert_equal(c.booking(s), 1000)
    assert_equal(c.booking(9223372036854775807), 1000)
    assert_equal(c.peak(), 1000)
    for s in range(TAIL_SLOT):
        assert_equal(c.reach(s), p.slot_runs(s))
    assert_equal(c.reach(TAIL_SLOT), p.tail_runs())
    assert_equal(c.reach(0), 12)
    assert_equal(c.reach(19), 12)
    assert_equal(c.reach(20), 8)
    assert_equal(c.reach(39), 8)
    assert_equal(c.reach(40), 4)
    assert_equal(c.reach(63), 4)
    assert_equal(c.reach(TAIL_SLOT), 4)
    assert_equal(c.reach(TAIL_SLOT + 9), 4)


def test_a_running_job_of_a_level_is_charged_its_flat_number_where_its_runs_reached() raises:
    var c = Curve.level(_lasting(4), 1000)
    var ks = List[Int]()
    ks.append(0)
    ks.append(19)
    ks.append(20)
    ks.append(39)
    ks.append(40)
    ks.append(63)
    ks.append(TAIL_SLOT)
    ks.append(TAIL_SLOT + 5)
    for i in range(len(ks)):
        assert_equal(c.charge(0, ks[i], 555), 1000)
        assert_equal(c.charge(40000, ks[i], 555), 1000)


def test_a_job_of_a_level_past_the_recorded_runs_is_charged_the_flat_it_is_given() raises:
    var gone = Curve.level(_lasting(0), 1000)
    var c = Curve.level(_lasting(3), 1000)
    var ks = List[Int]()
    ks.append(0)
    ks.append(1)
    ks.append(24)
    ks.append(TAIL_SLOT)
    ks.append(TAIL_SLOT + 3)
    for i in range(len(ks)):
        assert_equal(gone.charge(80000, ks[i], 555), 555)
        assert_equal(c.charge(80000, ks[i], 555), 1000)
    assert_equal(c.charge(78000, 0, 555), 1000)
    assert_equal(c.charge(78000, 1, 555), 1000)
    var empty = Curve.level(Profile(CPU_UNIT), 1000)
    assert_equal(empty.reach(0), 0)
    assert_equal(empty.reach(TAIL_SLOT), 0)
    assert_equal(empty.booking(0), 1000)
    assert_equal(empty.charge(0, 0, 555), 555)
    assert_equal(empty.charge(0, 7, 555), 555)
    assert_equal(empty.charge(0, TAIL_SLOT, 555), 555)


def test_a_job_of_a_level_in_the_tail_is_charged_the_flat_number() raises:
    var c = Curve.level(_lasting(4), 1000)
    var ages = List[UInt64]()
    ages.append(128000)
    ages.append(500000)
    var ks = List[Int]()
    ks.append(0)
    ks.append(1)
    ks.append(40)
    ks.append(TAIL_SLOT)
    ks.append(TAIL_SLOT + 3)
    for a in range(len(ages)):
        for i in range(len(ks)):
            assert_equal(c.charge(ages[a], ks[i], 555), 1000)


def main() raises:
    test_an_age_falls_in_its_two_second_slot()
    test_the_series_window_keeps_the_last_16_runs()
    test_a_class_that_meets_every_bound_passes_the_checks()
    test_check_one_needs_sixteen_scored_runs()
    test_check_two_is_the_fit_at_800_per_mille()
    test_check_three_allows_three_overruns()
    test_check_four_needs_twelve_usable_series()
    test_a_class_passes_only_when_all_four_checks_hold()
    test_a_slot_books_its_mean_from_one_run()
    test_a_slot_books_the_mean_of_its_runs_not_their_percentile()
    test_the_tail_books_its_mean_from_one_run()
    test_a_class_with_one_clean_run_books_a_curve()
    test_adding_runs_changes_the_slots()
    test_an_overrunning_class_keeps_its_curve()
    test_a_slot_past_the_tail_reads_the_tail()
    test_every_slot_is_held_to_the_clamp()
    test_sixteenths_round_up_to_millicores()
    test_the_peak_is_the_largest_booking()
    test_a_running_job_is_charged_what_the_runs_still_running_used()
    test_the_charge_is_the_booking_of_the_slot()
    test_a_job_past_the_recorded_runs_is_charged_flat()
    test_a_job_past_128_seconds_is_charged_the_tail()
    test_a_slot_ahead_past_the_start_slots_is_the_tail()
    test_a_level_books_its_flat_number_at_every_slot_and_reaches_what_the_runs_reached()
    test_a_running_job_of_a_level_is_charged_its_flat_number_where_its_runs_reached()
    test_a_job_of_a_level_past_the_recorded_runs_is_charged_the_flat_it_is_given()
    test_a_job_of_a_level_in_the_tail_is_charged_the_flat_number()
    print("test_curve: PASS")
