# =============================================================================
# test_memory_mean.mojo: the mean charge (section 1 of the memory host charge
# design): a job's mean row by run over the kept runs that reached its age, with
# its own report carried ahead by the share of them still running
# (`MemoryCurve.mean_charge`), and the flat figure, the plain mean of a key's
# last 32 memory samples (`Summaries.mean_memory`), and the most they measured
# (`Summaries.max_memory`). None has a margin.
#
# The ported tests of crates/js-sizing/src/tests/memory_mean.rs:
# two_kept_runs_are_charged_their_weighted_mean_with_no_margin,
# an_ended_run_counts_nothing_and_a_run_short_of_the_job_s_age_is_left_out,
# a_slot_that_covers_two_ages_takes_their_mean,
# a_report_is_carried_ahead_by_the_share_of_runs_still_running,
# a_job_past_every_kept_run_has_no_mean_row,
# runs_too_old_to_weigh_anything_count_alike,
# a_job_in_its_tail_is_charged_what_the_runs_held_in_its_span,
# the_flat_figure_is_the_mean_of_the_ring,
# the_flat_figure_reads_the_last_32_samples,
# the_flat_figure_reads_the_first_level_that_holds_a_sample,
# the_most_measured_is_the_largest_sample_of_the_ring and
# the_most_measured_reads_the_last_32_samples_of_the_first_level.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    GIB,
    HALF_LIFE_MS,
    Instance,
    Key,
    MEMORY_SLOTS,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Outcome,
    PlatformClass,
    Profile,
    Run,
    RunSeries,
    Shape,
    Summaries,
    TailSpans,
)

# When the runs of these tests end unless a test says otherwise, and when every
# profile is read.
comptime E: UInt64 = 10 * HALF_LIFE_MS
comptime DAY = Day(100)


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _held(secs: Int, mib: UInt32) -> List[UInt32]:
    """`secs` one-second points of `mib`."""
    var out = List[UInt32]()
    for _ in range(secs):
        out.append(mib)
    return out^


def _cat(*parts: List[UInt32]) -> List[UInt32]:
    var out = List[UInt32]()
    for i in range(len(parts)):
        for k in range(len(parts[i])):
            out.append(parts[i][k])
    return out^


def _learn(mut p: Profile, points: List[UInt32], ended_ms: UInt64):
    """One clean run of `points` ending at `ended_ms`."""
    _ = p.check_and_learn(_pts(points), ended_ms, True)


def _curve_at(p: Profile, at_ms: UInt64) -> MemoryCurve:
    """The curve of `p` read at `at_ms`, from its first kept run, for a class
    booked flat at 4 GiB."""
    var found = MemoryCurve.from_first_run(p, TailSpans(), 4 * GIB, at_ms)
    return found.take()


def _row_is(got: Optional[List[UInt64]], *parts: Int) raises -> Bool:
    """Whether `got` is the row given as runs of slots, `count, bytes` pairs
    flattened, in order (bytes in MiB), with 0 from there to the last of the
    `MEMORY_SLOTS` slots."""
    if not got:
        return False
    var row = got.value().copy()
    if len(row) != MEMORY_SLOTS:
        return False
    var want = List[UInt64]()
    var i = 0
    while i + 1 < len(parts):
        for _ in range(parts[i]):
            want.append(UInt64(parts[i + 1]) * MIB)
        i += 2
    for s in range(MEMORY_SLOTS):
        var expected = UInt64(0)
        if s < len(want):
            expected = want[s]
        if row[s] != expected:
            return False
    return True


def test_two_kept_runs_are_charged_their_weighted_mean_with_no_margin() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, _held(20, 4000), E - HALF_LIFE_MS)
    _learn(p, _held(20, 1000), E)
    var c = _curve_at(p, E)
    assert_true(_row_is(c.mean_charge(0, None), 10, 2000))


def test_an_ended_run_counts_nothing_and_a_run_short_of_the_job_s_age_is_left_out() raises:
    var p = Profile(MEMORY_UNIT)
    for _ in range(2):
        _learn(p, _held(10, 1200), E)
    for _ in range(2):
        _learn(p, _held(40, 1200), E)
    var c = _curve_at(p, E)
    assert_true(_row_is(c.mean_charge(0, None), 5, 1200, 15, 600))
    assert_true(_row_is(c.mean_charge(20000, None), 10, 1200))


def test_a_slot_that_covers_two_ages_takes_their_mean() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, _cat(_held(10, 1000), _held(10, 3000)), E)
    var c = _curve_at(p, E)
    assert_true(_row_is(c.mean_charge(1000, None), 4, 1000, 1, 2000, 4, 3000, 1, 1500))


