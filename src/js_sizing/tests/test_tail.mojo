# =============================================================================
# test_tail.mojo: the heavy-tail CPU rule: a key whose recent peaks are far
# above the median of its means books the 90th percentile of its peaks; every
# other key books the median as before.
#
# The ported tests of crates/js-sizing/src/tests/tail.rs:
# a_key_with_a_heavy_tail_books_the_90th_percentile_of_its_peaks,
# a_key_whose_peaks_stay_near_its_mean_books_its_median_unchanged,
# the_tail_must_be_over_twice_the_median_booking,
# the_tail_needs_five_runs_with_a_peak,
# a_tail_that_stops_ages_out_after_32_runs, a_tail_books_at_most_the_node,
# a_pressured_run_enters_with_its_peak_only_above_the_median_mean,
# a_peak_without_cpu_time_is_no_sample and
# peaks_survive_storage_and_a_version_2_record_books_its_median.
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
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    TAIL_MIN_PEAKS,
    checksum,
    decode_summary,
    encode_summary,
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


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


def _peaked(mean: UInt64, peak: Optional[UInt32]) -> Run:
    """A quiet run that averaged `mean` millicores and peaked at `peak` (None:
    no peak)."""
    var run = _busy(mean, UInt16(0))
    run.cpu_peak_millis = peak
    return run^


def _booked(s: Summaries, k: Key) raises -> UInt32:
    """The CPU `Summaries.cpu` books for `k` on `DAY` under the default
    bounds."""
    var cpu = s.cpu(k, DAY, Bounds.default())
    assert_true(Bool(cpu))
    return cpu.value()


def _cpu_estimate_of(s: Summaries, k: Key) raises -> UInt32:
    var answer = _estimate(s, k)
    assert_true(answer.ok)
    return answer.est.cpu_millis


def test_a_key_with_a_heavy_tail_books_the_90th_percentile_of_its_peaks() raises:
    var s = Summaries()
    var k = _linux(1)
    var peaks: List[UInt32] = [16000, 16000, 16000, 17000, 18000, 20000, 30000, 40000, 52000, 70000]
    for i in range(10):
        _ = s.observe(k, _peaked(2750, peaks[i]), DAY, Bounds.default())
    assert_equal(_booked(s, k), UInt32(52000))
    # The estimate agrees.
    assert_equal(_cpu_estimate_of(s, k), UInt32(52000))
    var means_only = Summaries()
    _feed(means_only, k, _peaked(2750, None), 10)
    # The same runs without peaks.
    assert_equal(_booked(means_only, k), UInt32(2750))


def test_a_key_whose_peaks_stay_near_its_mean_books_its_median_unchanged() raises:
    var k = _linux(1)
    var with_peaks = Summaries()
    var without = Summaries()
    var means: List[UInt64] = [400, 500, 600, 450, 520, 480, 700, 300]
    for i in range(8):
        var peak = UInt32(means[i] + 250 - UInt64(i))
        _ = with_peaks.observe(k, _peaked(means[i], peak), DAY, Bounds.default())
        _ = without.observe(k, _peaked(means[i], None), DAY, Bounds.default())
    assert_equal(_booked(with_peaks, k), UInt32(500))
    assert_equal(_booked(with_peaks, k), _booked(without, k))


def _tail_at(peak: UInt32) raises -> UInt32:
    var s = Summaries()
    _feed(s, _linux(1), _peaked(1000, peak), 5)
    return _booked(s, _linux(1))


def test_the_tail_must_be_over_twice_the_median_booking() raises:
    assert_equal(_tail_at(2000), UInt32(1000))
    assert_equal(_tail_at(2001), UInt32(2250))


def test_the_tail_needs_five_runs_with_a_peak() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _peaked(1000, UInt32(40000)), TAIL_MIN_PEAKS - 1)
    _feed(s, k, _peaked(1000, None), 3)
    _feed(s, k, _peaked(1000, UInt32(0)), 3)
    # Four peaks are not a tail.
    assert_equal(_booked(s, k), UInt32(1000))
    _feed(s, k, _peaked(1000, UInt32(40000)), 1)
    # The fifth is.
    assert_equal(_booked(s, k), UInt32(40000))


