# =============================================================================
# test_lower_bound.mojo: the lower bound of a run that ended for an outside
# reason (docs/design/sizing.md, "A run cancelled or lost"): a cancelled or lost
# run whose memory was measured gives its key its peak plus its swap peak, below
# the host, as the least its runs need (`Summaries.memory_lower_bound`), and
# nothing else: no sample, mean, estimate, CPU or life.
#
# The ported tests of crates/js-sizing/src/tests/lower_bound.rs:
# a_class_whose_one_run_was_cancelled_reads_its_peak_as_a_lower_bound,
# a_lost_run_with_a_measured_peak_gives_a_lower_bound_too,
# the_lower_bound_adds_the_swap_peak_and_stays_below_the_host,
# a_run_with_no_measured_peak_or_a_failed_run_gives_no_bound,
# a_bound_beside_samples_changes_none_of_their_figures,
# the_highest_measured_memory_is_the_larger_of_the_samples_and_the_bound,
# a_cancelled_run_teaches_no_cpu_and_no_life,
# a_bound_leaves_once_32_later_runs_gave_a_sample_or_a_bound,
# a_failed_run_does_not_age_a_bound and
# a_bound_is_read_from_the_first_fresh_level_and_leaves_with_its_samples.
#
# Differences from the Rust tests: the estimate is compared through the
# `_Answer` of `_estimate` (an estimate or the fallback raised).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    CpuCounts,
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
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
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


def _bare() -> Key:
    """The bare key of the class these tests feed."""
    return _key(Basis.Cgroup, None)


def _success(peak: UInt64) -> Run:
    """A success that used `peak`, booked high enough never to have touched its
    limit."""
    var booked = peak
    if booked < 4 * GIB:
        booked = 4 * GIB
    return Run(Outcome.Success, 2000000, peak, booked, None, 0, 0, 0, None, None, False)


def _ended(outcome: Outcome, peak: Optional[UInt64], swap: UInt64) -> Run:
    """A run of `outcome` that held `peak` (None: not measured) and swapped
    `swap`, for 90 s at a mean of two cores."""
    var run = _success(0)
    run.outcome = outcome
    run.wall_us = 90000000
    run.peak_memory_bytes = peak
    run.swap_peak_bytes = swap
    run.cpu_usage_us = 180000000
    run.node_cpu_pressure_permille = UInt16(0)
    return run^


def _cancelled(peak: UInt64) -> Run:
    """A cancelled run that held `peak` and did not swap."""
    return _ended(Outcome.Cancelled, peak, 0)


def _feed(mut s: Summaries, key: Key, run: Run, times: Int):
    for _ in range(times):
        _ = s.observe(key, run, DAY, Bounds.default())


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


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

    def same(self, other: Self) -> Bool:
        if self.ok != other.ok:
            return False
        if self.ok:
            return self.est == other.est
        return self.fallback == other.fallback


def _estimate(s: Summaries, key: Key) -> _Answer:
    try:
        return _Answer(True, Fallback.Missing, s.estimate(key, DAY, Bounds.default(), Hint()))
    except e:
        return _Answer(False, e, Estimate(0, 0, Level.L1, 0))


# Asserts a key whose only run was cancelled at a peak of 23,437 MiB reads that
# peak as its lower bound, exactly (no margin, step or least booking), and still
# has no sample: no mean, no peak figure, no estimate. Catches a cancelled run
# dropped as if the class had never run (no bound), a bound with the booking's
# margin (`1.2 x + 128 MiB`), and a cancelled run taken as a sample.
def test_a_class_whose_one_run_was_cancelled_reads_its_peak_as_a_lower_bound() raises:
    var s = Summaries()
    var peak = 23437 * MIB
    var observed = s.observe(_bare(), _cancelled(peak), DAY, Bounds.default())
    assert_true(Bool(observed.memory))
    assert_equal(observed.memory.value(), Discard.NotASample)
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), peak))
    assert_false(Bool(s.mean_memory(_bare(), DAY)))
    assert_false(Bool(s.peak_memory(_bare(), DAY, Bounds.default())))
    assert_equal(s.get(_bare()).value().samples(), 0)
    var answer = _estimate(s, _bare())
    assert_false(answer.ok)
    assert_equal(answer.fallback, Fallback.Cold)


# Asserts a lost run is read as a cancelled one is: its peak is the key's lower
# bound. Catches the bound taken from cancelled runs alone.
def test_a_lost_run_with_a_measured_peak_gives_a_lower_bound_too() raises:
    var s = Summaries()
    var lost = _ended(Outcome.Lost, 9 * GIB, 0)
    var observed = s.observe(_bare(), lost, DAY, Bounds.default())
    assert_equal(observed.memory.value(), Discard.NotASample)
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), 9 * GIB))


