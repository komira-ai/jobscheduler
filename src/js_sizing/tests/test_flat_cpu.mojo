# =============================================================================
# test_flat_cpu.mojo: the flat CPU figure a curve host charges a class with no
# run: `Summary.curve_cpu_millis`.
#
# The ported tests of crates/js-sizing/src/tests/flat_cpu.rs:
# the_flat_cpu_of_a_curve_host_is_the_median_of_the_run_means_unrounded and
# the_flat_cpu_of_a_key_comes_from_its_first_fresh_level_with_a_cpu_sample.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    GIB,
    Instance,
    Key,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    COLD_CPU_MILLIS,
    CPU_MIN_MILLIS,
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


def _some32(found: Optional[UInt32], value: UInt32) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def test_the_flat_cpu_of_a_curve_host_is_the_median_of_the_run_means_unrounded() raises:
    var b = Bounds.default()
    var summary = Summary(Basis.Cgroup, DAY)
    assert_equal(summary.curve_cpu_millis(b), COLD_CPU_MILLIS)
    var small = Bounds.default()
    small.node_cpu_millis = 1000
    assert_equal(summary.curve_cpu_millis(small), UInt32(1000))
    var pars: List[UInt64] = [13, 10, 11]
    for i in range(3):
        _ = summary.observe(_busy(pars[i], UInt16(0)), DAY, b)
    assert_equal(summary.curve_cpu_millis(b), UInt32(11))
    # The stored booking keeps its step.
    assert_equal(summary.cpu(b), CPU_MIN_MILLIS)

    var peaky = Summary(Basis.Cgroup, DAY)
    var run = _busy(1000, UInt16(0))
    run.cpu_peak_millis = UInt32(40000)
    for _ in range(32):
        _ = peaky.observe(run, DAY, b)
    assert_equal(peaky.curve_cpu_millis(b), UInt32(1000))
    # The stored booking books the 90th percentile of peaks.
    assert_equal(peaky.cpu(b), UInt32(40000))


def test_the_flat_cpu_of_a_key_comes_from_its_first_fresh_level_with_a_cpu_sample() raises:
    var s = Summaries()
    var k = _linux(1)
    var other = _linux(2)
    var unseen = _linux(3)
    var bounds = Bounds.default()
    assert_false(Bool(s.curve_cpu_millis(k, DAY, bounds)))
    _feed(s, k, _success(GIB), 1)
    # A run with no CPU time.
    assert_false(Bool(s.curve_cpu_millis(k, DAY, bounds)))
    _feed(s, k, _busy(1300, UInt16(0)), 1)
    _feed(s, other, _busy(700, UInt16(0)), 1)
    assert_true(_some32(s.curve_cpu_millis(other, DAY, bounds), 700))
    assert_true(_some32(s.curve_cpu_millis(unseen, DAY, bounds), 700))
    var lone = _key(Basis.Cgroup, None)
    var t = Summaries()
    _feed(t, lone, _busy(700, UInt16(0)), 1)
    assert_true(_some32(t.curve_cpu_millis(lone, DAY, bounds), 700))
    var late = Day(DAY.value + STALE_DAYS + 1)
    assert_false(Bool(t.curve_cpu_millis(lone, late, bounds)))


def main() raises:
    test_the_flat_cpu_of_a_curve_host_is_the_median_of_the_run_means_unrounded()
    test_the_flat_cpu_of_a_key_comes_from_its_first_fresh_level_with_a_cpu_sample()
    print("test_flat_cpu: PASS")
