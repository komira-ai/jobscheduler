# =============================================================================
# test_memory.mojo: the memory estimate: formula, statistic, samples, held
# samples, hierarchy, hosts, hints, CPU.
#
# The ported tests of crates/js-sizing/src/tests/memory.rs, in its order:
# golden_window_formula, an_exact_multiple_is_not_rounded_further,
# one_high_sample_raises_the_estimate_and_lapses_after_the_span,
# a_new_maximum_raises_at_once, n_below_n_min_never_lowers_below_the_default,
# few_samples_can_raise, a_failed_non_oom_run_is_not_a_sample,
# a_success_needs_a_trusted_measurement, a_zero_field_never_changes_the_estimate,
# a_success_that_reached_its_booking_books_a_step_above_it,
# a_key_held_at_its_booking_books_a_step_above_it_and_stays_there,
# a_key_that_needs_10_gib_from_7_75_is_held_on_two_runs_and_fits_on_the_third,
# a_closed_loop_climbs_until_the_key_fits_and_then_settles,
# a_key_held_at_its_booking_near_the_host_stops_at_the_host,
# a_kill_sample_is_at_least_the_booking_it_died_at,
# a_kill_with_nothing_booked_or_measured_is_ignored, a_kill_is_a_censored_sample,
# the_kill_sample_is_the_larger_of_use_and_limit,
# a_mixed_key_is_never_lowered_and_raised_only_by_kills,
# the_mixed_boundary_is_exact, bases_never_mix,
# instances_and_platforms_never_mix, the_levels_answer_in_order,
# a_shape_floor_applies_to_every_configuration,
# a_floor_stays_strictly_below_the_host, an_estimate_reaching_the_host_is_over_cap,
# a_hint_never_reaches_the_host, a_hint_is_never_lowered,
# a_pressured_sample_below_the_estimate_is_dropped,
# a_pressured_sample_above_the_estimate_raises_it,
# an_unknown_pressure_sample_is_kept_only_above_the_estimate,
# a_key_with_no_estimate_compares_with_the_cold_cost, cpu_counters_count_each_case,
# cpu_is_the_p50_of_the_recent_samples, a_light_key_costs_half_a_core and
# cpu_is_rounded_up_and_clamped.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    CpuCounts,
    CpuSample,
    Day,
    Discard,
    Estimate,
    Fallback,
    GIB,
    Hint,
    Instance,
    Key,
    Level,
    MIB,
    Observed,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    COLD_CPU_MILLIS,
    CPU_MIN_MILLIS,
    CPU_PRESSURE_MAX_PERMILLE,
    MIN_WALL_US,
    N_MIN,
)


comptime DAY = Day(100)


def _key(basis: Basis, cfg: Optional[UInt64]) -> Key:
    var hash = Optional[Cfg]()
    if cfg:
        hash = Cfg(cfg.value())
    return Key(Instance("main"), PlatformClass("linux-x86_64"), basis, Shape(7), hash)


def _linux(cfg: UInt64) -> Key:
    return _key(Basis.Cgroup, cfg)


def _success(peak: UInt64) -> Run:
    """A success that used `peak`, booked high enough never to have touched its
    limit."""
    var booked = peak
    if booked < 4 * GIB:
        booked = 4 * GIB
    return Run(Outcome.Success, 2000000, peak, booked, None, 0, 0, 0, None, None, False)


def _kill(booked: UInt64, used: UInt64, raised: Optional[UInt64]) -> Run:
    """An own-limit kill of an attempt booked at `booked` that had used
    `used`."""
    var run = _success(0)
    run.outcome = Outcome.OwnLimitKill
    run.peak_memory_bytes = used
    run.booked_memory_bytes = booked
    run.raised_memory_bytes = raised
    return run^


