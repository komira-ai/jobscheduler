# =============================================================================
# test_profile.mojo: the learner's building blocks (spans, weights, edges) and
# every statistic of a profile on small series whose answers are worked by hand.
#
# The ported tests of crates/js-sizing/src/tests/profile.rs:
# spans_of_one_second_points, spans_clamp_the_last_point_both_ways,
# spans_read_zero_granularity_as_one_and_empty_as_none,
# a_series_agrees_within_five_percent,
# a_run_that_ends_inside_a_second_agrees_by_the_time_it_ran,
# a_light_run_agrees_within_the_rounding_of_its_points,
# a_zero_usage_agrees_only_with_a_zero_total, weights_halve_every_half_life,
# weights_of_a_fraction_use_the_factor_of_each_bit,
# the_fraction_factors_chain_by_squaring,
# a_run_ending_after_the_time_asked_has_full_weight, an_older_run_counts_less,
# runs_of_no_weight_say_nothing, an_empty_profile_answers_nothing,
# a_short_run_gives_its_slots_and_level, means_round_half_up,
# combine_mean_and_max_differ_on_the_same_series,
# an_odd_run_ends_in_a_one_second_slot, a_point_across_slots_counts_in_each,
# a_long_run_has_a_tail, a_run_of_128_seconds_has_no_tail,
# the_slot_percentile_is_weighted_by_load, a_slot_of_zeros_has_percentile_zero,
# the_edges_are_log_spaced_from_one_to_the_top,
# the_histogram_counts_seconds_by_value,
# the_histogram_counts_tail_seconds_at_the_tail_mean,
# the_level_percentile_is_a_bucket_edge,
# a_profile_counts_its_buffers_and_never_grows_past_what_it_keeps and
# a_check_window_never_holds_more_than_its_runs.
#
# The Rust tests compare `Profile.heap_bytes` with the capacity of its buffers;
# the port counts what the profile holds (see profile.mojo), which is the same
# figure once the buffers have grown to what the profile keeps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    BUCKETS,
    CHECK_RUNS,
    CPU_UNIT,
    Combine,
    HALF_LIFE_MS,
    HeldOut,
    MAX_RUNS,
    MEMORY_UNIT,
    PointSpan,
    Profile,
    RunSeries,
    SeriesWindow,
    START_SLOTS,
    Unit,
    Window,
    edges,
    run_spans,
    series_agrees,
    weight,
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


def _series(granularity_secs: UInt32, points: List[UInt32], run_usec: UInt64) -> RunSeries:
    return RunSeries(granularity_secs, points.copy(), run_usec)


def _learned(unit: Unit, points: List[UInt32]) -> Profile:
    """A profile of `unit` that learned `points` as a clean run ending at `E`."""
    var p = Profile(unit)
    _ = p.check_and_learn(_pts(points), E, True)
    return p^


def _some(found: Optional[UInt32], value: UInt32) -> Bool:
    return Bool(found) and found.value() == value


def _span_is(spans: List[PointSpan], i: Int, start: UInt64, secs: UInt64, value: UInt32) -> Bool:
    return spans[i].start == start and spans[i].secs == secs and spans[i].value == value


def _no_weight(hist: List[UInt64]) -> Bool:
    for i in range(len(hist)):
        if hist[i] != 0:
            return False
    return len(hist) == BUCKETS


def _within(a: UInt128, b: UInt128, bound: UInt128) -> Bool:
    var diff = a - b
    if b > a:
        diff = b - a
    return diff <= bound


def test_spans_of_one_second_points() raises:
    var points = _v(1, 2, 3)
    var exact = run_spans(_series(1, points, 3000000))
    assert_equal(len(exact), 3)
    assert_true(_span_is(exact, 0, 0, 1, 1))
    assert_true(_span_is(exact, 1, 1, 1, 2))
    assert_true(_span_is(exact, 2, 2, 1, 3))
    var short = run_spans(_series(1, points, 1500000))
    assert_equal(len(short), 3)
    assert_true(_span_is(short, 0, 0, 1, 1))
    assert_true(_span_is(short, 1, 1, 1, 2))
    assert_true(_span_is(short, 2, 2, 1, 3))


