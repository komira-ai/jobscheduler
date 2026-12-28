# =============================================================================
# test_memory_remaining.mojo: the remaining maximum of a memory curve and the six
# memory checks of a class.
#
# The ported tests of crates/js-sizing/src/tests/memory_remaining.rs:
# a_job_past_its_peak_is_charged_less_than_flat,
# a_slot_one_to_three_runs_reached_is_charged_their_own_value_at_most_flat,
# a_few_heavy_runs_past_128_s_charge_flat_once_the_short_runs_are_outlived,
# present_is_the_booking_the_runs_own_value_or_flat,
# a_late_peak_of_more_than_one_run_in_ten_is_charged_from_the_start,
# a_run_misses_when_it_holds_more_than_the_remaining_maximum_charged,
# a_run_that_outlives_the_class_misses_only_if_it_then_rose_above_its_charge,
# a_run_past_128_s_is_walked_to_the_tail_slot,
# the_profile_reads_its_largest_slot_tail_and_run_peaks,
# the_held_out_window_keeps_the_last_sixteen_runs,
# the_spread_is_within_twice_the_median_and_no_more,
# each_memory_check_fails_alone_at_its_boundary and
# fifteen_scored_runs_are_too_little_history_and_sixteen_are_enough.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    GIB,
    HALF_LIFE_MS,
    HeldOutWindow,
    MEMORY_UNIT,
    MIB,
    MemoryChecks,
    MemoryCurve,
    Profile,
    RunSeries,
    SeriesWindow,
    TAIL_SLOT,
    TailSpans,
    spread_within,
)

# When the runs of these tests end, and when every profile is read: each run
# weighs the same.
comptime E: UInt64 = 10 * HALF_LIFE_MS


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _empty() -> List[UInt32]:
    return List[UInt32]()


def _series(*parts: Int) -> List[UInt32]:
    """The seconds as the parts `seconds, MiB` in order, flattened."""
    var out = List[UInt32]()
    var i = 0
    while i + 1 < len(parts):
        for _ in range(parts[i]):
            out.append(UInt32(parts[i + 1]))
        i += 2
    return out^


def _learn(mut p: Profile, points: List[UInt32], n: Int):
    """`n` clean runs of `points` ending at `E`."""
    for _ in range(n):
        _ = p.check_and_learn(_pts(points), E, True)


def _class(points: List[UInt32], n: Int) -> Profile:
    var p = Profile(MEMORY_UNIT)
    _learn(p, points, n)
    return p^


