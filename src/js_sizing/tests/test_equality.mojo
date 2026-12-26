# =============================================================================
# test_equality.mojo: two learned values are equal only when every part of them
# is, and two that differ in any one part are not: the window of a class's
# checks, a curve, a profile with its kept runs and scores, a check's outcome,
# the tail spans, and the held-out windows. Also the ends the formulas of these
# types run to: a ratio past the largest 32-bit figure, a spread over a series
# not in order, a slot past the last, and a day written out.
#
# Tests of the Mojo port with no Rust test of their own: Rust derives `PartialEq`
# for these types, and the stored forms the Rust tests round-trip compare them.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CPU_UNIT,
    Clamp,
    Checked,
    Curve,
    Day,
    GIB,
    HALF_LIFE_MS,
    HeldOut,
    HeldOutWindow,
    HeldRun,
    MEMORY_SLOTS,
    MEMORY_UNIT,
    MemoryCurve,
    Profile,
    RunSeries,
    SeriesWindow,
    TailSpans,
    ratio,
    spread_within,
)

comptime E: UInt64 = 10 * HALF_LIFE_MS


def _pts(secs: Int, value: UInt32, late: UInt32) -> RunSeries:
    """A series of `secs` one-second points holding `value`, the last holding
    `late`."""
    var points = List[UInt32]()
    for i in range(secs):
        if i + 1 == secs:
            points.append(late)
        else:
            points.append(value)
    return RunSeries(1, points^, UInt64(secs) * 1000000)


def _profile(unit_cpu: Bool, runs: Int, secs: Int, late: UInt32) -> Profile:
    """A profile that learned `runs` runs of `secs` seconds ending at `E`."""
    var p = Profile(CPU_UNIT) if unit_cpu else Profile(MEMORY_UNIT)
    for _ in range(runs):
        _ = p.check_and_learn(_pts(secs, 40, late), E, True)
    return p^


def test_a_window_of_run_flags_is_equal_only_to_the_same_flags() raises:
    var a = SeriesWindow()
    var b = SeriesWindow()
    for i in range(4):
        a.push(i % 2 == 0)
        b.push(i % 2 == 0)
    assert_true(a == b)
    b.push(True)
    assert_true(a != b)
    var c = SeriesWindow()
    for i in range(4):
        c.push(i % 2 == 1)
    assert_true(a != c)


def test_a_curve_is_equal_only_to_the_same_bookings_and_reaches() raises:
    var a = List[UInt64]()
    var r = List[Int]()
    for i in range(3):
        a.append(UInt64(i))
        r.append(i)
    var base = Curve(a.copy(), r.copy())
    assert_true(base == Curve(a.copy(), r.copy()))
    var shorter = List[UInt64]()
    shorter.append(0)
    assert_true(base != Curve(shorter^, r.copy()))
    var booked = a.copy()
    booked[1] += 1
    assert_true(base != Curve(booked^, r.copy()))
    var reached = r.copy()
    reached[2] += 1
    assert_true(base != Curve(a.copy(), reached^))
    var learned = Curve.of(_profile(True, 20, 30, 40), 1000, _clamp(), E)
    var more = Curve.of(_profile(True, 24, 30, 40), 1000, _clamp(), E)
    assert_true(learned != more)


def _clamp() -> Clamp:
    return Clamp(250, 64000)


def test_a_held_out_window_is_equal_only_to_the_same_runs() raises:
    var a = HeldOutWindow()
    var b = HeldOutWindow()
    a.push(True, True)
    b.push(True, True)
    assert_true(a == b)
    b.push(True, True)
    assert_true(a != b)
    var held = HeldOutWindow()
    held.push(False, True)
    assert_true(a != held)
    var under = HeldOutWindow()
    under.push(True, False)
    assert_true(a != under)


def test_the_spread_is_read_over_peaks_in_any_order() raises:
    var peaks = List[UInt32]()
    peaks.append(300)
    peaks.append(100)
    peaks.append(200)
    assert_true(spread_within(peaks))
    var wide = List[UInt32]()
    wide.append(900)
    wide.append(100)
    wide.append(100)
    assert_false(spread_within(wide))


def test_a_memory_class_check_is_equal_only_to_the_same_misses() raises:
    var a = HeldOut()
    var b = HeldOut()
    a.push(False)
    b.push(False)
    assert_true(a == b)
    b.push(False)
    assert_true(a != b)
    var hit = HeldOut()
    hit.push(True)
    assert_true(a != hit)


def test_a_check_outcome_differs_in_each_optional_field() raises:
    var p = _profile(True, 12, 30, 40)
    var first = p.check_and_learn(_pts(30, 40, 40), E, True)
    var same = first.copy()
    assert_true(first == same)
    var level = first.copy()
    level.predicted_level = None if Bool(first.predicted_level) else Optional[UInt32](1)
    assert_true(first != level)
    var curve = first.copy()
    curve.curve_error = None if Bool(first.curve_error) else Optional[UInt64](1)
    assert_true(first != curve)
    var overran = first.copy()
    overran.overran = None if Bool(first.overran) else Optional[Bool](True)
    assert_true(first != overran)
    var peak = first.copy()
    peak.predicted_peak = None if Bool(first.predicted_peak) else Optional[UInt32](1)
    assert_true(first != peak)
    var flat = first.copy()
    flat.flat_error = None if Bool(first.flat_error) else Optional[UInt64](1)
    assert_true(first != flat)


