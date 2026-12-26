# =============================================================================
# test_cpu.mojo: CPU samples from runs held at a ceiling, mixed keys' memory,
# and the memory a key's largest samples ask for.
#
# The ported tests of crates/js-sizing/src/tests/cpu.rs:
# a_held_sample_at_or_below_the_estimate_is_dropped_and_cannot_lower_it,
# a_held_sample_above_the_estimate_raises_it,
# a_held_quiet_sample_is_still_only_a_lower_bound,
# a_ring_of_250m_samples_takes_the_real_use_within_seventeen_unheld_runs,
# a_mixed_key_is_booked_at_its_own_largest_peak_when_that_is_above_the_default,
# peak_memory_is_none_without_a_sample_and_one_sample_answers,
# peak_memory_ignores_the_mixed_rule_and_the_default,
# peak_memory_includes_held_samples_and_the_floor,
# peak_memory_takes_the_larger_of_the_levels, peak_memory_is_none_for_a_stale_key,
# cpu_answers_from_one_sample_and_not_without_one_or_when_stale and
# peak_memory_of_a_key_without_a_configuration_is_its_own.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    CpuSample,
    Day,
    Estimate,
    Fallback,
    GIB,
    Hint,
    Instance,
    Key,
    Level,
    MIB,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    COLD_CPU_MILLIS,
    MIN_MEMORY,
    STALE_DAYS,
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


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def _some32(found: Optional[UInt32], value: UInt32) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def _held(par: UInt64, pressure: Optional[UInt16]) -> Run:
    """A run whose CPU was held at a ceiling: `par` millicores is the mean it
    reached."""
    var run = _busy(par, pressure)
    run.cpu_held = True
    return run^


def _cpu_estimate(s: Summaries, k: Key) raises -> UInt32:
    var answer = _estimate(s, k)
    assert_true(answer.ok)
    return answer.est.cpu_millis


def test_a_held_sample_at_or_below_the_estimate_is_dropped_and_cannot_lower_it() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _busy(4000, UInt16(0)), 32)
    var pars: List[UInt64] = [1000, 4000]
    for i in range(2):
        var seen = s.observe(k, _held(pars[i], UInt16(0)), DAY, Bounds.default())
        assert_equal(seen.cpu, CpuSample.Dropped)
        assert_false(seen.cpu.entered())
    _feed(s, k, _held(1000, UInt16(0)), 64)
    assert_equal(_cpu_estimate(s, k), UInt32(4000))


def test_a_held_sample_above_the_estimate_raises_it() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _busy(1000, UInt16(0)), 32)
    var seen = s.observe(k, _held(3000, UInt16(0)), DAY, Bounds.default())
    assert_equal(seen.cpu, CpuSample.Raised)
    assert_true(seen.cpu.entered())
    _feed(s, k, _held(3000, UInt16(0)), 31)
    assert_equal(_cpu_estimate(s, k), UInt32(3000))


def test_a_held_quiet_sample_is_still_only_a_lower_bound() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    var seen = s.observe(k, _held(UInt64(COLD_CPU_MILLIS), UInt16(0)), DAY, b)
    assert_equal(seen.cpu, CpuSample.Dropped)
    assert_false(_summary(s, k).has_cpu_sample())
    # The same run unheld is kept.
    seen = s.observe(k, _busy(UInt64(COLD_CPU_MILLIS), UInt16(0)), DAY, b)
    assert_equal(seen.cpu, CpuSample.Kept)


def test_a_ring_of_250m_samples_takes_the_real_use_within_seventeen_unheld_runs() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _busy(250, UInt16(0)), 32)
    assert_equal(_cpu_estimate(s, k), UInt32(250))
    for _ in range(16):
        _feed(s, k, _held(250, UInt16(0)), 1)
        _feed(s, k, _busy(1000, UInt16(0)), 1)
    # Sixteen runs are not yet the P50.
    assert_equal(_cpu_estimate(s, k), UInt32(250))
    _feed(s, k, _busy(1000, UInt16(0)), 1)
    # The seventeenth run is.
    assert_equal(_cpu_estimate(s, k), UInt32(1000))


