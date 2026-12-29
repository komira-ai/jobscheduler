# =============================================================================
# test_fit.mojo: the curve fitted from a key's ring.
#
# The port of the tests of crates/js-usage/src/fit.rs:
# p90_is_the_nearest_rank_as_js_sizing_has_it,
# two_runs_give_none_and_three_give_a_curve,
# cores_are_the_p90_and_memory_the_maximum_of_the_runs,
# a_minute_reached_by_exactly_a_quarter_is_kept_and_fewer_is_the_tail,
# a_spike_is_widened_by_two_minutes_and_not_three,
# dilation_at_the_array_ends_clips,
# a_reached_minute_nobody_recorded_holds_the_previous_value,
# a_first_minute_nobody_recorded_starts_empty,
# a_start_no_clean_run_recorded_takes_the_first_clean_value,
# clean_runs_that_never_recorded_their_first_minutes_start_at_the_first_clean_value,
# the_life_is_the_p90_of_the_wall_minutes, a_long_run_gives_at_most_64_points,
# runs_under_node_pressure_do_not_shape_the_cores,
# memory_needs_three_runs_of_any_kind_and_cores_three_clean_ones,
# the_memory_of_a_fit_without_cores_is_the_memory_of_one_with_them and
# a_run_under_node_pressure_still_counts_for_memory_and_life.
#
# Catches: a P90 that is a floor; a curve from two runs; the cores taking the
# maximum or the median, and the memory the P90; the tail threshold `<` for `<=`;
# dilation of one or three minutes or reading past the ends; a reached minute
# nobody recorded taken as 0; a start taken as 0 or from the last clean value; a
# life that is a mean; a run longer than the buckets cut off; runs under node
# pressure shaping the cores or counting for the clean ones the cores need.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types.sched.usage import MinutePoint
from js_usage import BUCKETS, Fit, Ring, RunMinute, RunSeries, fit, p90
from js_usage.testkit import series

comptime Minutes = List[Tuple[UInt32, UInt64]]


def _m(*values: Int) -> Minutes:
    """The (cores, working set) pairs of `values`, two numbers to a pair."""
    var out = Minutes()
    var i = 0
    while i < len(values):
        out.append((UInt32(values[i]), UInt64(values[i + 1])))
        i += 2
    return out^


def _flat(cores: Int, ws: Int, n: Int) -> Minutes:
    """`n` minutes of the same cores and working set."""
    var out = Minutes()
    for _ in range(n):
        out.append((UInt32(cores), UInt64(ws)))
    return out^


def _pressured(minutes: Minutes) -> RunSeries:
    var s = series(minutes)
    s.flags = RunSeries.NODE_PRESSURE
    return s^


def _ring_of(runs: List[Minutes]) -> Ring:
    var ring = Ring()
    for i in range(len(runs)):
        _ = ring.push(series(runs[i]))
    return ring^


def _three(run: Minutes) -> Ring:
    var runs = List[Minutes]()
    runs.append(run.copy())
    runs.append(run.copy())
    runs.append(run.copy())
    return _ring_of(runs)


def _without(var s: RunSeries, minute: UInt32) -> RunSeries:
    """`s` with the record of `minute` taken out."""
    var kept = List[RunMinute]()
    for i in range(len(s.minutes)):
        if s.minutes[i].minute != minute:
            kept.append(s.minutes[i])
    s.minutes = kept^
    return s^


def _cores_are(f: Fit, *want: Int) -> Bool:
    if len(f.points) != len(want):
        return False
    for i in range(len(want)):
        if f.points[i].cores_milli != UInt32(want[i]):
            return False
    return True


def _mem_is(f: Fit, *want: Int) -> Bool:
    if len(f.points) != len(want):
        return False
    for i in range(len(want)):
        if f.points[i].working_set_bytes != UInt64(want[i]):
            return False
    return True


def _upto(n: Int) -> List[UInt64]:
    """1 to `n`, ascending."""
    var out = List[UInt64]()
    for i in range(1, n + 1):
        out.append(UInt64(i))
    return out^