def test_spans_clamp_the_last_point_both_ways() raises:
    var points = _v(5, 6)
    var none = run_spans(_series(4, points, 0))
    assert_true(_span_is(none, 0, 0, 4, 5) and _span_is(none, 1, 4, 1, 6))
    var part = run_spans(_series(4, points, 6000001))
    assert_true(_span_is(part, 0, 0, 4, 5) and _span_is(part, 1, 4, 3, 6))
    var full = run_spans(_series(4, points, 8000000))
    assert_true(_span_is(full, 0, 0, 4, 5) and _span_is(full, 1, 4, 4, 6))
    var past = run_spans(_series(4, points, 100000000))
    assert_true(_span_is(past, 0, 0, 4, 5) and _span_is(past, 1, 4, 4, 6))


def test_spans_read_zero_granularity_as_one_and_empty_as_none() raises:
    var zero = run_spans(_series(0, _v(9, 8), 2000000))
    assert_equal(len(zero), 2)
    assert_true(_span_is(zero, 0, 0, 1, 9) and _span_is(zero, 1, 1, 1, 8))
    assert_equal(len(run_spans(_series(1, List[UInt32](), 5000000))), 0)


def test_a_series_agrees_within_five_percent() raises:
    var one = _series(1, _v(19), 1000000)
    assert_true(series_agrees(one, 1250000))
    assert_false(series_agrees(one, 1250001))
    var more = _series(1, _v(21), 1000000)
    assert_true(series_agrees(more, 1250000))
    assert_false(series_agrees(more, 1249999))
    assert_true(series_agrees(_series(1, _v(16, 16), 2000000), 2000000))


def test_a_run_that_ends_inside_a_second_agrees_by_the_time_it_ran() raises:
    var partial = _series(1, _v(16, 16), 1300000)
    assert_true(series_agrees(partial, 1300000))
    assert_true(series_agrees(partial, 1368421))
    assert_false(series_agrees(partial, 1368422))
    assert_false(series_agrees(partial, 2000000))
    assert_true(series_agrees(_series(1, _v(32), 200000), 400000))
    # 4 s a point: 4 s at 1 core and 0.5 s at 3.
    var coarse = _series(4, _v(16, 48), 4500000)
    assert_true(series_agrees(coarse, 5500000))
    assert_false(series_agrees(coarse, 7000000))
    # A granularity of 0 reads as a second, and a point the run ended before
    # counts for nothing.
    assert_true(series_agrees(_series(0, _v(16, 16), 1000000), 1000000))


def test_a_light_run_agrees_within_the_rounding_of_its_points() raises:
    # 10 s at 0.1 core (1.6 sixteenths) is sent as 2 sixteenths.
    var light = _series(1, _v(2, 2, 2, 2, 2, 2, 2, 2, 2, 2), 10000000)
    assert_true(series_agrees(light, 1000000))
    assert_true(series_agrees(light, 937500))
    assert_false(series_agrees(light, 937499))
    assert_true(series_agrees(light, 1562500))
    assert_false(series_agrees(light, 1562501))


def test_a_zero_usage_agrees_only_with_a_zero_total() raises:
    assert_true(series_agrees(_series(1, _v(0), 1000000), 0))
    assert_false(series_agrees(_series(1, _v(1), 1000000), 0))
    assert_false(series_agrees(_series(1, List[UInt32](), 0), 1000))
    assert_true(series_agrees(_series(1, List[UInt32](), 0), 0))


def test_weights_halve_every_half_life() raises:
    assert_equal(weight(0), UInt64(1) << 32)
    assert_equal(weight(HALF_LIFE_MS), UInt64(1) << 31)
    assert_equal(weight(2 * HALF_LIFE_MS), UInt64(1) << 30)
    assert_equal(weight(33 * HALF_LIFE_MS), 0)
    assert_equal(weight(100 * HALF_LIFE_MS), 0)
    assert_equal(weight(18446744073709551615), 0)