def _heavy_kill() -> Run:
    """The kill that sets a 16 GiB floor (booked 4 GiB, ladder retries at 16
    GiB)."""
    return _kill(4 * GIB, 6 * GIB + GIB // 2, 16 * GIB)


def _busy(par: UInt64, pressure: Optional[UInt16]) -> Run:
    """A success of 1 GiB that used `par` millicores on average."""
    var run = _success(GIB)
    run.cpu_usage_us = par * 2000
    run.node_cpu_pressure_permille = pressure
    return run^


def _feed_on(mut s: Summaries, key: Key, run: Run, times: Int, day: Day):
    for _ in range(times):
        _ = s.observe(key, run, day, Bounds.default())


def _feed(mut s: Summaries, key: Key, run: Run, times: Int):
    _feed_on(s, key, run, times, DAY)


struct _Answer(Copyable, Movable):
    """What `Summaries.estimate` answered: an estimate, or the fallback it
    raised."""

    var ok: Bool
    var fallback: Fallback
    var est: Estimate

    def __init__(out self, ok: Bool, fallback: Fallback, est: Estimate):
        self.ok = ok
        self.fallback = fallback
        self.est = est


def _ask(s: Summaries, key: Key, day: Day, bounds: Bounds, hint: Hint) -> _Answer:
    try:
        return _Answer(True, Fallback.Missing, s.estimate(key, day, bounds, hint))
    except e:
        return _Answer(False, e, Estimate(0, 0, Level.L1, 0))


def _estimate(s: Summaries, key: Key) -> _Answer:
    return _ask(s, key, DAY, Bounds.default(), Hint())


def _expect(answer: _Answer, fallback: Fallback) raises:
    """The answer is the fallback `fallback`."""
    assert_false(answer.ok)
    assert_equal(answer.fallback, fallback)


def _memory(s: Summaries, key: Key) raises -> UInt64:
    var answer = _estimate(s, key)
    assert_true(answer.ok)
    return answer.est.memory_bytes


def _floor(s: Summaries, key: Key) -> UInt64:
    return s.key_floor(key, Bounds.default())


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


struct Rng(Movable):
    """A small deterministic generator (xorshift64): the tests are repeatable
    and the package itself stays free of randomness."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next(mut self) -> UInt64:
        self.state ^= self.state << 13
        self.state ^= self.state >> 7
        self.state ^= self.state << 17
        return self.state

    def below(mut self, n: UInt64) -> UInt64:
        return self.next() % n


def _refused(seen: Observed, why: Discard) -> Bool:
    """Whether the run was refused as a memory sample for `why`."""
    return Bool(seen.memory) and seen.memory.value() == why


def _same_answer(a: _Answer, b: _Answer) -> Bool:
    if a.ok != b.ok:
        return False
    if a.ok:
        return a.est == b.est
    return a.fallback == b.fallback


struct _Batch(Copyable, Movable):
    """`times` runs of `par` millicores at `pressure`."""

    var par: UInt64
    var pressure: Optional[UInt16]
    var times: Int

    def __init__(out self, par: UInt64, pressure: Optional[UInt16], times: Int):
        self.par = par
        self.pressure = pressure
        self.times = times


def _cpu_of(runs: List[_Batch], bounds: Bounds) raises -> UInt32:
    var s = Summaries()
    var k = _linux(1)
    for i in range(len(runs)):
        for _ in range(runs[i].times):
            _ = s.observe(k, _busy(runs[i].par, runs[i].pressure), DAY, bounds)
    return s.estimate(k, DAY, bounds, Hint()).cpu_millis


def test_golden_window_formula() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(3 * GIB), 5)
    # 3 GiB x 1.2 + 128 MiB = 3814.4 MiB -> 3840 MiB.
    assert_equal(_memory(s, k), 3840 * MIB)


def test_an_exact_multiple_is_not_rounded_further() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(1600 * MIB), 5)
    # 1600 MiB x 1.2 + 128 MiB = 2048 MiB exactly.
    assert_equal(_memory(s, k), 2048 * MIB)


def test_one_high_sample_raises_the_estimate_and_lapses_after_the_span() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(3 * GIB), 1)
    _feed(s, k, _success(GIB), 31)
    assert_equal(_memory(s, k), 3840 * MIB)
    _feed(s, k, _success(GIB), 256 - 32)
    # Still in the last 256 runs.
    assert_equal(_memory(s, k), 3840 * MIB)
    _feed(s, k, _success(GIB), 288 - 256)
    # The oldest chunk is kept to 288 runs.
    assert_equal(_memory(s, k), 3840 * MIB)
    _feed(s, k, _success(GIB), 1)
    # 289 runs later the heavy mode is gone.
    assert_equal(_memory(s, k), 1536 * MIB)


def test_a_new_maximum_raises_at_once() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(GIB), 40)
    assert_equal(_memory(s, k), 1536 * MIB)
    _feed(s, k, _success(3 * GIB), 1)
    assert_equal(_memory(s, k), 3840 * MIB)


def test_n_below_n_min_never_lowers_below_the_default() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(500 * MIB), 1)
    _expect(_estimate(s, k), Fallback.Cold)
    for _ in range(2, Int(N_MIN)):
        _feed(s, k, _success(500 * MIB), 1)
        assert_equal(_memory(s, k), 4 * GIB)
    _feed(s, k, _success(500 * MIB), 1)
    # N_MIN samples may lower to the minimum.
    assert_equal(_memory(s, k), GIB)


def test_few_samples_can_raise() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(6 * GIB), 2)
    # 6 GiB x 1.2 + 128 MiB = 7503.2 MiB -> 7680 MiB.
    assert_equal(_memory(s, k), 7680 * MIB)


def test_a_failed_non_oom_run_is_not_a_sample() raises:
    var outcomes: List[Outcome] = [Outcome.Failed, Outcome.Lost, Outcome.Cancelled]
    for i in range(len(outcomes)):
        var s = Summaries()
        var k = _linux(1)
        var run = _success(20 * GIB)
        run.outcome = outcomes[i]
        var seen = s.observe(k, run, DAY, Bounds.default())
        assert_true(seen == Observed(Discard.NotASample, CpuSample.Skipped))
        assert_equal(_summary(s, k).samples(), UInt64(0))
        _expect(_estimate(s, k), Fallback.Cold)


def test_a_success_needs_a_trusted_measurement() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    var short = _success(GIB)
    short.wall_us = MIN_WALL_US - 1
    assert_true(_refused(s.observe(k, short, DAY, b), Discard.Untrusted))
    var unmeasured = _success(GIB)
    unmeasured.peak_memory_bytes = None
    assert_true(_refused(s.observe(k, unmeasured, DAY, b), Discard.Untrusted))
    var zero = _success(GIB)
    zero.peak_memory_bytes = UInt64(0)
    assert_true(_refused(s.observe(k, zero, DAY, b), Discard.Untrusted))
    var whole_host = _success(b.host_memory)
    assert_true(_refused(s.observe(k, whole_host, DAY, b), Discard.OverCap))
    assert_equal(_summary(s, k).samples(), UInt64(0))
    var exact = _success(b.host_memory - 1)
    exact.wall_us = MIN_WALL_US
    assert_false(Bool(s.observe(k, exact, DAY, b).memory))
    assert_equal(_summary(s, k).samples(), UInt64(1))


def _check_zero(mut noisy: Summaries, k: Key, zero: Run, b: Bounds) raises:
    var seen = noisy.observe(k, zero, DAY, b)
    assert_true(Bool(seen.memory))
    assert_equal(seen.cpu, CpuSample.Skipped)


def test_a_zero_field_never_changes_the_estimate() raises:
    var b = Bounds.default()
    for seed in range(1, 21):
        var rng = Rng(UInt64(seed) * 0x2545F491)
        var k = _linux(1)
        var plain = Summaries()
        var noisy = Summaries()
        for _ in range(120):
            var cpu = rng.below(4000000) + 1
            var run = _success(rng.below(3 * GIB) + 1)
            run.cpu_usage_us = cpu
            run.node_cpu_pressure_permille = UInt16(0)
            _ = plain.observe(k, run, DAY, b)
            _ = noisy.observe(k, run, DAY, b)
            var no_peak = run.copy()
            no_peak.peak_memory_bytes = UInt64(0)
            no_peak.cpu_usage_us = 0
            _check_zero(noisy, k, no_peak, b)
            var unmeasured = run.copy()
            unmeasured.peak_memory_bytes = None
            unmeasured.cpu_usage_us = 0
            _check_zero(noisy, k, unmeasured, b)
            var no_wall = run.copy()
            no_wall.wall_us = 0
            _check_zero(noisy, k, no_wall, b)
            assert_true(_summary(plain, k) == _summary(noisy, k))
            assert_true(
                _same_answer(
                    _ask(plain, k, DAY, b, Hint()), _ask(noisy, k, DAY, b, Hint())
                )
            )
    # A zero CPU time alone drops the CPU sample but keeps the memory sample.
    var s = Summaries()
    var idle = _success(GIB)
    idle.node_cpu_pressure_permille = UInt16(0)
    var seen = s.observe(_linux(1), idle, DAY, b)
    assert_false(Bool(seen.memory))
    assert_equal(seen.cpu, CpuSample.Skipped)


def _held_estimate(run: Run, times: Int) raises -> UInt64:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, run, times)
    return _memory(s, k)


def _booked_at(booked: UInt64, peak: UInt64) -> Run:
    """A success that used `peak`, booked at `booked`, that the caller does not
    count as having reached its booking."""
    var run = _success(peak)
    run.booked_memory_bytes = booked
    return run^


def _at_booking(booked: UInt64, peak: UInt64) -> Run:
    """A success that used `peak`, booked at `booked`, that the caller counts as
    having reached its booking once."""
    var run = _booked_at(booked, peak)
    run.limit_hits = 1
    return run^


def _held_to(booked: UInt64, need: UInt64) -> Run:
    """A run of a key that needs `need`, booked `booked`, as a host that holds a
    job at its booking reports it: its peak is `min(need, booked)`, and the
    caller counts it as having reached its booking when that peak came within
    5% of the booking."""
    var peak = need
    if booked < peak:
        peak = booked
    var run = _booked_at(booked, peak)
    if peak * 100 >= booked * 95:
        run.limit_hits = 1
    return run^


def test_a_success_that_reached_its_booking_books_a_step_above_it() raises:
    # 4 GiB x 1.2 + 128 MiB = 5044 MiB -> 5 GiB, at its booking.
    assert_equal(_held_estimate(_at_booking(4 * GIB, 4 * GIB - 100 * MIB), 5), 5 * GIB)
    # At least the booking, whatever the peak read.
    assert_equal(_held_estimate(_at_booking(4 * GIB, GIB), 5), 5 * GIB)
    # A peak above its booking: the peak (5 GiB x 1.2 + 128 MiB).
    assert_equal(_held_estimate(_at_booking(4 * GIB, 5 * GIB), 5), 6 * GIB + GIB // 4)
    var s = Summaries()
    _feed(s, _linux(1), _at_booking(100 * GIB, 4 * GIB), 5)
    # A booking past the host: held just below it, which books the whole host.
    _expect(_estimate(s, _linux(1)), Fallback.OverCap)
    var swapped = _booked_at(4 * GIB, 3 * GIB)
    swapped.swap_peak_bytes = 1
    # One byte of swap: its peak plus the byte.
    assert_equal(_held_estimate(swapped, 5), 3840 * MIB)
    # Below the booking: headroom over the peak.
    assert_equal(_held_estimate(_booked_at(4 * GIB, 3 * GIB), 5), 3840 * MIB)
    # A peak above the booking not counted: honest.
    assert_equal(_held_estimate(_booked_at(4 * GIB, 6 * GIB), 5), 7680 * MIB)


def test_a_key_held_at_its_booking_books_a_step_above_it_and_stays_there() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(6450 * MIB), 10)
    assert_equal(_memory(s, k), 7936 * MIB)
    _feed(s, k, _at_booking(7936 * MIB, 6450 * MIB), 1)
    # A step above the booking.
    assert_equal(_memory(s, k), 9728 * MIB)
    _feed(s, k, _booked_at(9728 * MIB, 6450 * MIB), 40)
    # It fits: no further step.
    assert_equal(_memory(s, k), 9728 * MIB)


def test_a_key_that_needs_10_gib_from_7_75_is_held_on_two_runs_and_fits_on_the_third() raises:
    var b = Bounds.default()
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(6450 * MIB), 10)
    var bookings = List[UInt64]()
    var held = UInt64(0)
    for _ in range(6):
        var booked = _memory(s, k)
        bookings.append(booked // MIB)
        var run = _held_to(booked, 10 * GIB)
        held += run.limit_hits
        _ = s.observe(k, run, DAY, b)
    # Runs held at their booking before one fits.
    assert_equal(held, UInt64(2))
    var expected: List[UInt64] = [7936, 9728, 12032, 12544, 12544, 12544]
    for i in range(6):
        assert_equal(bookings[i], expected[i])


def test_a_closed_loop_climbs_until_the_key_fits_and_then_settles() raises:
    var b = Bounds.default()
    var seeds: List[UInt64] = [1, 2, 3, 4, 5, 6, 7]
    var needs: List[UInt64] = [2 * GIB, 4 * GIB, 5 * GIB, 6 * GIB, 8 * GIB, 10 * GIB, 24 * GIB]
    for idx in range(7):
        var need = needs[idx]
        var rng = Rng(seeds[idx] * 0x9E3779B9)
        var s = Summaries()
        var k = _linux(1)
        var top = UInt64(0)
        var late_hits = UInt64(0)
        for run in range(200):
            var booked = b.default_memory
            var answer = _ask(s, k, DAY, b, Hint())
            if answer.ok:
                booked = answer.est.memory_bytes
            if booked > top:
                top = booked
            var held = _held_to(booked, need - rng.below(need // 5))
            if run >= 100:
                late_hits += held.limit_hits
            _ = s.observe(k, held, DAY, b)
        var reach = (need * 100 + 94) // 95
        var margin = (reach + (reach + 4) // 5 + 128 * MIB + 256 * MIB - 1) // (256 * MIB) * (256 * MIB)
        # Still at its booking: none of the last 100 runs.
        assert_equal(late_hits, UInt64(0))
        var ceiling = margin
        if ceiling < 4 * GIB:
            ceiling = 4 * GIB
        assert_true(top <= ceiling)


def test_a_key_held_at_its_booking_near_the_host_stops_at_the_host() raises:
    var b = Bounds.default()
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(40 * GIB), 10)
    assert_equal(_memory(s, k), 48 * GIB + GIB // 4)
    _ = s.observe(k, _at_booking(56 * GIB, 40 * GIB), DAY, b)
    # A step reaches the host.
    _expect(_estimate(s, k), Fallback.OverCap)
    for _ in range(40):
        var seen = s.observe(k, _at_booking(b.host_memory, 40 * GIB), DAY, b)
        # A held run at the host is kept.
        assert_false(Bool(seen.memory))
    # And stays at the host.
    _expect(_estimate(s, k), Fallback.OverCap)
    # The held samples never become measured ones.
    assert_equal(_summary(s, k).long_max(), 40 * GIB)


def test_a_kill_sample_is_at_least_the_booking_it_died_at() raises:
    var k = _linux(1)
    var s = Summaries()
    _ = s.observe(k, _kill(4 * GIB, 0, None), DAY, Bounds.default())
    # The booking.
    assert_equal(_summary(s, k).long_max(), 4 * GIB)
    var t = Summaries()
    _ = t.observe(k, _kill(4 * GIB, 5 * GIB, None), DAY, Bounds.default())
    # A use above it.
    assert_equal(_summary(t, k).long_max(), 5 * GIB)


def test_a_kill_with_nothing_booked_or_measured_is_ignored() raises:
    var s = Summaries()
    var k = _linux(1)
    var nothing = _kill(0, 0, None)
    nothing.peak_memory_bytes = None
    var seen = s.observe(k, nothing, DAY, Bounds.default())
    assert_true(_refused(seen, Discard.Untrusted))
    assert_equal(_summary(s, k).samples(), UInt64(0))
    assert_equal(_floor(s, k), UInt64(0))
    _expect(_estimate(s, k), Fallback.Cold)


def test_a_kill_is_a_censored_sample() raises:
    var s = Summaries()
    var k = _linux(1)
    _ = s.observe(k, _kill(4 * GIB, 5 * GIB, None), DAY, Bounds.default())
    assert_equal(_summary(s, k).samples(), UInt64(1))
    # 5 GiB x 1.2 + 128 MiB = 6.125 GiB -> 6.25 GiB, above the 4.25 GiB floor.
    assert_equal(_memory(s, k), 6 * GIB + GIB // 4)


def _kill_sample(used: Optional[UInt64], booked: UInt64) raises -> UInt64:
    var s = Summaries()
    var k = _linux(1)
    var run = _kill(booked, 0, None)
    run.peak_memory_bytes = used
    _ = s.observe(k, run, DAY, Bounds.default())
    return _summary(s, k).long_max()


def test_the_kill_sample_is_the_larger_of_use_and_limit() raises:
    assert_equal(_kill_sample(7 * GIB, 4 * GIB), 7 * GIB)
    assert_equal(_kill_sample(3 * GIB, 4 * GIB), 4 * GIB)
    assert_equal(_kill_sample(None, 4 * GIB), 4 * GIB)
    assert_equal(_kill_sample(100 * GIB, 4 * GIB), 64 * GIB - 1)


def test_a_mixed_key_is_never_lowered_and_raised_only_by_kills() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(500 * MIB), 10)
    _feed(s, k, _success(5 * GIB // 2), 1)
    assert_true(_summary(s, k).mixed())
    # Mixed: the default, not the sized 3.25 GiB.
    assert_equal(_memory(s, k), 4 * GIB)
    _feed(s, k, _success(5 * GIB), 1)
    # Its own largest peak (5 GiB x 1.2 + 128 MiB) raises a mixed key above the
    # default.
    assert_equal(_memory(s, k), 6 * GIB + GIB // 4)
    _ = s.observe(k, _heavy_kill(), DAY, Bounds.default())
    # A kill does.
    assert_true(_memory(s, k) >= 16 * GIB)


def test_the_mixed_boundary_is_exact() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(GIB), 20)
    _feed(s, k, _success(4 * GIB), 1)
    assert_false(_summary(s, k).mixed())
    assert_equal(_memory(s, k), 5 * GIB)
    _feed(s, k, _success(4 * GIB + 1), 1)
    assert_true(_summary(s, k).mixed())
    # Mixed: sized from its own peak.
    assert_equal(_memory(s, k), 5 * GIB)
    # No samples is not mixed.
    assert_false(Summary(Basis.Cgroup, DAY).mixed())


def test_bases_never_mix() raises:
    var s = Summaries()
    var mac = _key(Basis.MacFootprint, UInt64(1))
    var lin = _key(Basis.Cgroup, UInt64(1))
    _feed(s, mac, _success(3 * GIB), 5)
    _ = s.observe(mac, _heavy_kill(), DAY, Bounds.default())
    _expect(_estimate(s, lin), Fallback.Missing)
    assert_equal(_floor(s, lin), UInt64(0))
    assert_true(_memory(s, mac) >= 16 * GIB)
    _feed(s, lin, _success(GIB), 5)
    assert_equal(_memory(s, lin), 1536 * MIB)
    assert_equal(_summary(s, mac).basis(), Basis.MacFootprint)


def test_instances_and_platforms_never_mix() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(3 * GIB), 5)
    _ = s.observe(k, _heavy_kill(), DAY, Bounds.default())
    var others = List[Key]()
    others.append(
        Key(Instance("other"), PlatformClass("linux-x86_64"), Basis.Cgroup, Shape(7), Cfg(1))
    )
    others.append(
        Key(Instance("main"), PlatformClass("linux-arm64"), Basis.Cgroup, Shape(7), Cfg(1))
    )
    others.append(
        Key(Instance("main"), PlatformClass("linux-x86_64"), Basis.Cgroup, Shape(8), Cfg(1))
    )
    for i in range(len(others)):
        _expect(_estimate(s, others[i]), Fallback.Missing)
        assert_equal(_floor(s, others[i]), UInt64(0))


def test_the_levels_answer_in_order() raises:
    var s = Summaries()
    _feed(s, _linux(1), _success(3 * GIB), 10)
    # A new configuration has one sample: L1 cannot answer, L2 (the shape) does.
    _feed(s, _linux(2), _success(GIB), 1)
    var est = _estimate(s, _linux(2)).est
    assert_equal(est.level, Level.L2)
    assert_equal(est.memory_bytes, 3840 * MIB)
    # Exactly N_MIN of its own: L1 answers with its own, smaller, maximum.
    _feed(s, _linux(2), _success(GIB), 4)
    est = _estimate(s, _linux(2)).est
    assert_equal(est.level, Level.L1)
    assert_equal(est.memory_bytes, 1536 * MIB)
    # A key with no configuration has only L2.
    est = _estimate(s, _key(Basis.Cgroup, None)).est
    assert_equal(est.level, Level.L2)
    assert_equal(est.memory_bytes, 3840 * MIB)


def test_a_shape_floor_applies_to_every_configuration() raises:
    var s = Summaries()
    _ = s.observe(_linux(1), _heavy_kill(), DAY, Bounds.default())
    _feed(s, _linux(2), _success(GIB), 5)
    assert_equal(_estimate(s, _linux(2)).est.level, Level.L1)
    assert_true(_memory(s, _linux(2)) >= 16 * GIB)
    assert_equal(_floor(s, _linux(2)), 16 * GIB)


def _on_host(host: UInt64) -> Bounds:
    var b = Bounds.default()
    b.host_memory = host
    return b^


def test_a_floor_stays_strictly_below_the_host() raises:
    var hosts: List[UInt64] = [16 * GIB, 8 * GIB + 1, 8 * GIB]
    var expect: List[UInt64] = [16 * GIB - 256 * MIB, 8 * GIB, 8 * GIB - 256 * MIB]
    for i in range(3):
        var s = Summaries()
        var k = _linux(1)
        var b = _on_host(hosts[i])
        _ = s.observe(k, _kill(4 * GIB, 6 * GIB, 64 * GIB), DAY, b)
        assert_equal(s.key_floor(k, b), expect[i])
        assert_true(s.key_floor(k, b) < hosts[i])


def _ask_peak(peak: UInt64, b: Bounds) -> _Answer:
    var s = Summaries()
    var k = _linux(1)
    for _ in range(5):
        _ = s.observe(k, _success(peak), DAY, b)
    return _ask(s, k, DAY, b, Hint())


def test_an_estimate_reaching_the_host_is_over_cap() raises:
    var b = _on_host(8 * GIB)
    # 6.5 GiB x 1.2 + 128 MiB = 7.925 GiB -> 8 GiB: the whole host.
    _expect(_ask_peak(6 * GIB + GIB // 2, b), Fallback.OverCap)
    var below = _ask_peak(6 * GIB, b)
    assert_true(below.ok)
    assert_equal(below.est.memory_bytes, 7680 * MIB)
    # A host smaller than the minimum estimate cannot be sized at all.
    var tiny = _on_host(GIB)
    _expect(_ask_peak(GIB // 4, tiny), Fallback.OverCap)


def test_a_hint_never_reaches_the_host() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = _on_host(8 * GIB)
    for _ in range(5):
        _ = s.observe(k, _success(GIB), DAY, b)
    _expect(_ask(s, k, DAY, b, Hint(8 * GIB, None)), Fallback.OverCap)
    _expect(_ask(s, k, DAY, b, Hint(12 * GIB, None)), Fallback.OverCap)
    var just_under = _ask(s, k, DAY, b, Hint(8 * GIB - 1, None))
    assert_true(just_under.ok)
    assert_equal(just_under.est.memory_bytes, 8 * GIB - 1)


def test_a_hint_is_never_lowered() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(500 * MIB), 5)
    var b = Bounds.default()
    var est = _ask(s, k, DAY, b, Hint(12 * GIB, UInt32(4000))).est
    assert_equal(est.memory_bytes, 12 * GIB)
    assert_equal(est.cpu_millis, UInt32(4000))
    est = _ask(s, k, DAY, b, Hint(512 * MIB, UInt32(500))).est
    # The key has no CPU sample, so it is counted at the cold cost; the hint of
    # 500 m is below it.
    assert_equal(est.memory_bytes, GIB)
    assert_equal(est.cpu_millis, COLD_CPU_MILLIS)
    assert_equal(_ask(s, k, DAY, b, Hint()).est.memory_bytes, GIB)


def _batch(par: UInt64, pressure: Optional[UInt16], times: Int) -> _Batch:
    return _Batch(par, pressure, times)


def test_a_pressured_sample_below_the_estimate_is_dropped() raises:
    var b = Bounds.default()
    # The key learned 4 cores on quiet nodes; 1-core samples under pressure do
    # not lower it.
    var pressures: List[Optional[UInt16]] = [
        Optional[UInt16](500), Optional[UInt16](), Optional[UInt16](CPU_PRESSURE_MAX_PERMILLE)
    ]
    for i in range(3):
        var runs: List[_Batch] = [
            _batch(4000, UInt16(0), 32), _batch(1000, pressures[i], 32)
        ]
        assert_equal(_cpu_of(runs, b), UInt32(4000))
    # The same samples on a quiet node do lower it.
    var quiet: List[_Batch] = [
        _batch(4000, UInt16(0), 32),
        _batch(1000, CPU_PRESSURE_MAX_PERMILLE - 1, 32),
    ]
    assert_equal(_cpu_of(quiet, b), UInt32(1000))
    var s = Summaries()
    var k = _linux(1)
    _feed_on(s, k, _busy(4000, UInt16(0)), 3, DAY)
    var seen = s.observe(k, _busy(1000, UInt16(500)), DAY, b)
    assert_equal(seen.cpu, CpuSample.Dropped)
    assert_false(Bool(seen.memory))
    # Equal to the estimate is not above it.
    seen = s.observe(k, _busy(4000, None), DAY, b)
    assert_equal(seen.cpu, CpuSample.Dropped)
    assert_false(seen.cpu.entered())


def test_a_pressured_sample_above_the_estimate_raises_it() raises:
    var b = Bounds.default()
    var runs: List[_Batch] = [_batch(1000, UInt16(0), 32), _batch(3000, UInt16(500), 32)]
    assert_equal(_cpu_of(runs, b), UInt32(3000))
    var s = Summaries()
    var k = _linux(1)
    _feed_on(s, k, _busy(1000, UInt16(0)), 3, DAY)
    var seen = s.observe(k, _busy(1250, UInt16(900)), DAY, b)
    assert_equal(seen.cpu, CpuSample.Raised)
    assert_true(seen.cpu.entered())
    # A quiet sample is Kept, not Raised, even when it is larger.
    seen = s.observe(k, _busy(2000, UInt16(0)), DAY, b)
    assert_equal(seen.cpu, CpuSample.Kept)


def test_an_unknown_pressure_sample_is_kept_only_above_the_estimate() raises:
    var b = Bounds.default()
    # Above the estimate: kept.
    var above: List[_Batch] = [_batch(2000, UInt16(0), 32), _batch(3000, None, 32)]
    assert_equal(_cpu_of(above, b), UInt32(3000))
    # Below the estimate: dropped.
    var below: List[_Batch] = [_batch(2000, UInt16(0), 32), _batch(1000, None, 32)]
    assert_equal(_cpu_of(below, b), UInt32(2000))
    var s = Summaries()
    var k = _linux(1)
    _feed_on(s, k, _busy(2000, UInt16(0)), 3, DAY)
    assert_equal(s.observe(k, _busy(3000, None), DAY, b).cpu, CpuSample.Raised)
    assert_equal(s.observe(k, _busy(500, None), DAY, b).cpu, CpuSample.Dropped)


def test_a_key_with_no_estimate_compares_with_the_cold_cost() raises:
    var b = Bounds.default()
    assert_equal(COLD_CPU_MILLIS, UInt32(2000))
    var k = _linux(1)
    var s = Summaries()
    var at = s.observe(k, _busy(UInt64(COLD_CPU_MILLIS), UInt16(900)), DAY, b)
    assert_equal(at.cpu, CpuSample.Dropped)
    var below = s.observe(k, _busy(300, None), DAY, b)
    assert_equal(below.cpu, CpuSample.Dropped)
    assert_false(_summary(s, k).has_cpu_sample())
    assert_equal(_estimate(s, k).est.cpu_millis, COLD_CPU_MILLIS)
    var above = s.observe(k, _busy(2001, UInt16(900)), DAY, b)
    assert_equal(above.cpu, CpuSample.Raised)
    assert_true(_summary(s, k).has_cpu_sample())
    # The cold cost is within the node: on a node of 1 core, 1500 m exceeds it.
    var small = b
    small.node_cpu_millis = 1000
    assert_equal(s.observe(_linux(2), _busy(1001, None), DAY, small).cpu, CpuSample.Raised)
    assert_equal(s.observe(_linux(3), _busy(1000, None), DAY, small).cpu, CpuSample.Dropped)


def test_cpu_counters_count_each_case() raises:
    var b = Bounds.default()
    var s = Summaries()
    assert_true(s.cpu_counts() == CpuCounts())
    var k = _linux(1)
    # Dropped (cold 2000).
    _ = s.observe(k, _busy(300, UInt16(900)), DAY, b)
    # The key and its L2.
    assert_equal(s.unsampled_keys(), 2)
    # Kept twice.
    _ = s.observe(k, _busy(1000, UInt16(0)), DAY, b)
    _ = s.observe(k, _busy(1000, UInt16(0)), DAY, b)
    # Kept under pressure.
    _ = s.observe(k, _busy(3000, None), DAY, b)
    # Dropped.
    _ = s.observe(k, _busy(100, None), DAY, b)
    # No CPU time: not counted.
    _ = s.observe(k, _success(GIB), DAY, b)
    assert_true(s.cpu_counts() == CpuCounts(2, 1, 2))
    assert_equal(s.unsampled_keys(), 0)
    _ = s.observe(_linux(2), _success(GIB), DAY, b)
    # The new key; its L2 is already sampled.
    assert_equal(s.unsampled_keys(), 1)
    var failed = _busy(4000, UInt16(0))
    failed.outcome = Outcome.Failed
    assert_equal(s.observe(k, failed, DAY, b).cpu, CpuSample.Skipped)
    var short = _busy(4000, UInt16(0))
    short.wall_us = 10
    assert_equal(s.observe(k, short, DAY, b).cpu, CpuSample.Skipped)
    assert_equal(s.cpu_counts().kept, UInt64(2))


def test_cpu_is_the_p50_of_the_recent_samples() raises:
    var b = Bounds.default()
    var q = UInt16(0)
    # 32 samples: the median is the 16th smallest.
    assert_equal(_cpu_of([_batch(1500, q, 16), _batch(4000, q, 16)], b), UInt32(1500))
    assert_equal(_cpu_of([_batch(1500, q, 15), _batch(4000, q, 17)], b), UInt32(4000))
    # A burst of heavy runs in a light key does not move the booking.
    assert_equal(_cpu_of([_batch(1500, q, 29), _batch(4000, q, 3)], b), UInt32(1500))
    # Few samples: 2 are ranked 1st (the lower), 3 are ranked 2nd (the middle).
    assert_equal(_cpu_of([_batch(1000, q, 1), _batch(4000, q, 1)], b), UInt32(1000))
    assert_equal(
        _cpu_of([_batch(1000, q, 1), _batch(4000, q, 1), _batch(2000, q, 1)], b),
        UInt32(2000),
    )
    # Only the last 32 count: 32 heavy samples are replaced by 32 light ones.
    assert_equal(_cpu_of([_batch(4000, q, 32), _batch(1000, q, 32)], b), UInt32(1000))


def test_a_light_key_costs_half_a_core() raises:
    var b = Bounds.default()
    var q = UInt16(0)
    assert_equal(_cpu_of([_batch(300, q, 10)], b), UInt32(500))
    assert_equal(_cpu_of([_batch(250, q, 10)], b), UInt32(250))
    assert_equal(_cpu_of([_batch(251, q, 10)], b), UInt32(500))


def test_cpu_is_rounded_up_and_clamped() raises:
    var b = Bounds.default()
    var q = UInt16(0)
    assert_equal(_cpu_of([_batch(1501, q, 10)], b), UInt32(1750))
    assert_equal(_cpu_of([_batch(1750, q, 10)], b), UInt32(1750))
    assert_equal(_cpu_of([_batch(200, q, 10)], b), CPU_MIN_MILLIS)
    assert_equal(CPU_MIN_MILLIS, UInt32(250))
    assert_equal(_cpu_of([_batch(1, q, 10)], b), UInt32(250))
    var small = b
    small.node_cpu_millis = 16000
    assert_equal(_cpu_of([_batch(64000, q, 10)], small), UInt32(16000))
    var tiny = b
    tiny.node_cpu_millis = 500
    assert_equal(_cpu_of([_batch(64000, q, 10)], tiny), UInt32(500))


def main() raises:
    test_golden_window_formula()
    test_an_exact_multiple_is_not_rounded_further()
    test_one_high_sample_raises_the_estimate_and_lapses_after_the_span()
    test_a_new_maximum_raises_at_once()
    test_n_below_n_min_never_lowers_below_the_default()
    test_few_samples_can_raise()
    test_a_failed_non_oom_run_is_not_a_sample()
    test_a_success_needs_a_trusted_measurement()
    test_a_zero_field_never_changes_the_estimate()
    test_a_success_that_reached_its_booking_books_a_step_above_it()
    test_a_key_held_at_its_booking_books_a_step_above_it_and_stays_there()
    test_a_key_that_needs_10_gib_from_7_75_is_held_on_two_runs_and_fits_on_the_third()
    test_a_closed_loop_climbs_until_the_key_fits_and_then_settles()
    test_a_key_held_at_its_booking_near_the_host_stops_at_the_host()
    test_a_kill_sample_is_at_least_the_booking_it_died_at()
    test_a_kill_with_nothing_booked_or_measured_is_ignored()
    test_a_kill_is_a_censored_sample()
    test_the_kill_sample_is_the_larger_of_use_and_limit()
    test_a_mixed_key_is_never_lowered_and_raised_only_by_kills()
    test_the_mixed_boundary_is_exact()
    test_bases_never_mix()
    test_instances_and_platforms_never_mix()
    test_the_levels_answer_in_order()
    test_a_shape_floor_applies_to_every_configuration()
    test_a_floor_stays_strictly_below_the_host()
    test_an_estimate_reaching_the_host_is_over_cap()
    test_a_hint_never_reaches_the_host()
    test_a_hint_is_never_lowered()
    test_a_pressured_sample_below_the_estimate_is_dropped()
    test_a_pressured_sample_above_the_estimate_raises_it()
    test_an_unknown_pressure_sample_is_kept_only_above_the_estimate()
    test_a_key_with_no_estimate_compares_with_the_cold_cost()
    test_cpu_counters_count_each_case()
    test_cpu_is_the_p50_of_the_recent_samples()
    test_a_light_key_costs_half_a_core()
    test_cpu_is_rounded_up_and_clamped()
    print("test_memory: PASS")