def _list(*values: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(UInt64(values[i]))
    return out^


def test_p90_is_the_nearest_rank_as_js_sizing_has_it() raises:  # (ported)
    assert_equal(p90(_list()), UInt64(0))
    assert_equal(p90(_list(7)), UInt64(7))
    assert_equal(p90(_list(1, 2)), UInt64(2))
    assert_equal(p90(_list(1, 2, 3, 4)), UInt64(4))
    assert_equal(p90(_list(1, 2, 3, 4, 5)), UInt64(5))
    assert_equal(p90(_upto(10)), UInt64(9))
    assert_equal(p90(_upto(11)), UInt64(10))
    assert_equal(p90(_upto(32)), UInt64(29))
    assert_equal(p90(_list(5, 5, 5)), UInt64(5))


def test_two_runs_give_none_and_three_give_a_curve() raises:  # (ported)
    var run = _m(100, 1)
    assert_false(Bool(fit(Ring())))
    var two = List[Minutes]()
    two.append(run.copy())
    two.append(run.copy())
    assert_false(Bool(fit(_ring_of(two))))
    var f = fit(_three(run)).value().copy()
    assert_equal(f.runs, UInt16(3))
    assert_equal(len(f.points), 1)
    assert_true(f.points[0] == MinutePoint(cores_milli=100, working_set_bytes=1))


def test_cores_are_the_p90_and_memory_the_maximum_of_the_runs() raises:  # (ported)
    var runs = List[Minutes]()
    for i in range(1, 11):
        runs.append(_m(i * 100, i))
    var f = fit(_ring_of(runs)).value().copy()
    assert_true(_cores_are(f, 900))
    assert_true(_mem_is(f, 10))


def test_a_minute_reached_by_exactly_a_quarter_is_kept_and_fewer_is_the_tail() raises:  # (ported)
    var short = _m(100, 1)
    var long = _m(100, 1, 900, 9)
    var at_quarter = List[Minutes]()
    for _ in range(6):
        at_quarter.append(short.copy())
    at_quarter.append(long.copy())
    at_quarter.append(long.copy())
    var f = fit(_ring_of(at_quarter)).value().copy()
    assert_equal(len(f.points), 2)
    assert_equal(f.points[1].cores_milli, UInt32(900))

    var below = List[Minutes]()
    for _ in range(7):
        below.append(short.copy())
    below.append(long.copy())
    var g = fit(_ring_of(below)).value().copy()
    assert_equal(len(g.points), 1)
    assert_equal(g.points[0].cores_milli, UInt32(100))


def test_a_spike_is_widened_by_two_minutes_and_not_three() raises:  # (ported)
    var v = _flat(100, 10, 11)
    v[5] = (UInt32(900), UInt64(90))
    var f = fit(_three(v)).value().copy()
    assert_true(_cores_are(f, 100, 100, 100, 900, 900, 900, 900, 900, 100, 100, 100))
    assert_equal(f.points[3].working_set_bytes, UInt64(90))
    assert_equal(f.points[2].working_set_bytes, UInt64(10))
    assert_equal(f.points[8].working_set_bytes, UInt64(10))


def test_dilation_at_the_array_ends_clips() raises:  # (ported)
    var v = _flat(100, 1, 6)
    v[0] = (UInt32(800), UInt64(1))
    v[5] = (UInt32(700), UInt64(1))
    var f = fit(_three(v)).value().copy()
    assert_true(_cores_are(f, 800, 800, 800, 700, 700, 700))


def test_a_reached_minute_nobody_recorded_holds_the_previous_value() raises:  # (ported)
    var ring = Ring()
    for _ in range(3):
        _ = ring.push(_without(series(_m(500, 5, 0, 0, 100, 1, 100, 1, 100, 1)), 1))
    var f = fit(ring).value().copy()
    assert_true(_cores_are(f, 500, 500, 500, 500, 100))


def test_a_first_minute_nobody_recorded_starts_empty() raises:  # (ported)
    var ring = Ring()
    for _ in range(3):
        _ = ring.push(_without(series(_m(0, 0, 400, 4, 400, 4, 400, 4, 400, 4)), 0))
    var f = fit(ring).value().copy()
    assert_true(_cores_are(f, 400, 400, 400, 400, 400))
    assert_equal(len(f.points), 5)


def _run_from_minute_3(first: Int, later: Int) -> RunSeries:
    """A 15-minute run whose first three minutes were never recorded: `first` at
    minute 3, `later` from minute 4 on. Three missing minutes of 15 is the most a
    run may lack (a fifth) and still be admitted."""
    var v = _flat(later, 6, 15)
    v[3] = (UInt32(first), UInt64(4))
    var s = series(v)
    var kept = List[RunMinute]()
    for i in range(len(s.minutes)):
        if s.minutes[i].minute >= 3:
            kept.append(s.minutes[i])
    s.minutes = kept^
    return s^


def _want_after(lead: Int, first: Int, later: Int) -> List[Int]:
    """`first` for `lead` minutes, then `later` for the other 13 of 15."""
    var want = List[Int]()
    for _ in range(lead):
        want.append(first)
    for _ in range(15 - lead):
        want.append(later)
    return want^


def _cores_list(f: Fit) -> List[Int]:
    var out = List[Int]()
    for i in range(len(f.points)):
        out.append(Int(f.points[i].cores_milli))
    return out^


def test_a_start_no_clean_run_recorded_takes_the_first_clean_value() raises:  # (ported)
    var ring = Ring()
    for _ in range(3):
        _ = ring.push(_run_from_minute_3(400, 600))
    _ = ring.push(_pressured(_flat(900, 9, 15)))
    var f = fit(ring).value().copy()
    assert_equal(len(f.points), 15)
    assert_equal(_cores_list(f), _want_after(2, 400, 600))


def test_clean_runs_that_never_recorded_their_first_minutes_start_at_the_first_clean_value() raises:  # (ported)
    var ring = Ring()
    for _ in range(3):
        _ = ring.push(_run_from_minute_3(300, 500))
    var f = fit(ring).value().copy()
    assert_equal(f.runs, UInt16(3))
    assert_equal(_cores_list(f), _want_after(2, 300, 500))


def test_the_life_is_the_p90_of_the_wall_minutes() raises:  # (ported)
    var runs = List[Minutes]()
    for n in range(1, 11):
        runs.append(_flat(1, 1, n))
    var f = fit(_ring_of(runs)).value().copy()
    assert_equal(f.wall_minutes_p90, UInt32(9))
    assert_equal(fit(_three(_m(1, 1))).value().wall_minutes_p90, UInt32(1))


def test_a_long_run_gives_at_most_64_points() raises:  # (ported)
    var long = Minutes()
    for i in range(100):
        long.append((UInt32(100 + i), UInt64(1)))
    var f = fit(_three(long)).value().copy()
    assert_equal(len(f.points), BUCKETS)
    assert_equal(f.points[63].cores_milli, UInt32(199))
    assert_equal(f.wall_minutes_p90, UInt32(100))


def test_runs_under_node_pressure_do_not_shape_the_cores() raises:  # (ported)
    var clean = _m(800, 8, 800, 8)
    var with_pressure = _three(clean)
    var alone = fit(with_pressure).value().copy()
    for _ in range(27):
        _ = with_pressure.push(_pressured(_m(100, 8, 100, 8)))
    var f = fit(with_pressure).value().copy()
    assert_true(f.points == alone.points)
    assert_true(_cores_are(f, 800, 800))


def test_memory_needs_three_runs_of_any_kind_and_cores_three_clean_ones() raises:  # (ported)
    var ring = Ring()
    _ = ring.push(_pressured(_m(100, 7)))
    _ = ring.push(_pressured(_m(100, 8)))
    assert_false(Bool(fit(ring)), "two runs in all")
    _ = ring.push(_pressured(_m(100, 9)))
    var f = fit(ring).value().copy()
    assert_false(f.cores_learned, "no clean run")
    assert_true(_mem_is(f, 9))
    assert_true(_cores_are(f, 0))
    assert_equal(f.runs, UInt16(3))
    var clean = _m(100, 1)
    _ = ring.push(series(clean))
    _ = ring.push(series(clean))
    var g = fit(ring).value().copy()
    assert_false(g.cores_learned, "two clean runs among five")
    assert_true(_mem_is(g, 9) and _cores_are(g, 0))
    _ = ring.push(series(clean))
    var h = fit(ring).value().copy()
    assert_true(h.cores_learned)
    assert_true(_mem_is(h, 9) and _cores_are(h, 100))


def test_the_memory_of_a_fit_without_cores_is_the_memory_of_one_with_them() raises:  # (ported)
    var runs = List[Minutes]()
    runs.append(_m(100, 1, 100, 5, 100, 1, 100, 1))
    runs.append(_m(100, 2, 100, 2))
    runs.append(_m(100, 3, 100, 3, 100, 3))
    var clean = fit(_ring_of(runs)).value().copy()
    var ring = Ring()
    for i in range(len(runs)):
        _ = ring.push(_pressured(runs[i]))
    var pressed = fit(ring).value().copy()
    assert_true(clean.cores_learned)
    assert_false(pressed.cores_learned)
    var same = len(pressed.points) == len(clean.points)
    assert_true(same)
    for i in range(len(clean.points)):
        assert_equal(
            pressed.points[i].working_set_bytes,
            clean.points[i].working_set_bytes,
        )
    assert_equal(pressed.wall_minutes_p90, clean.wall_minutes_p90)
    assert_equal(pressed.runs, clean.runs)


def test_a_run_under_node_pressure_still_counts_for_memory_and_life() raises:  # (ported)
    var clean = _m(100, 1)
    var ring = _three(clean)
    _ = ring.push(_pressured(_m(900, 9, 900, 9, 900, 9, 900, 9, 900, 90, 900, 9)))
    var f = fit(ring).value().copy()
    assert_true(_mem_is(f, 9, 9, 90, 90, 90, 90))
    assert_true(_cores_are(f, 100, 100, 100, 100, 100, 100))
    assert_equal(f.wall_minutes_p90, UInt32(6))
    assert_equal(f.runs, UInt16(4))


def test_a_fit_is_equal_to_the_fit_of_the_same_ring() raises:
    """Two fits of one ring are equal, and a fit differs when its cores flag, its
    runs or its life differ.

    Catches an equality that ignores one of the four fields."""
    var a = fit(_three(_m(100, 1))).value().copy()
    var b = fit(_three(_m(100, 1))).value().copy()
    assert_true(a == b)
    assert_false(a != b)
    var flag = b.copy()
    flag.cores_learned = False
    assert_true(a != flag)
    var runs = b.copy()
    runs.runs = 9
    assert_true(a != runs)
    var life = b.copy()
    life.wall_minutes_p90 = 9
    assert_true(a != life)
    var points = b.copy()
    points.points[0].cores_milli = 5
    assert_true(a != points)


def main() raises:
    test_p90_is_the_nearest_rank_as_js_sizing_has_it()
    test_two_runs_give_none_and_three_give_a_curve()
    test_cores_are_the_p90_and_memory_the_maximum_of_the_runs()
    test_a_minute_reached_by_exactly_a_quarter_is_kept_and_fewer_is_the_tail()
    test_a_spike_is_widened_by_two_minutes_and_not_three()
    test_dilation_at_the_array_ends_clips()
    test_a_reached_minute_nobody_recorded_holds_the_previous_value()
    test_a_first_minute_nobody_recorded_starts_empty()
    test_a_start_no_clean_run_recorded_takes_the_first_clean_value()
    test_clean_runs_that_never_recorded_their_first_minutes_start_at_the_first_clean_value()
    test_the_life_is_the_p90_of_the_wall_minutes()
    test_a_long_run_gives_at_most_64_points()
    test_runs_under_node_pressure_do_not_shape_the_cores()
    test_memory_needs_three_runs_of_any_kind_and_cores_three_clean_ones()
    test_the_memory_of_a_fit_without_cores_is_the_memory_of_one_with_them()
    test_a_run_under_node_pressure_still_counts_for_memory_and_life()
    test_a_fit_is_equal_to_the_fit_of_the_same_ring()
    print("test_fit: PASS")