def test_a_profile_is_equal_only_to_the_same_unit_runs_and_scores() raises:
    var base = _profile(False, 12, 140, 60)
    assert_true(base == base.copy())
    assert_true(base != _profile(True, 12, 140, 60))
    assert_true(base != _profile(False, 11, 140, 60))
    var late = _profile(False, 12, 140, 61)
    assert_true(base != late)
    var shorter = base.copy()
    _ = shorter.scores.pop()
    assert_true(base != shorter)
    var slot = base.copy()
    slot.kept[3].slots[0] += 1
    assert_true(base != slot)
    var slots = base.copy()
    _ = slots.kept[3].slots.pop()
    assert_true(base != slots)
    var curve = base.copy()
    curve.scores[2].curve += 1
    assert_true(base != curve)
    var flat = base.copy()
    flat.scores[2].flat += 1
    assert_true(base != flat)
    var overran = base.copy()
    overran.scores[2].overran = not overran.scores[2].overran
    assert_true(base != overran)


def test_a_ratio_past_the_largest_32_bit_figure_is_that_figure() raises:
    var found = ratio(UInt128(1) << 100, 1)
    assert_true(Bool(found) and found.value() == UInt32(4294967295))
    assert_false(Bool(ratio(5, 0)))


def test_a_day_is_written_as_its_number() raises:
    assert_equal(String(Day(42)), "42")


def _runs(*ends: UInt64) -> TailSpans:
    var spans = TailSpans()
    for i in range(len(ends)):
        var points = List[UInt32]()
        for _ in range(160):
            points.append(UInt32(50 + i))
        spans.learn(RunSeries(1, points^, 160000000), ends[i])
    return spans^


def test_tail_spans_are_equal_only_to_the_same_runs_and_spans() raises:
    var base = _runs(E, E + 1000)
    assert_true(base == _runs(E, E + 1000))
    assert_true(base != _runs(E))
    assert_true(base != _runs(E, E + 2000))
    var other = _runs(E, E + 1000)
    other.runs[1].spans[0] += 1
    assert_true(base != other)
    var cut = _runs(E, E + 1000)
    _ = cut.runs[1].spans.pop()
    assert_true(base != cut)


def _curve() -> MemoryCurve:
    var found = MemoryCurve.from_first_run(_profile(False, 24, 140, 60), TailSpans(), 4 * GIB, E)
    return found.take()


def test_a_memory_curve_is_equal_only_to_the_same_figures() raises:
    var base = _curve()
    assert_true(base == _curve())
    assert_equal(base.booking(MEMORY_SLOTS + 3), base.booking(MEMORY_SLOTS - 1))
    var flat = _curve()
    flat._flat_bytes += 1
    assert_true(base != flat)
    var cut = _curve()
    _ = cut._booking.pop()
    assert_true(base != cut)
    var booked = _curve()
    booked._booking[0] += 1
    assert_true(base != booked)
    var reach = _curve()
    reach._reach[0] += 1
    assert_true(base != reach)
    var top = _curve()
    top._top[0] += 1
    assert_true(base != top)
    var remaining = _curve()
    remaining._remaining[0] += 1
    assert_true(base != remaining)
    var slot_reach = _curve()
    slot_reach._slot_reach[0] += 1
    assert_true(base != slot_reach)
    var weight = _curve()
    weight._runs[0].weight += 1
    assert_true(base != weight)
    var held = _curve()
    held._runs[0].held[0] += 1
    assert_true(base != held)
    var shorter = _curve()
    _ = shorter._runs[0].held.pop()
    assert_true(base != shorter)
    var fewer = _curve()
    _ = fewer._runs.pop()
    assert_true(base != fewer)


def main() raises:
    test_a_window_of_run_flags_is_equal_only_to_the_same_flags()
    test_a_curve_is_equal_only_to_the_same_bookings_and_reaches()
    test_a_held_out_window_is_equal_only_to_the_same_runs()
    test_the_spread_is_read_over_peaks_in_any_order()
    test_a_memory_class_check_is_equal_only_to_the_same_misses()
    test_a_check_outcome_differs_in_each_optional_field()
    test_a_profile_is_equal_only_to_the_same_unit_runs_and_scores()
    test_a_ratio_past_the_largest_32_bit_figure_is_that_figure()
    test_a_day_is_written_as_its_number()
    test_tail_spans_are_equal_only_to_the_same_runs_and_spans()
    test_a_memory_curve_is_equal_only_to_the_same_figures()
    print("test_equality: PASS")