def test_a_mixed_key_is_booked_at_its_own_largest_peak_when_that_is_above_the_default() raises:
    var k = _linux(1)
    var s = Summaries()
    _feed(s, k, _success(500 * MIB), 10)
    _feed(s, k, _success(3 * GIB + GIB // 2), 1)
    assert_true(_summary(s, k).mixed())
    assert_equal(_memory(s, k), 4 * GIB + GIB // 2)

    var t = Summaries()
    _feed(t, k, _success(500 * MIB), 10)
    _feed(t, k, _success(5 * GIB // 2), 1)
    assert_true(_summary(t, k).mixed())
    # Its sized 3.25 GiB is under the default.
    assert_equal(_memory(t, k), 4 * GIB)


def _peak(s: Summaries, k: Key) -> Optional[UInt64]:
    return s.peak_memory(k, DAY, Bounds.default())


def test_peak_memory_is_none_without_a_sample_and_one_sample_answers() raises:
    var s = Summaries()
    var k = _linux(1)
    assert_false(Bool(_peak(s, k)))
    _feed(s, k, _success(3 * GIB), 1)
    # 3 GiB x 1.2 + 128 MiB = 3.725 GiB, rounded up to 3.75 GiB.
    assert_true(_some(_peak(s, k), 3 * GIB + 3 * GIB // 4))
    # One sample is no estimate.
    _expect(_estimate(s, k), Fallback.Cold)
    var small = Summaries()
    _feed(small, k, _success(100 * MIB), 1)
    assert_true(_some(_peak(small, k), MIN_MEMORY))


def test_peak_memory_ignores_the_mixed_rule_and_the_default() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(500 * MIB), 10)
    _feed(s, k, _success(5 * GIB // 2), 1)
    assert_true(_summary(s, k).mixed())
    assert_equal(_memory(s, k), 4 * GIB)
    assert_true(_some(_peak(s, k), 3 * GIB + GIB // 4))


def test_peak_memory_includes_held_samples_and_the_floor() raises:
    var s = Summaries()
    var k = _linux(1)
    var at_limit = _success(3 * GIB)
    at_limit.limit_hits = 1
    at_limit.booked_memory_bytes = 3 * GIB
    _feed(s, k, at_limit, 2)
    # The held limit with the margin.
    assert_true(_some(_peak(s, k), 3840 * MIB))
    _ = s.observe(k, _heavy_kill(), DAY, Bounds.default())
    # The floor is above the sized peak.
    assert_true(_some(_peak(s, k), 16 * GIB))


def test_peak_memory_takes_the_larger_of_the_levels() raises:
    var s = Summaries()
    _feed(s, _linux(1), _success(500 * MIB), 3)
    _feed(s, _linux(2), _success(3 * GIB), 1)
    # L1 of config 1 alone would be 1 GiB; L2 (3.75 GiB) is larger.
    assert_true(_some(_peak(s, _linux(1)), 3 * GIB + 3 * GIB // 4))
    assert_true(_some(_peak(s, _linux(2)), 3 * GIB + 3 * GIB // 4))


def test_peak_memory_is_none_for_a_stale_key() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(GIB), 3)
    assert_true(Bool(_peak(s, k)))
    var later = Day(DAY.value + STALE_DAYS + 1)
    assert_false(Bool(s.peak_memory(k, later, Bounds.default())))


def test_cpu_answers_from_one_sample_and_not_without_one_or_when_stale() raises:
    var s = Summaries()
    var k = _linux(1)
    var bounds = Bounds.default()
    assert_false(Bool(s.cpu(k, DAY, bounds)))
    _feed(s, k, _success(GIB), 1)
    # A run with no CPU time.
    assert_false(Bool(s.cpu(k, DAY, bounds)))
    _feed(s, k, _busy(1300, UInt16(0)), 1)
    assert_equal(_estimate(s, k).est.cpu_millis, UInt32(1500))
    var other = _linux(2)
    _feed(s, other, _busy(700, UInt16(0)), 1)
    # Its own level first.
    assert_true(_some32(s.cpu(other, DAY, bounds), 750))
    var unseen = _linux(3)
    # Then L2, which holds both: the median of 700 m and 1300 m is the lower,
    # 700 m.
    assert_true(_some32(s.cpu(unseen, DAY, bounds), 750))
    var lone = _key(Basis.Cgroup, None)
    var t = Summaries()
    _feed(t, lone, _busy(700, UInt16(0)), 1)
    assert_true(_some32(t.cpu(lone, DAY, bounds), 750))
    _expect(_estimate(t, lone), Fallback.Cold)
    var late = Day(DAY.value + STALE_DAYS + 1)
    assert_false(Bool(t.cpu(lone, late, bounds)))


def test_peak_memory_of_a_key_without_a_configuration_is_its_own() raises:
    var s = Summaries()
    var lone = _key(Basis.Cgroup, None)
    var bounds = Bounds.default()
    assert_false(Bool(s.peak_memory(lone, DAY, bounds)))
    _feed(s, lone, _success(3 * GIB), 1)
    assert_true(_some(s.peak_memory(lone, DAY, bounds), 15 * 256 * MIB))


def main() raises:
    test_a_held_sample_at_or_below_the_estimate_is_dropped_and_cannot_lower_it()
    test_a_held_sample_above_the_estimate_raises_it()
    test_a_held_quiet_sample_is_still_only_a_lower_bound()
    test_a_ring_of_250m_samples_takes_the_real_use_within_seventeen_unheld_runs()
    test_a_mixed_key_is_booked_at_its_own_largest_peak_when_that_is_above_the_default()
    test_peak_memory_is_none_without_a_sample_and_one_sample_answers()
    test_peak_memory_ignores_the_mixed_rule_and_the_default()
    test_peak_memory_includes_held_samples_and_the_floor()
    test_peak_memory_takes_the_larger_of_the_levels()
    test_peak_memory_is_none_for_a_stale_key()
    test_cpu_answers_from_one_sample_and_not_without_one_or_when_stale()
    test_peak_memory_of_a_key_without_a_configuration_is_its_own()
    print("test_cpu: PASS")