def test_a_tail_that_stops_ages_out_after_32_runs() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _peaked(1000, UInt32(30000)), 8)
    assert_equal(_booked(s, k), UInt32(30000))
    _feed(s, k, _peaked(1000, UInt32(1200)), 28)
    # Four bursts of 32 are the 90th percentile.
    assert_equal(_booked(s, k), UInt32(30000))
    _feed(s, k, _peaked(1000, UInt32(1200)), 4)
    assert_equal(_booked(s, k), UInt32(1000))


def test_a_tail_books_at_most_the_node() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _peaked(1000, UInt32(4294967295)), 5)
    assert_equal(_booked(s, k), Bounds.default().node_cpu_millis)


def test_a_pressured_run_enters_with_its_peak_only_above_the_median_mean() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _peaked(1000, UInt32(1500)), 5)
    var low = _busy(900, UInt16(500))
    low.cpu_peak_millis = UInt32(60000)
    for _ in range(5):
        assert_equal(s.observe(k, low, DAY, Bounds.default()).cpu, CpuSample.Dropped)
    assert_equal(_booked(s, k), UInt32(1000))
    var tailed = Summaries()
    _feed(tailed, k, _peaked(1000, UInt32(30000)), 5)
    var high = _busy(3000, UInt16(0))
    high.cpu_peak_millis = UInt32(30000)
    high.cpu_held = True
    var seen = tailed.observe(k, high, DAY, Bounds.default())
    # Above the median, below the tail.
    assert_equal(seen.cpu, CpuSample.Raised)
    assert_equal(_booked(tailed, k), UInt32(30000))


def test_a_peak_without_cpu_time_is_no_sample() raises:
    var s = Summaries()
    var k = _linux(1)
    var seen = s.observe(k, _peaked(0, UInt32(24000)), DAY, Bounds.default())
    assert_equal(seen.cpu, CpuSample.Skipped)
    assert_false(Bool(s.cpu(k, DAY, Bounds.default())))


def test_peaks_survive_storage_and_a_version_2_record_books_its_median() raises:
    var k = _linux(1)
    var s = Summaries()
    _feed(s, k, _peaked(1000, UInt32(30000)), 6)
    var summary = _summary(s, k)
    var bounds = Bounds.default()
    var again = decode_summary(encode_summary(summary))
    assert_true(Bool(again))
    assert_equal(again.value().cpu(bounds), UInt32(30000))
    var bytes = encode_summary(summary)
    var v2 = List[UInt8]()
    for i in range(len(bytes) - 8 - 4 * 32):
        v2.append(bytes[i])
    v2[0] = 2
    var sum = checksum(v2, len(v2))
    for i in range(8):
        v2.append(UInt8((sum >> UInt64(8 * i)) & 0xFF))
    var old = decode_summary(v2)
    assert_true(Bool(old))
    assert_equal(old.value().cpu(bounds), UInt32(1000))
    assert_equal(old.value().life_minutes(), summary.life_minutes())


def main() raises:
    test_a_key_with_a_heavy_tail_books_the_90th_percentile_of_its_peaks()
    test_a_key_whose_peaks_stay_near_its_mean_books_its_median_unchanged()
    test_the_tail_must_be_over_twice_the_median_booking()
    test_the_tail_needs_five_runs_with_a_peak()
    test_a_tail_that_stops_ages_out_after_32_runs()
    test_a_tail_books_at_most_the_node()
    test_a_pressured_run_enters_with_its_peak_only_above_the_median_mean()
    test_a_peak_without_cpu_time_is_no_sample()
    test_peaks_survive_storage_and_a_version_2_record_books_its_median()
    print("test_tail: PASS")