def _margined(mib: UInt64) -> UInt64:
    """`mib` with the margin of the flat memory booking, in bytes: `1.2 x mib +
    128 MiB`."""
    return (mib + (mib + 4) // 5 + 128) * MIB


def _curve(p: Profile) -> MemoryCurve:
    """The curve of `p` for a class booked flat at 4 GiB."""
    var found = MemoryCurve.of(p, TailSpans(), 4 * GIB, E)
    return found.take()


def _some32(found: Optional[UInt32], value: UInt32) -> Bool:
    return Bool(found) and found.value() == value


def test_a_job_past_its_peak_is_charged_less_than_flat() raises:
    var p = _class(_series(10, 3000, 10, 1000), 24)
    var c = _curve(p)
    assert_equal(c.remaining_max(0), _margined(3000))
    assert_equal(c.age0(), _margined(3000))
    assert_equal(c.remaining_max(12000), _margined(1000))
    assert_equal(c.remaining_max(18000), _margined(1000))
    assert_true(c.age0() < 4 * GIB)


def test_a_slot_one_to_three_runs_reached_is_charged_their_own_value_at_most_flat() raises:
    var base = _series(10, 1000, 10, 3000)
    var long = _series(10, 1000, 10, 3000, 10, 1500)
    var p = _class(base, 24)
    _learn(p, long, 2)
    var c = _curve(p)
    assert_equal(c.reach(0), 26)
    assert_equal(c.reach(12), 2)
    assert_equal(c.reach(TAIL_SLOT + 9), c.reach(TAIL_SLOT))
    assert_equal(c.booking(12), 0)
    assert_equal(c.present(24000), _margined(1500))
    assert_equal(c.remaining_max(24000), _margined(1500))
    assert_equal(c.present(4000), _margined(1000))
    var heavy = _series(10, 1000, 10, 3000, 10, 3500)
    var q = _class(base, 24)
    _learn(q, heavy, 2)
    assert_equal(_curve(q).present(24000), 4 * GIB)
    assert_equal(_curve(q).remaining_max(24000), 4 * GIB)
    assert_equal(_curve(q).remaining_max(0), _margined(3000))


def test_a_few_heavy_runs_past_128_s_charge_flat_once_the_short_runs_are_outlived() raises:
    var short = _series(10, 1000, 10, 3000)
    var long = _series(130, 1000, 10, 8000)
    var p = _class(short, 24)
    _learn(p, long, 2)
    var c = _curve(p)
    assert_equal(c.remaining_max(0), _margined(3000))
    assert_equal(c.remaining_max(4000), _margined(3000))
    assert_equal(c.remaining_max(20000), 4 * GIB)
    assert_equal(c.remaining_max(100000), 4 * GIB)
    assert_equal(c.present(200000), 4 * GIB)


def test_present_is_the_booking_the_runs_own_value_or_flat() raises:
    var base = _series(10, 1000, 10, 3000)
    var long = _series(10, 1000, 10, 3000, 10, 2000)
    var p = _class(base, 24)
    _learn(p, long, 3)
    var c = _curve(p)
    assert_equal(c.present(4000), _margined(1000))
    assert_equal(c.present(24000), _margined(2000))
    assert_equal(c.present(40000), 4 * GIB)


def test_a_late_peak_of_more_than_one_run_in_ten_is_charged_from_the_start() raises:
    var short = _series(20, 1000)
    var long = _series(20, 1000, 20, 3000)
    var p = _class(short, 20)
    _learn(p, long, 4)
    var c = _curve(p)
    assert_equal(c.age0(), _margined(3000))
    for i in range(1, 20):
        assert_true(c.remaining_max(UInt64(i) * 2000) <= c.remaining_max(UInt64(i - 1) * 2000))
    assert_equal(c.remaining_max(38000), _margined(3000))
    assert_equal(c.remaining_max(40000), 4 * GIB)


def test_a_run_misses_when_it_holds_more_than_the_remaining_maximum_charged() raises:
    var base = _series(10, 1000, 10, 3000)
    var c = _curve(_class(base, 24))
    assert_false(c.misses(_pts(base)))
    assert_true(c.misses(_pts(_series(10, 1000, 2, 3800, 8, 3000))))
    assert_false(c.misses(_pts(_empty())))
    var early = _series(10, 3000, 10, 1000)
    var d = _curve(_class(early, 24))
    assert_false(d.misses(_pts(early)))
    assert_true(d.misses(_pts(_series(10, 1000, 10, 2000))))


def test_a_run_that_outlives_the_class_misses_only_if_it_then_rose_above_its_charge() raises:
    var base = _series(10, 1000, 10, 3000)
    var c = _curve(_class(base, 24))
    assert_false(c.misses(_pts(_series(10, 1000, 10, 3000, 4, 3000))))
    assert_true(c.misses(_pts(_series(10, 1000, 10, 3000, 4, 3800))))


def test_a_run_past_128_s_is_walked_to_the_tail_slot() raises:
    var tailed = _series(130, 2000, 10, 8000)
    var p = _class(tailed, 24)
    var found = MemoryCurve.of(p, TailSpans(), 16 * GIB, E)
    var c = found.take()
    assert_false(c.misses(_pts(_series(130, 2000, 10, 9000))))
    assert_true(c.misses(_pts(_series(130, 2000, 10, 10000))))
    var base = _series(10, 1000, 10, 3000)
    var d = _curve(_class(base, 24))
    assert_false(d.misses(_pts(_series(10, 1000, 118, 3000, 12, 3000))))
    assert_true(d.misses(_pts(_series(10, 1000, 118, 3000, 12, 3800))))


def test_the_profile_reads_its_largest_slot_tail_and_run_peaks() raises:
    var a = _series(10, 100, 10, 300)
    var b = _series(130, 50, 10, 700)
    var p = _class(a, 1)
    _learn(p, b, 1)
    assert_true(_some32(p.slot_max(0), 100))
    assert_true(_some32(p.slot_max(5), 300))
    assert_true(_some32(p.slot_max(20), 50))
    assert_false(Bool(p.slot_max(TAIL_SLOT)))
    assert_true(_some32(p.tail_max(), 700))
    var peaks = p.peaks()
    assert_equal(len(peaks), 2)
    assert_equal(peaks[0], 300)
    assert_equal(peaks[1], 700)
    assert_false(Bool(_class(a, 2).tail_max()))
    assert_equal(len(Profile(MEMORY_UNIT).peaks()), 0)


def _window(usable: Int) -> SeriesWindow:
    """A series window with `usable` usable runs of 16."""
    var w = SeriesWindow()
    for i in range(16):
        w.push(i < usable)
    return w^


def _held(misses: Int, over: Int) -> HeldOutWindow:
    """A held-out window with `misses` misses and `over` over-peaks, the rest
    clean, 16 runs."""
    var w = HeldOutWindow()
    for i in range(16):
        w.push(i >= misses, i >= over)
    return w^


def test_the_held_out_window_keeps_the_last_sixteen_runs() raises:
    var w = HeldOutWindow()
    w.push(False, True)
    w.push(True, False)
    assert_equal(w.runs(), 2)
    assert_equal(w.misses(), 1)
    assert_equal(w.over_peaks(), 1)
    for _ in range(15):
        w.push(True, True)
    assert_equal(w.runs(), 16)
    assert_equal(w.misses(), 0)
    assert_equal(w.over_peaks(), 1)
    w.push(True, True)
    assert_equal(w.runs(), 16)
    assert_equal(w.misses(), 0)
    assert_equal(w.over_peaks(), 0)


def _hundreds(count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(100)
    return out^


def test_the_spread_is_within_twice_the_median_and_no_more() raises:
    var peaks = _hundreds(9)
    peaks.append(200)
    assert_true(spread_within(peaks))
    peaks[9] = 201
    assert_false(spread_within(peaks))
    var one = List[UInt32]()
    one.append(7)
    assert_true(spread_within(one))
    assert_false(spread_within(List[UInt32]()))
    var twenty = _hundreds(19)
    twenty.append(9000)
    assert_true(spread_within(twenty))


def test_each_memory_check_fails_alone_at_its_boundary() raises:
    var runs = _series(10, 1000, 10, 3000)
    var p = _class(runs, 24)
    var ok = MemoryChecks.of(p, _window(12), _held(0, 0))
    assert_true(ok.pass_all())
    assert_true(ok.scored and ok.shaped and ok.held_out and ok.exact_peak)
    assert_true(ok.series_whole and ok.spread)

    var miss = MemoryChecks.of(p, _window(12), _held(1, 0))
    assert_true(not miss.held_out and miss.exact_peak and not miss.pass_all())
    var over = MemoryChecks.of(p, _window(12), _held(0, 1))
    assert_true(over.held_out and not over.exact_peak and not over.pass_all())
    var thin = MemoryChecks.of(p, _window(11), _held(0, 0))
    assert_true(not thin.series_whole and thin.held_out and not thin.pass_all())

    var wide = _class(runs, 12)
    _learn(wide, _series(20, 9000), 12)
    var spread = MemoryChecks.of(wide, _window(12), _held(0, 0))
    assert_true(not spread.spread and not spread.pass_all())

    var flat = _class(_series(20, 1000), 24)
    var unshaped = MemoryChecks.of(flat, _window(12), _held(0, 0))
    assert_true(unshaped.scored and not unshaped.shaped and not unshaped.pass_all())


def test_fifteen_scored_runs_are_too_little_history_and_sixteen_are_enough() raises:
    var runs = _series(10, 1000, 10, 3000)
    var few = MemoryChecks.of(_class(runs, 23), _window(12), _held(0, 0))
    assert_true(not few.scored and not few.pass_all())
    var enough = MemoryChecks.of(_class(runs, 24), _window(12), _held(0, 0))
    assert_true(enough.scored and enough.pass_all())


def main() raises:
    test_a_job_past_its_peak_is_charged_less_than_flat()
    test_a_slot_one_to_three_runs_reached_is_charged_their_own_value_at_most_flat()
    test_a_few_heavy_runs_past_128_s_charge_flat_once_the_short_runs_are_outlived()
    test_present_is_the_booking_the_runs_own_value_or_flat()
    test_a_late_peak_of_more_than_one_run_in_ten_is_charged_from_the_start()
    test_a_run_misses_when_it_holds_more_than_the_remaining_maximum_charged()
    test_a_run_that_outlives_the_class_misses_only_if_it_then_rose_above_its_charge()
    test_a_run_past_128_s_is_walked_to_the_tail_slot()
    test_the_profile_reads_its_largest_slot_tail_and_run_peaks()
    test_the_held_out_window_keeps_the_last_sixteen_runs()
    test_the_spread_is_within_twice_the_median_and_no_more()
    test_each_memory_check_fails_alone_at_its_boundary()
    test_fifteen_scored_runs_are_too_little_history_and_sixteen_are_enough()
    print("test_memory_remaining: PASS")