# Asserts the bound is the run's peak plus its swap peak, as a node-pressure
# kill's held sample is, and is kept a byte below the host when that sum reaches
# it, so a host of no memory gives none. Catches the swap left out (a run whose
# memory was pushed out reads short of its need), a bound that books a whole
# host, and a bound of 0 kept as one.
def test_the_lower_bound_adds_the_swap_peak_and_stays_below_the_host() raises:
    var s = Summaries()
    var swapped = _ended(Outcome.Cancelled, 20 * GIB, 3 * GIB)
    _ = s.observe(_bare(), swapped, DAY, Bounds.default())
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), 23 * GIB))
    var small = Bounds.default()
    small.host_memory = 16 * GIB
    var s2 = Summaries()
    _ = s2.observe(_bare(), swapped, DAY, small)
    assert_true(_some(s2.memory_lower_bound(_bare(), DAY), 16 * GIB - 1))
    var none = Bounds.default()
    none.host_memory = 1
    var s3 = Summaries()
    _ = s3.observe(_bare(), swapped, DAY, none)
    # A host of no memory.
    assert_false(Bool(s3.memory_lower_bound(_bare(), DAY)))


# Asserts a cancelled run with no measured peak, or a peak of 0 (zero is not a
# measurement), gives no bound, nor does a failed run whatever it held, which is
# still not a sample. Catches a bound of 0 read as one, a missing peak read as
# one, and failed runs taken as bounds.
def test_a_run_with_no_measured_peak_or_a_failed_run_gives_no_bound() raises:
    var runs = List[Run]()
    runs.append(_ended(Outcome.Cancelled, None, 0))
    runs.append(_ended(Outcome.Cancelled, UInt64(0), 2 * GIB))
    runs.append(_ended(Outcome.Lost, None, 0))
    runs.append(_ended(Outcome.Failed, 20 * GIB, 0))
    for i in range(len(runs)):
        var s = Summaries()
        var observed = s.observe(_bare(), runs[i], DAY, Bounds.default())
        assert_equal(observed.memory.value(), Discard.NotASample)
        assert_false(Bool(s.memory_lower_bound(_bare(), DAY)))


# Asserts a class with samples keeps every figure of them whatever bound beside
# them: three successes of 2 GiB and a cancelled run at 24 GiB have the mean, the
# peak figure and the estimate of the three successes alone, and read 24 GiB as
# their bound; a cancelled run below the samples (1 GiB) changes nothing of them
# either. Catches a bound counted as a sample (the mean of 2, 2, 2 and 24 GiB is
# 7.5 GiB) or as a held sample (the peak figure would follow it).
def test_a_bound_beside_samples_changes_none_of_their_figures() raises:
    var bounds = Bounds.default()
    var plain = Summaries()
    _feed(plain, _bare(), _success(2 * GIB), 3)
    var which = List[UInt64]()
    which.append(24 * GIB)
    which.append(GIB)
    for i in range(len(which)):
        var bound = which[i]
        var s = Summaries()
        _feed(s, _bare(), _success(2 * GIB), 2)
        _feed(s, _bare(), _cancelled(bound), 1)
        _feed(s, _bare(), _success(2 * GIB), 1)
        assert_true(_some(s.memory_lower_bound(_bare(), DAY), bound))
        assert_true(_some(s.mean_memory(_bare(), DAY), 2 * GIB))
        var peak = s.peak_memory(_bare(), DAY, bounds)
        var plain_peak = plain.peak_memory(_bare(), DAY, bounds)
        assert_true(Bool(peak) and Bool(plain_peak) and peak.value() == plain_peak.value())
        var median = s.median_memory(_bare(), DAY, bounds)
        var plain_median = plain.median_memory(_bare(), DAY, bounds)
        assert_true(Bool(median) and Bool(plain_median) and median.value() == plain_median.value())
        assert_true(_estimate(s, _bare()).same(_estimate(plain, _bare())))
        assert_equal(s.get(_bare()).value().samples(), 3)


# Asserts the highest measured memory of a key is the larger of its samples'
# largest and its lower bound: a key whose only run was cancelled at 24 GiB reads
# 24 GiB; beside successes of 2 GiB it reads 24 GiB, and 2 GiB beside a cancel at
# 1 GiB. Catches a class whose runs were all cancelled read as one that never
# measured its memory, and a bound that lowers the most its samples held.
def test_the_highest_measured_memory_is_the_larger_of_the_samples_and_the_bound() raises:
    var s = Summaries()
    _feed(s, _bare(), _cancelled(24 * GIB), 1)
    assert_true(_some(s.max_memory(_bare(), DAY), 24 * GIB))
    var bound = List[UInt64]()
    bound.append(24 * GIB)
    bound.append(GIB)
    var most = List[UInt64]()
    most.append(24 * GIB)
    most.append(2 * GIB)
    for i in range(len(bound)):
        var t = Summaries()
        _feed(t, _bare(), _success(2 * GIB), 2)
        _feed(t, _bare(), _cancelled(bound[i]), 1)
        assert_true(_some(t.max_memory(_bare(), DAY), most[i]))
    assert_false(Bool(Summaries().max_memory(_bare(), DAY)))