def test_a_report_is_carried_ahead_by_the_share_of_runs_still_running() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, _held(20, 1024), E)
    _learn(p, _held(60, 1024), E)
    var c = _curve_at(p, E)
    assert_true(_row_is(c.mean_charge(10000, Optional[UInt64](3 * GIB)), 5, 3072, 20, 1536))
    assert_true(_row_is(c.mean_charge(10000, Optional[UInt64](100 * MIB)), 5, 1024, 20, 512))
    assert_true(_row_is(c.mean_charge(10000, None), 5, 1024, 20, 512))


def test_a_job_past_every_kept_run_has_no_mean_row() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, _held(60, 1024), E)
    var c = _curve_at(p, E)
    assert_false(Bool(c.mean_charge(70000, Optional[UInt64](GIB))))


def test_runs_too_old_to_weigh_anything_count_alike() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, _held(10, 1000), E)
    _learn(p, _held(10, 3000), E)
    var c = _curve_at(p, E + 40 * HALF_LIFE_MS)
    assert_true(_row_is(c.mean_charge(0, None), 5, 2000))


def test_a_job_in_its_tail_is_charged_what_the_runs_held_in_its_span() raises:
    var p = Profile(MEMORY_UNIT)
    _learn(p, _cat(_held(128, 1000), _held(32, 2000)), E)
    var c = _curve_at(p, E)
    assert_true(_row_is(c.mean_charge(130000, None), 15, 2000))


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


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    return Bool(found) and found.value() == value


def test_the_flat_figure_is_the_mean_of_the_ring() raises:
    var k = _linux(1)
    var s = Summaries()
    _feed(s, k, GIB, 1)
    _feed(s, k, 2 * GIB, 1)
    _feed(s, k, 6 * GIB, 1)
    assert_true(_some(s.mean_memory(k, DAY), 3 * GIB))
    var small = Summaries()
    _feed(small, k, 100 * MIB, 1)
    assert_true(_some(small.mean_memory(k, DAY), 100 * MIB))
    assert_false(Bool(Summaries().mean_memory(k, DAY)))


def test_the_flat_figure_reads_the_last_32_samples() raises:
    var k = _linux(1)
    var s = Summaries()
    _feed(s, k, 8 * GIB, 32)
    _feed(s, k, GIB, 32)
    assert_true(_some(s.mean_memory(k, DAY), GIB))


def test_the_flat_figure_reads_the_first_level_that_holds_a_sample() raises:
    var s = Summaries()
    _feed(s, _linux(1), GIB, 1)
    _feed(s, _linux(2), 3 * GIB, 1)
    assert_true(_some(s.mean_memory(_linux(1), DAY), GIB))
    assert_true(_some(s.mean_memory(_linux(2), DAY), 3 * GIB))
    var l2 = _key(Basis.Cgroup, None)
    assert_true(_some(s.mean_memory(l2, DAY), 2 * GIB))


def test_the_most_measured_is_the_largest_sample_of_the_ring() raises:
    var k = _linux(1)
    var s = Summaries()
    _feed(s, k, GIB, 1)
    _feed(s, k, 6 * GIB, 1)
    _feed(s, k, 2 * GIB, 1)
    assert_true(_some(s.max_memory(k, DAY), 6 * GIB))
    var small = Summaries()
    _feed(small, k, 100 * MIB, 1)
    assert_true(_some(small.max_memory(k, DAY), 100 * MIB))
    assert_false(Bool(Summaries().max_memory(k, DAY)))


def test_the_most_measured_reads_the_last_32_samples_of_the_first_level() raises:
    var k = _linux(1)
    var s = Summaries()
    _feed(s, k, 8 * GIB, 32)
    _feed(s, k, GIB, 32)
    assert_true(_some(s.max_memory(k, DAY), GIB))
    var levels = Summaries()
    _feed(levels, _linux(1), GIB, 1)
    _feed(levels, _linux(2), 3 * GIB, 1)
    assert_true(_some(levels.max_memory(_linux(1), DAY), GIB))
    assert_true(_some(levels.max_memory(_key(Basis.Cgroup, None), DAY), 3 * GIB))


def main() raises:
    test_two_kept_runs_are_charged_their_weighted_mean_with_no_margin()
    test_an_ended_run_counts_nothing_and_a_run_short_of_the_job_s_age_is_left_out()
    test_a_slot_that_covers_two_ages_takes_their_mean()
    test_a_report_is_carried_ahead_by_the_share_of_runs_still_running()
    test_a_job_past_every_kept_run_has_no_mean_row()
    test_runs_too_old_to_weigh_anything_count_alike()
    test_a_job_in_its_tail_is_charged_what_the_runs_held_in_its_span()
    test_the_flat_figure_is_the_mean_of_the_ring()
    test_the_flat_figure_reads_the_last_32_samples()
    test_the_flat_figure_reads_the_first_level_that_holds_a_sample()
    test_the_most_measured_is_the_largest_sample_of_the_ring()
    test_the_most_measured_reads_the_last_32_samples_of_the_first_level()
    print("test_memory_mean: PASS")