def test_weights_of_a_fraction_use_the_factor_of_each_bit() raises:
    assert_equal(weight(HALF_LIFE_MS // 2), 3037000500)
    assert_equal(weight(HALF_LIFE_MS // 64), 4248701965)
    var both = (UInt128(3037000500) * UInt128(4248701965)) >> 32
    assert_equal(UInt128(weight(HALF_LIFE_MS // 2 + HALF_LIFE_MS // 64)), both)
    assert_true(weight(HALF_LIFE_MS - 1) > weight(HALF_LIFE_MS))


def test_the_fraction_factors_chain_by_squaring() raises:
    var factors = List[UInt128]()
    factors.append(3037000500)
    factors.append(3611622603)
    factors.append(3938502376)
    factors.append(4112874773)
    factors.append(4202935003)
    factors.append(4248701965)
    assert_true(_within((factors[0] * factors[0]) >> 32, UInt128(1) << 31, 4))
    for i in range(1, 6):
        assert_true(_within((factors[i] * factors[i]) >> 32, factors[i - 1], 4))
    # Each factor is what the weight of its own fraction of a half-life
    # multiplies in: the highest bit of the 64ths first.
    for i in range(6):
        var age = HALF_LIFE_MS * (UInt64(1) << UInt64(5 - i)) // 64
        assert_equal(UInt128(weight(age)), factors[i])


def test_a_run_ending_after_the_time_asked_has_full_weight() raises:
    var p = _learned(CPU_UNIT, _v(10, 10))
    assert_true(_some(p.level(0), 10))
    assert_true(_some(p.slot_mean(0, 0), 10))


def test_an_older_run_counts_less() raises:
    var t = 2 * HALF_LIFE_MS
    var p = Profile(CPU_UNIT)
    _ = p.check_and_learn(_pts(_v(40, 40)), t - HALF_LIFE_MS, True)
    _ = p.check_and_learn(_pts(_v(10, 10)), t, True)
    assert_true(_some(p.level(t), 20))
    assert_true(_some(p.slot_mean(0, t), 20))
    assert_true(_some(p.level(t + HALF_LIFE_MS), 20))
    assert_true(_some(p.level(0), 25))
    var equal = Profile(CPU_UNIT)
    _ = equal.check_and_learn(_pts(_v(40, 40)), t, True)
    _ = equal.check_and_learn(_pts(_v(10, 10)), t, True)
    assert_true(_some(equal.level(t), 25))
    assert_true(_some(equal.slot_mean(0, t), 25))


def test_runs_of_no_weight_say_nothing() raises:
    var p = _learned(CPU_UNIT, _v(10, 10))
    var late = E + 100 * HALF_LIFE_MS
    assert_equal(p.runs(), 1)
    assert_false(Bool(p.level(late)))
    assert_false(Bool(p.slot_mean(0, late)))
    assert_true(_some(p.slot_p90(0, late), 0))
    assert_false(Bool(p.tail(late)))
    assert_false(Bool(p.level_p90(late)))
    assert_true(_no_weight(p.histogram(late)))


def test_an_empty_profile_answers_nothing() raises:
    var p = Profile(CPU_UNIT)
    assert_equal(p.runs(), 0)
    assert_false(Bool(p.level(E)))
    assert_false(Bool(p.slot_mean(0, E)))
    assert_false(Bool(p.slot_p90(0, E)))
    assert_equal(p.slot_runs(0), 0)
    assert_false(Bool(p.tail(E)))
    assert_false(Bool(p.level_p90(E)))
    assert_true(_no_weight(p.histogram(E)))
    assert_true(p.window() == Window())
    assert_false(p.shaped())


def test_a_short_run_gives_its_slots_and_level() raises:
    var p = _learned(CPU_UNIT, _v(4, 8, 6, 2))
    assert_true(_some(p.slot_mean(0, E), 6))
    assert_true(_some(p.slot_mean(1, E), 4))
    assert_false(Bool(p.slot_mean(2, E)))
    assert_false(Bool(p.slot_mean(START_SLOTS, E)))
    assert_equal(p.slot_runs(0), 1)
    assert_equal(p.slot_runs(1), 1)
    assert_equal(p.slot_runs(2), 0)
    assert_true(_some(p.level(E), 5))
    assert_false(Bool(p.tail(E)))
    assert_true(_some(p.slot_p90(0, E), 6))
    assert_false(Bool(p.slot_p90(2, E)))


def test_means_round_half_up() raises:
    var p = _learned(CPU_UNIT, _v(1, 2))
    assert_true(_some(p.slot_mean(0, E), 2))
    assert_true(_some(p.level(E), 2))
    var q = _learned(CPU_UNIT, _v(1, 1, 1, 2))
    assert_true(_some(q.level(E), 1))
    assert_true(_some(q.slot_mean(1, E), 2))


def test_combine_mean_and_max_differ_on_the_same_series() raises:
    var points = _v(2, 6, 3, 3)
    var cpu = _learned(CPU_UNIT, points)
    var memory = _learned(MEMORY_UNIT, points)
    assert_true(_some(cpu.slot_mean(0, E), 4))
    assert_true(_some(memory.slot_mean(0, E), 6))
    assert_true(_some(cpu.slot_mean(1, E), 3))
    assert_true(_some(memory.slot_mean(1, E), 3))
    assert_true(cpu.level(E).value() == memory.level(E).value())


def test_an_odd_run_ends_in_a_one_second_slot() raises:
    var p = _learned(CPU_UNIT, _v(2, 6, 9))
    assert_true(_some(p.slot_mean(0, E), 4))
    assert_true(_some(p.slot_mean(1, E), 9))
    assert_true(_some(p.slot_p90(1, E), 9))
    assert_true(_some(p.level(E), 6))


def test_a_point_across_slots_counts_in_each() raises:
    var points = _v(4, 8)
    var run = _series(3, points, 6000000)
    var cpu = Profile(CPU_UNIT)
    _ = cpu.check_and_learn(run, E, True)
    var memory = Profile(MEMORY_UNIT)
    _ = memory.check_and_learn(run, E, True)
    assert_true(_some(cpu.slot_mean(0, E), 4))
    assert_true(_some(cpu.slot_mean(1, E), 6))
    assert_true(_some(cpu.slot_mean(2, E), 8))
    assert_true(_some(memory.slot_mean(1, E), 8))
    assert_false(Bool(cpu.slot_mean(3, E)))
    assert_true(_some(cpu.level(E), 6))


def test_a_long_run_has_a_tail() raises:
    var points = _v(5, 7)
    var p = Profile(CPU_UNIT)
    var c = p.check_and_learn(_series(100, points, 200000000), E, True)
    assert_equal(c.actual_mean, 6)
    assert_equal(c.actual_peak, 7)
    assert_true(_some(p.slot_mean(49, E), 5))
    assert_true(_some(p.slot_mean(50, E), 7))
    assert_true(_some(p.slot_mean(63, E), 7))
    assert_false(Bool(p.slot_mean(64, E)))
    assert_equal(p.slot_runs(63), 1)
    assert_equal(p.slot_runs(64), 0)
    assert_true(_some(p.tail(E), 7))
    assert_true(_some(p.level(E), 6))


def test_a_run_of_128_seconds_has_no_tail() raises:
    var p = _learned(CPU_UNIT, _rep(3, 128))
    assert_false(Bool(p.tail(E)))
    assert_equal(p.slot_runs(63), 1)
    assert_true(_some(p.level(E), 3))


def test_the_slot_percentile_is_weighted_by_load() raises:
    var p = Profile(CPU_UNIT)
    for _ in range(9):
        _ = p.check_and_learn(_pts(_v(1, 1)), E, True)
    assert_true(_some(p.slot_p90(0, E), 1))
    _ = p.check_and_learn(_pts(_v(100, 100)), E, True)
    assert_true(_some(p.slot_p90(0, E), 100))
    assert_false(Bool(p.slot_p90(1, E)))


def test_a_slot_of_zeros_has_percentile_zero() raises:
    var p = _learned(CPU_UNIT, _v(0, 0))
    assert_true(_some(p.slot_p90(0, E), 0))
    assert_true(_some(p.level(E), 0))
    assert_true(_some(p.level_p90(E), 1))


def test_the_edges_are_log_spaced_from_one_to_the_top() raises:
    var units = List[Unit]()
    units.append(CPU_UNIT)
    units.append(MEMORY_UNIT)
    for u in range(len(units)):
        var e = edges(units[u])
        assert_equal(len(e), BUCKETS)
        assert_equal(e[0], 1)
        assert_equal(e[BUCKETS - 1], units[u].top)
        for i in range(1, BUCKETS):
            assert_true(e[i - 1] <= e[i])
        assert_true(e[BUCKETS - 2] < units[u].top)
    var memory = edges(MEMORY_UNIT)
    assert_true(memory[32] >= 1100 and memory[32] <= 1200)
    for top in range(2):
        var flat = edges(Unit(Combine.Mean, UInt32(top)))
        assert_equal(len(flat), BUCKETS)
        for i in range(BUCKETS):
            assert_equal(flat[i], 1)


def _count_below(e: List[UInt32], value: UInt32) -> Int:
    var count = 0
    for i in range(len(e)):
        if e[i] < value:
            count += 1
    return count


def test_the_histogram_counts_seconds_by_value() raises:
    var e = edges(CPU_UNIT)
    var p = _learned(CPU_UNIT, _v(1, 1, 1000, 1000))
    var h = p.histogram(E)
    var b = _count_below(e, 1000)
    assert_true(b > 0)
    assert_equal(h[0], UInt64(2) << 32)
    assert_equal(h[b], UInt64(2) << 32)
    var total = UInt64(0)
    for i in range(len(h)):
        total += h[i]
    assert_equal(total, UInt64(4) << 32)
    var q = _learned(CPU_UNIT, _v(0, 0, 5000, 5000))
    var top = q.histogram(E)
    assert_equal(top[0], UInt64(2) << 32)
    assert_equal(top[BUCKETS - 1], UInt64(2) << 32)


def test_the_histogram_counts_tail_seconds_at_the_tail_mean() raises:
    var e = edges(CPU_UNIT)
    var p = _learned(CPU_UNIT, _rep(8, 130))
    var h = p.histogram(E)
    var b = _count_below(e, 8)
    assert_equal(h[b], UInt64(130) << 32)
    var total = UInt64(0)
    for i in range(len(h)):
        total += h[i]
    assert_equal(total, UInt64(130) << 32)


def _up(e: List[UInt32], value: UInt32) -> UInt32:
    """The first edge that reaches `value`."""
    for i in range(len(e)):
        if e[i] >= value:
            return e[i]
    return e[len(e) - 1]


def test_the_level_percentile_is_a_bucket_edge() raises:
    var e = edges(CPU_UNIT)
    assert_true(_some(_learned(CPU_UNIT, _v(4, 8, 6, 2)).level_p90(E), _up(e, 6)))
    assert_true(_some(_learned(CPU_UNIT, _v(10, 10)).level_p90(E), _up(e, 10)))
    assert_true(_some(_learned(CPU_UNIT, _v(5000, 5000)).level_p90(E), 1408))


def test_a_profile_counts_its_buffers_and_never_grows_past_what_it_keeps() raises:
    var p = Profile(CPU_UNIT)
    assert_equal(p.heap_bytes(), 0)
    _ = p.check_and_learn(_pts(_rep(16, 10)), E, True)
    var one = p.heap_bytes()
    assert_true(one > 5 * 4)
    var long = _rep(16, 200)
    var at_65 = 0
    for n in range(1, 201):
        _ = p.check_and_learn(_pts(long), E + UInt64(n), True)
        if n == MAX_RUNS + 1:
            at_65 = p.heap_bytes()
    assert_equal(p.runs(), MAX_RUNS)
    assert_equal(p.window().runs, CHECK_RUNS)
    var slots = MAX_RUNS * START_SLOTS * 4
    assert_equal(p.heap_bytes(), MAX_RUNS * 64 + slots + CHECK_RUNS * 24)
    assert_equal(p.heap_bytes(), at_65)


def test_a_check_window_never_holds_more_than_its_runs() raises:
    var series = SeriesWindow()
    var held = HeldOut()
    assert_equal(series.heap_bytes(), 0)
    assert_equal(held.heap_bytes(), 0)
    for n in range(100):
        series.push(n % 2 == 0)
        held.push(n % 3 == 0)
    assert_equal(series.runs(), CHECK_RUNS)
    assert_equal(held.misses(), 6)
    assert_equal(series.heap_bytes(), CHECK_RUNS)
    assert_equal(held.heap_bytes(), CHECK_RUNS)


def main() raises:
    test_spans_of_one_second_points()
    test_spans_clamp_the_last_point_both_ways()
    test_spans_read_zero_granularity_as_one_and_empty_as_none()
    test_a_series_agrees_within_five_percent()
    test_a_run_that_ends_inside_a_second_agrees_by_the_time_it_ran()
    test_a_light_run_agrees_within_the_rounding_of_its_points()
    test_a_zero_usage_agrees_only_with_a_zero_total()
    test_weights_halve_every_half_life()
    test_weights_of_a_fraction_use_the_factor_of_each_bit()
    test_the_fraction_factors_chain_by_squaring()
    test_a_run_ending_after_the_time_asked_has_full_weight()
    test_an_older_run_counts_less()
    test_runs_of_no_weight_say_nothing()
    test_an_empty_profile_answers_nothing()
    test_a_short_run_gives_its_slots_and_level()
    test_means_round_half_up()
    test_combine_mean_and_max_differ_on_the_same_series()
    test_an_odd_run_ends_in_a_one_second_slot()
    test_a_point_across_slots_counts_in_each()
    test_a_long_run_has_a_tail()
    test_a_run_of_128_seconds_has_no_tail()
    test_the_slot_percentile_is_weighted_by_load()
    test_a_slot_of_zeros_has_percentile_zero()
    test_the_edges_are_log_spaced_from_one_to_the_top()
    test_the_histogram_counts_seconds_by_value()
    test_the_histogram_counts_tail_seconds_at_the_tail_mean()
    test_the_level_percentile_is_a_bucket_edge()
    test_a_profile_counts_its_buffers_and_never_grows_past_what_it_keeps()
    test_a_check_window_never_holds_more_than_its_runs()
    print("test_profile: PASS")