# Asserts a cancelled run teaches no CPU and no life, whatever it ran: a key
# whose only runs were cancelled after 90 s at two cores on a quiet host has no
# CPU sample (it is counted at the cold CPU) and a life of one minute, as a key
# that never ran. Catches a cancelled run's CPU or wall time learned with its
# bound.
def test_a_cancelled_run_teaches_no_cpu_and_no_life() raises:
    var s = Summaries()
    _feed(s, _bare(), _cancelled(8 * GIB), 5)
    var summary = s.get(_bare()).value().copy()
    assert_false(summary.has_cpu_sample())
    assert_equal(summary.life_minutes(), 1)
    assert_true(s.cpu_counts() == CpuCounts())
    assert_false(Bool(s.cpu(_bare(), DAY, Bounds.default())))


# Asserts the bound is the largest of the key's last 32 runs that gave a sample
# or a bound: a 24 GiB cancel stands through 31 later successes and leaves with
# the 32nd; two cancels in a row read the larger of them; and a bound of 24 GiB
# followed by 31 smaller bounds stands, and the 32nd smaller one takes its place.
# Catches a bound kept for ever (an old cancel holding a class up after it
# settled), the newest bound alone, and bounds that do not count as runs.
def test_a_bound_leaves_once_32_later_runs_gave_a_sample_or_a_bound() raises:
    var s = Summaries()
    _feed(s, _bare(), _cancelled(24 * GIB), 1)
    _feed(s, _bare(), _cancelled(4 * GIB), 1)
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), 24 * GIB))
    _feed(s, _bare(), _success(GIB), 30)
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), 24 * GIB))
    _feed(s, _bare(), _success(GIB), 1)
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), 4 * GIB))
    _feed(s, _bare(), _success(GIB), 1)
    assert_false(Bool(s.memory_lower_bound(_bare(), DAY)))

    var t = Summaries()
    _feed(t, _bare(), _cancelled(24 * GIB), 1)
    _feed(t, _bare(), _cancelled(2 * GIB), 31)
    assert_true(_some(t.memory_lower_bound(_bare(), DAY), 24 * GIB))
    _feed(t, _bare(), _cancelled(2 * GIB), 1)
    assert_true(_some(t.memory_lower_bound(_bare(), DAY), 2 * GIB))


# Asserts a failed run takes no slot of the bounds: a cancel followed by 31
# successes and any number of failed runs still reads its bound. Catches failed
# runs counted among the 32.
def test_a_failed_run_does_not_age_a_bound() raises:
    var s = Summaries()
    _feed(s, _bare(), _cancelled(24 * GIB), 1)
    _feed(s, _bare(), _success(GIB), 31)
    _feed(s, _bare(), _ended(Outcome.Failed, GIB, 0), 40)
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), 24 * GIB))


# Asserts a bound is read from the first fresh level that holds one, as the mean
# is: a key of a configuration reads its own; a key of another configuration,
# whose own level holds none, reads the bare level's, which every configuration
# teaches; a key idle past `STALE_DAYS` reads none, and expiring the history
# forgets it with the samples. Catches a stale bound charged and a bound that
# outlives its key's samples.
def test_a_bound_is_read_from_the_first_fresh_level_and_leaves_with_its_samples() raises:
    var s = Summaries()
    _ = s.observe(_linux(1), _cancelled(12 * GIB), DAY, Bounds.default())
    _ = s.observe(_linux(2), _success(GIB), DAY, Bounds.default())
    assert_true(_some(s.memory_lower_bound(_linux(1), DAY), 12 * GIB))
    assert_true(_some(s.memory_lower_bound(_linux(2), DAY), 12 * GIB))
    assert_true(_some(s.memory_lower_bound(_bare(), DAY), 12 * GIB))
    var late = Day(DAY.value + STALE_DAYS + 1)
    assert_false(Bool(s.memory_lower_bound(_bare(), late)))
    assert_true(_some(s.memory_lower_bound(_bare(), Day(DAY.value + STALE_DAYS)), 12 * GIB))
    s.expire(late)
    assert_false(Bool(s.memory_lower_bound(_bare(), Day(DAY.value))))


def main() raises:
    test_a_class_whose_one_run_was_cancelled_reads_its_peak_as_a_lower_bound()
    test_a_lost_run_with_a_measured_peak_gives_a_lower_bound_too()
    test_the_lower_bound_adds_the_swap_peak_and_stays_below_the_host()
    test_a_run_with_no_measured_peak_or_a_failed_run_gives_no_bound()
    test_a_bound_beside_samples_changes_none_of_their_figures()
    test_the_highest_measured_memory_is_the_larger_of_the_samples_and_the_bound()
    test_a_cancelled_run_teaches_no_cpu_and_no_life()
    test_a_bound_leaves_once_32_later_runs_gave_a_sample_or_a_bound()
    test_a_failed_run_does_not_age_a_bound()
    test_a_bound_is_read_from_the_first_fresh_level_and_leaves_with_its_samples()
    print("test_lower_bound: PASS")
