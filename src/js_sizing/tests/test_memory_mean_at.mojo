# =============================================================================
# test_memory_mean_at.mojo: the mean charge of section 1 of the memory host
# charge design: what a running job is charged at a slot ahead by the
# recency-weighted mean of its class's kept runs (`MemoryCurve.mean_charge_at`),
# and the flat figure where a class has no curve, the plain mean of its last 32
# memory samples (`Summaries.mean_memory`).
#
# The ported tests of crates/js-sizing/src/tests/memory_mean_at.rs:
# the_mean_charge_is_the_weighted_mean_with_ended_runs_at_zero_and_the_report_by_its_share,
# the_population_is_the_runs_that_reached_the_jobs_age,
# runs_weigh_by_the_age_of_their_end_and_count_alike_when_too_old_to_weigh,
# the_flat_figure_is_the_plain_mean_of_the_last_32_samples and
# the_flat_figure_reads_the_first_fresh_level.
# =============================================================================

from std.testing import assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    GIB,
    HALF_LIFE_MS,
    Instance,
    Key,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Outcome,
    PlatformClass,
    Profile,
    Run,
    RunSeries,
    STALE_DAYS,
    Shape,
    Summaries,
    TailSpans,
)

# When the runs of these tests end and when every curve is read.
comptime E: UInt64 = 100 * HALF_LIFE_MS
comptime DAY = Day(100)


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _learn(mut p: Profile, mib: UInt32, secs: Int, ended_ms: UInt64):
    """One clean run holding `mib` for `secs` seconds and ending at `ended_ms`."""
    var points = List[UInt32]()
    for _ in range(secs):
        points.append(mib)
    _ = p.check_and_learn(_pts(points), ended_ms, True)


def _curve(p: Profile, at_ms: UInt64) -> MemoryCurve:
    """The curve of `p` read at `at_ms`, for a class booked flat at 1 GiB (below
    every figure here, which the mean charge never caps)."""
    var found = MemoryCurve.from_first_run(p, TailSpans(), GIB, at_ms)
    return found.take()


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    return Bool(found) and found.value() == value


def test_the_mean_charge_is_the_weighted_mean_with_ended_runs_at_zero_and_the_report_by_its_share() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, 1000, 10, E)
    _learn(p, 3000, 20, E)
    var c = _curve(p, E)
    assert_true(_some(c.mean_charge_at(0, 0, 0), 2000 * MIB))
    assert_true(_some(c.mean_charge_at(0, 0, 5), 1500 * MIB))
    assert_true(_some(c.mean_charge_at(0, 4000 * MIB, 5), 2000 * MIB))
    assert_true(_some(c.mean_charge_at(0, 4000 * MIB, 10), 0))
    assert_true(_some(c.mean_charge_at(1000, 0, 4), 1750 * MIB))
    assert_true(_some(c.mean_charge_at(1000, 4000 * MIB, 4), 3000 * MIB))
    assert_true(_some(c.mean_charge_at(0, 1000 * MIB, 0), 2000 * MIB))


def test_the_population_is_the_runs_that_reached_the_jobs_age() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, 1000, 10, E)
    _learn(p, 3000, 20, E)
    var c = _curve(p, E)
    assert_true(_some(c.mean_charge_at(12000, 0, 0), 3000 * MIB))
    assert_false(Bool(c.mean_charge_at(20000, 0, 0)))


def test_runs_weigh_by_the_age_of_their_end_and_count_alike_when_too_old_to_weigh() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, 1000, 10, E - HALF_LIFE_MS)
    _learn(p, 4000, 10, E)
    assert_true(_some(_curve(p, E).mean_charge_at(0, 0, 0), 3000 * MIB))
    var late = E + 100 * HALF_LIFE_MS
    assert_true(_some(_curve(p, late).mean_charge_at(0, 0, 0), 2500 * MIB))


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


def _feed(mut s: Summaries, key: Key, peak: UInt64, times: Int):
    for _ in range(times):
        _ = s.observe(key, _success(peak), DAY, Bounds.default())


def test_the_flat_figure_is_the_plain_mean_of_the_last_32_samples() raises:
    var s = Summaries()
    var k = _linux(1)
    assert_false(Bool(s.mean_memory(k, DAY)))
    _feed(s, k, GIB, 1)
    _feed(s, k, 2 * GIB, 1)
    _feed(s, k, 4 * GIB, 1)
    assert_true(_some(s.mean_memory(k, DAY), 7 * GIB // 3))
    var small = Summaries()
    _feed(small, k, 100 * MIB, 1)
    assert_true(_some(small.mean_memory(k, DAY), 100 * MIB))
    var grown = Summaries()
    _feed(grown, k, 500 * MIB, 40)
    _feed(grown, k, 3 * GIB, 32)
    assert_true(_some(grown.mean_memory(k, DAY), 3 * GIB))


def test_the_flat_figure_reads_the_first_fresh_level() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, GIB, 1)
    _feed(s, _linux(2), 3 * GIB, 1)
    assert_true(_some(s.mean_memory(k, DAY), GIB))
    assert_true(_some(s.mean_memory(_linux(3), DAY), 2 * GIB))
    var lone = _key(Basis.Cgroup, None)
    var t = Summaries()
    _feed(t, lone, 2 * GIB, 1)
    assert_true(_some(t.mean_memory(lone, DAY), 2 * GIB))
    var late = Day(DAY.value + UInt32(STALE_DAYS) + 1)
    assert_false(Bool(t.mean_memory(lone, late)))


def main() raises:
    test_the_mean_charge_is_the_weighted_mean_with_ended_runs_at_zero_and_the_report_by_its_share()
    test_the_population_is_the_runs_that_reached_the_jobs_age()
    test_runs_weigh_by_the_age_of_their_end_and_count_alike_when_too_old_to_weigh()
    test_the_flat_figure_is_the_plain_mean_of_the_last_32_samples()
    test_the_flat_figure_reads_the_first_fresh_level()
    print("test_memory_mean_at: PASS")
