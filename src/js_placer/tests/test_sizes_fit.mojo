# Ported from crates/js-sched-placer/src/sizes_fit_tests.rs
#
# Not ported: the_placer_telemetry_carries_the_fit_and_the_checks_of_the_runs_freed (it builds a
# `SchedPlacer` and reads `Engine::telemetry`, which the Mojo port has no Scheduler for).
# `sizes.fit()` is `run_fit(sizes)` and `sizes.curve_checks()` is `curve_checks(sizes)`;
# `sizes.freed_run(job, booked)` and `sizes.observe(job, booked)` are the free functions of
# `js_placer.sizes_observe_on`. The Rust `tweak` closures of `exit_with_peak` and `series_run`
# are an `Output` the caller changes first and a `tweak` code of `_series_run`, and the tuples
# `(id, class)` and `(cpu, memory)` are separate arguments.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobEnd, JobRecord, Output
from js_types import CpuSeries, MemorySeries

from js_placer import CheckCounts, CurveChecks, Curves, JobSizes, RatioHistogram, curve_checks, run_fit
from js_placer.sizes_observe_on import freed_run, observe
from js_placer.testing import Tables
from js_placer.testing_sizes import GIB, booked, exited, needs, of_class, output, ran, ran_for

# The CPU peak of `_output_with_peak`, in millicores.
comptime PEAK_MILLIS: UInt64 = 2500

# The CPU time of every success of this module, in microseconds: ten seconds.
comptime CPU_US: UInt64 = 10_000_000

# What `_series_run` changes of what the host reported: nothing, the CPU pressure (half the wall
# time waiting for a CPU), or the CPU time (twenty seconds).
comptime NO_TWEAK = 0
comptime PRESSURE = 1
comptime CPU_TIME = 2


def _bk() -> Booked:
    """What every run of this module booked: two cores and 4 GiB."""
    return booked(2000, 4 * GIB)


def _held(buckets: List[Int], sum_permille: UInt64) -> RatioHistogram:
    """A histogram holding one observation in each bucket of `buckets`, with `sum_permille`."""
    var histogram = RatioHistogram()
    for i in range(len(buckets)):
        histogram.counts[buckets[i]] += 1
    histogram.sum_permille = sum_permille
    return histogram^


def _ended(mut tables: Tables, id: String, booked: Booked, var end: JobEnd) raises -> JobRecord:
    """A run of class `c` that ended as `end` gives, booked as `booked`, ten seconds long."""
    return ran(tables, id, Optional[String](), of_class("c", needs(0, 0)), booked, end^)


def _output_with_peak() -> Output:
    """What an exit with code 0 reports that used 2 GiB of memory and ten seconds of CPU time (a
    mean of one core over its ten seconds), whose group's CPU peaked at 2500 millicores."""
    var out = output(2 * GIB, 10_000_000_000)
    out.usage.value().cpu_peak.value().millicores = PEAK_MILLIS
    return out^


def _wall_us(job: JobRecord) -> UInt64:
    """The wall time of `job`'s run as its record holds it, in microseconds. The rig's clock moves
    as the job is started and ended, so it is a little over the ten seconds the run was given:
    the ratios below are taken over it, and each value stays well inside its bucket."""
    var result = job.result.value().copy()
    var started = result.timing.started_at.value()
    return result.timing.ended_at.since(started) // 1000


def _k_of(job: JobRecord) -> UInt64:
    """The mean CPU over the booked two cores of a success of `job`, in thousandths."""
    return CPU_US * 1_000_000 // (_wall_us(job) * 2000)


def _r_of(job: JobRecord) -> UInt64:
    """The CPU peak over the mean CPU of a success of `job`, in thousandths."""
    var mean_millis = CPU_US * 1000 // _wall_us(job)
    return PEAK_MILLIS * 1000 // mean_millis


def _freed(mut sizes: JobSizes, job: JobRecord, booked: Booked):
    """Frees `job`, booked as `booked`, into `sizes`, as a pass serving does."""
    freed_run(sizes, job.copy(), booked)


# Behaviour: a success that booked two cores and 4 GiB, ran ten seconds on ten seconds of CPU
# time (a mean of about one core over its recorded wall), peaked at two and a half cores for
# five seconds and held 2 GiB, is one sample of each ratio: its mean over its booking about 500
# thousandths, its peak over its mean about 2500, its memory over its booking 500, each in the
# bucket at most its value; the sums are the
# values. Catches a ratio read in the wrong unit and a sample in the wrong bucket.
def test_a_success_freed_while_serving_gives_its_cpu_mean_its_cpu_peak_and_its_memory_ratios() raises:
    var tables = Tables()
    var job = _ended(tables, "j", _bk(), JobEnd.exited(0, _output_with_peak()))
    var sizes = JobSizes.new()
    _freed(sizes, job, _bk())
    var fit = run_fit(sizes)
    var k = _k_of(job)
    var r = _r_of(job)
    assert_true(k >= 490 and k <= 500, String(k))
    assert_true(r >= 2500 and r <= 2550, String(r))
    assert_true(fit.cpu_mean_over_booked == _held([1], k))
    assert_true(fit.cpu_peak_over_mean == _held([7], r))
    assert_true(fit.memory_peak_over_booked == _held([1], 500))
    assert_equal(fit.memory_kills, UInt64(0))


# Behaviour: a run read from the history (what [`JobSizes::observe`] takes) is not counted,
# and the same run freed while serving is. Catches a restart that fills the histograms with
# the last days' runs.
def test_a_run_read_from_the_history_is_not_counted_in_the_fit() raises:
    var tables = Tables()
    var job = _ended(tables, "j", _bk(), JobEnd.exited(0, _output_with_peak()))
    var sizes = JobSizes.new()
    _ = observe(sizes, job, _bk())
    assert_equal(run_fit(sizes).cpu_mean_over_booked.count(), UInt64(0))
    assert_equal(run_fit(sizes).cpu_peak_over_mean.count(), UInt64(0))
    assert_equal(run_fit(sizes).memory_peak_over_booked.count(), UInt64(0))
    _freed(sizes, job, _bk())
    assert_equal(run_fit(sizes).memory_peak_over_booked.count(), UInt64(1))


# Behaviour: a success that used no CPU time gives no CPU ratio (neither its mean nor its
# peak over a mean of nothing) and still gives its memory's; a success under a second has no
# CPU sample either, as the estimator takes none, but gives its memory's. Catches a zero
# counted as a run that used a quarter of its booking or less.
def test_a_success_with_no_cpu_sample_gives_its_memory_ratio_alone() raises:
    var tables = Tables()
    var idle = exited(0, 2 * GIB, 0)
    var idle_job = _ended(tables, "idle", _bk(), idle^)
    var brief = exited(0, 2 * GIB, 1_000_000_000)
    var brief_job = ran_for(
        tables,
        "brief",
        Optional[String](),
        of_class("c", needs(0, 0)),
        _bk(),
        brief^,
        500_000_000,
    )
    var sizes = JobSizes.new()
    _freed(sizes, idle_job, _bk())
    _freed(sizes, brief_job, _bk())
    var fit = run_fit(sizes)
    assert_equal(fit.cpu_mean_over_booked.count(), UInt64(0))
    assert_equal(fit.cpu_peak_over_mean.count(), UInt64(0))
    assert_true(fit.memory_peak_over_booked == _held([1, 1], 1000))


# Behaviour: a success whose host reported no CPU peak gives its mean over its booking and its
# memory ratio and no peak over mean. Catches a missing peak counted as a peak of nothing.
def test_a_success_with_no_cpu_peak_gives_no_peak_over_mean() raises:
    var tables = Tables()
    var out = _output_with_peak()
    out.usage.value().cpu_peak = None
    var job = _ended(tables, "j", _bk(), JobEnd.exited(0, out^))
    var sizes = JobSizes.new()
    _freed(sizes, job, _bk())
    var fit = run_fit(sizes)
    assert_equal(fit.cpu_mean_over_booked.count(), UInt64(1))
    assert_equal(fit.cpu_peak_over_mean.count(), UInt64(0))
    assert_equal(fit.memory_peak_over_booked.count(), UInt64(1))


# Behaviour: a success whose host reported no usage at all (no CPU time, no peak, no memory)
# gives no sample of any ratio. Catches a run with nothing measured counted as one that used
# nothing.
def test_a_success_with_no_usage_gives_no_ratio() raises:
    var tables = Tables()
    var out = output(GIB, 10_000_000_000)
    out.usage = None
    var job = _ended(tables, "j", _bk(), JobEnd.exited(0, out^))
    var sizes = JobSizes.new()
    _freed(sizes, job, _bk())
    var fit = run_fit(sizes)
    assert_equal(fit.cpu_mean_over_booked.count(), UInt64(0))
    assert_equal(fit.cpu_peak_over_mean.count(), UInt64(0))
    assert_equal(fit.memory_peak_over_booked.count(), UInt64(0))


# Behaviour: a success that booked no CPU and no memory gives neither ratio over a booking
# (there is none to be over) and only its peak over its mean. Catches a division by a booking
# of nothing.
def test_a_success_that_booked_nothing_gives_no_ratio_over_its_booking() raises:
    var tables = Tables()
    var nothing = booked(0, 0)
    var job = _ended(tables, "j", nothing, JobEnd.exited(0, _output_with_peak()))
    var sizes = JobSizes.new()
    _freed(sizes, job, nothing)
    var fit = run_fit(sizes)
    assert_equal(fit.cpu_mean_over_booked.count(), UInt64(0))
    assert_true(fit.cpu_peak_over_mean == _held([7], _r_of(job)))
    assert_equal(fit.memory_peak_over_booked.count(), UInt64(0))


# Behaviour: a ratio too large for a `u64` is held at `u64::MAX`, in the last bucket, and the
# sum stops there. Catches a wrapped ratio counted as a small one.
def test_a_ratio_past_u64_is_held_at_the_largest_and_in_the_last_bucket() raises:
    var tables = Tables()
    var job = _ended(tables, "j", booked(2000, 1), JobEnd.exited(0, _output_with_peak()))
    var sizes = JobSizes.new()
    _freed(sizes, job, booked(2000, 1))
    var out = output(UInt64(1) << 60, 10_000_000_000)
    out.usage.value().peak_memory_bytes = UInt64(1) << 60
    var huge = _ended(tables, "huge", booked(2000, 1), JobEnd.exited(0, out^))
    _freed(sizes, huge, booked(2000, 1))
    var fit = run_fit(sizes).memory_peak_over_booked.copy()
    assert_equal(fit.counts[9], UInt64(2))
    assert_equal(fit.sum_permille, UInt64.MAX)


# Behaviour: a run stopped for memory is counted as a kill and gives no ratio; a run that
# failed (an exit with a code) is neither a kill nor a sample. Catches a kill counted as a
# sample of the memory it died at, and a failure counted as a kill.
def test_a_memory_kill_is_counted_and_a_failure_is_not() raises:
    var tables = Tables()
    var killed_end = JobEnd.memory(None, output(4 * GIB, 5_000_000_000))
    var killed = _ended(tables, "killed", _bk(), killed_end^)
    var failed_end = exited(1, 2 * GIB, 10_000_000_000)
    var failed = _ended(tables, "failed", _bk(), failed_end^)
    var sizes = JobSizes.new()
    _freed(sizes, failed, _bk())
    assert_equal(run_fit(sizes).memory_kills, UInt64(0))
    _freed(sizes, killed, _bk())
    var fit = run_fit(sizes)
    assert_equal(fit.memory_kills, UInt64(1))
    assert_equal(fit.cpu_mean_over_booked.count(), UInt64(0))
    assert_equal(fit.cpu_peak_over_mean.count(), UInt64(0))
    assert_equal(fit.memory_peak_over_booked.count(), UInt64(0))


def _cpu_series(points: List[UInt16], partial: Bool) -> CpuSeries:
    """A CPU series of `points` sixteenths of a core, one second a point."""
    var run_usec = UInt64(len(points)) * 1_000_000
    var series = CpuSeries.new(1, points.copy(), run_usec, partial)
    return series.take()


def _memory_series(points: List[UInt32], partial: Bool) -> MemorySeries:
    """A memory series of `points` MiB, one second a point."""
    var run_usec = UInt64(len(points)) * 1_000_000
    var series = MemorySeries.new(1, points.copy(), run_usec, partial)
    return series.take()


def _sixteenths(value: UInt16, count: Int) -> List[UInt16]:
    var points = List[UInt16]()
    for _ in range(count):
        points.append(value)
    return points^


def _mebibytes(value: UInt32, count: Int) -> List[UInt32]:
    var points = List[UInt32]()
    for _ in range(count):
        points.append(value)
    return points^


def _series_run(
    mut tables: Tables,
    id: String,
    class_: String,
    code: Int32,
    cpu: Optional[CpuSeries],
    memory: Optional[MemorySeries],
    tweak: Int,
) raises -> JobRecord:
    """A run of the class `class_` that exited with `code`, recording `cpu` and `memory`; its CPU
    time is what its CPU series holds (ten seconds without one) and `tweak` changes what the host
    reported."""
    # A sixteenth of a core for a second is 62 500 microseconds.
    var cpu_time_ns: UInt64 = 10_000_000_000
    if cpu:
        var sixteenths: UInt64 = 0
        for point in cpu.value().points:
            sixteenths += UInt64(point)
        cpu_time_ns = sixteenths * 62_500 * 1000
    var out = output(GIB, cpu_time_ns)
    out.cpu_series = cpu.copy()
    out.memory_series = memory.copy()
    if tweak == PRESSURE:
        out.usage.value().cpu_pressure_some_ns = Optional[UInt64](5_000_000_000)
    elif tweak == CPU_TIME:
        out.usage.value().cpu_time_ns = 20_000_000_000
    return ran(tables, id, Optional[String](), of_class(class_, needs(0, 0)), _bk(), JobEnd.exited(code, out^))


def _whole_cpu(partial: Bool) -> Optional[CpuSeries]:
    return Optional[CpuSeries](_cpu_series(_sixteenths(16, 10), partial))


def _whole_memory(partial: Bool) -> Optional[MemorySeries]:
    return Optional[MemorySeries](_memory_series(_mebibytes(1024, 10), partial))


def _counts(
    learned: UInt64,
    not_learned: UInt64,
    no_series: UInt64,
    partial: UInt64,
    disagrees: UInt64,
    not_a_success: UInt64,
    overran: UInt64,
) -> CheckCounts:
    return CheckCounts(
        learned=learned,
        not_learned=not_learned,
        no_series=no_series,
        partial=partial,
        disagrees=disagrees,
        not_a_success=not_a_success,
        overran=overran,
    )


# Behaviour: each run freed while serving is counted under the status of its check, for the
# CPU and for the memory: one learned, one that only raises its class and so is not learned
# (CPU alone: its host saw it wait half its wall time for a CPU), one with no series, one with
# a series that misses its start, one whose CPU series disagrees with its CPU time (its memory
# is learned beside it) and one that failed. Catches a status counted under another, and a
# dimension that takes the other's status.
def test_each_run_freed_is_counted_by_the_status_of_its_checks() raises:
    var tables = Tables()
    var sizes = JobSizes.new().with_curves(Curves.Shadow)
    var runs = List[JobRecord]()
    runs.append(_series_run(tables, "a0", "a", 0, _whole_cpu(False), _whole_memory(False), NO_TWEAK))
    runs.append(_series_run(tables, "a1", "a", 0, _whole_cpu(False), _whole_memory(False), PRESSURE))
    runs.append(_series_run(tables, "a2", "a", 0, None, None, NO_TWEAK))
    runs.append(_series_run(tables, "a3", "a", 0, _whole_cpu(True), _whole_memory(True), NO_TWEAK))
    runs.append(_series_run(tables, "a4", "a", 0, _whole_cpu(False), _whole_memory(False), CPU_TIME))
    runs.append(_series_run(tables, "a5", "a", 1, _whole_cpu(False), _whole_memory(False), NO_TWEAK))
    for i in range(len(runs)):
        _freed(sizes, runs[i], _bk())
    var expected = CurveChecks(
        cpu=_counts(1, 1, 1, 1, 1, 1, 0),
        memory=_counts(3, 0, 1, 1, 0, 1, 0),
    )
    assert_true(curve_checks(sizes) == expected)


def _phased(burst: UInt16) -> List[UInt16]:
    var points = _sixteenths(0, 30)
    for at in range(20, 24):
        points[at] = burst
    return points^


# Behaviour: a run whose CPU peak is more than a quarter above what its class's profile
# predicted of the run is counted as learned and as an overrun; the eight runs before it,
# which the profile had nothing to predict from, are not. The memory, which it recorded no
# series of, has no overrun. Catches an overrun counted for a run that was not scored.
def test_a_run_past_its_predicted_peak_is_counted_as_an_overrun() raises:
    var tables = Tables()
    var sizes = JobSizes.new().with_curves(Curves.Shadow)
    for at in range(8):
        var job = _series_run(
            tables,
            "p" + String(at),
            "p",
            0,
            Optional[CpuSeries](_cpu_series(_phased(32), False)),
            None,
            NO_TWEAK,
        )
        _freed(sizes, job, _bk())
    assert_equal(curve_checks(sizes).cpu.overran, UInt64(0))
    var ninth = _series_run(
        tables,
        "p8",
        "p",
        0,
        Optional[CpuSeries](_cpu_series(_phased(48), False)),
        None,
        NO_TWEAK,
    )
    _freed(sizes, ninth, _bk())
    var checks = curve_checks(sizes)
    assert_equal(checks.cpu.learned, UInt64(9))
    assert_equal(checks.cpu.overran, UInt64(1))
    assert_equal(checks.memory.no_series, UInt64(9))
    assert_equal(checks.memory.overran, UInt64(0))


# Behaviour: the checks are counted for the runs freed while serving, not for the runs read
# from the history, and not at all with the profiles off. Catches a restart that counts the
# last days' runs, and a count kept where no profile is.
def test_the_checks_are_counted_only_for_runs_freed_with_profiles_kept() raises:
    var tables = Tables()
    var job = _series_run(tables, "j", "j", 0, _whole_cpu(False), _whole_memory(False), NO_TWEAK)
    var shadow = JobSizes.new().with_curves(Curves.Shadow)
    _ = observe(shadow, job, _bk())
    var none = CurveChecks(cpu=_counts(0, 0, 0, 0, 0, 0, 0), memory=_counts(0, 0, 0, 0, 0, 0, 0))
    assert_true(curve_checks(shadow) == none)
    var off = JobSizes.new()
    _freed(off, job, _bk())
    assert_true(curve_checks(off) == none)
    _freed(shadow, job, _bk())
    assert_equal(curve_checks(shadow).cpu.learned, UInt64(1))


def main() raises:
    test_a_success_freed_while_serving_gives_its_cpu_mean_its_cpu_peak_and_its_memory_ratios()
    test_a_run_read_from_the_history_is_not_counted_in_the_fit()
    test_a_success_with_no_cpu_sample_gives_its_memory_ratio_alone()
    test_a_success_with_no_cpu_peak_gives_no_peak_over_mean()
    test_a_success_with_no_usage_gives_no_ratio()
    test_a_success_that_booked_nothing_gives_no_ratio_over_its_booking()
    test_a_ratio_past_u64_is_held_at_the_largest_and_in_the_last_bucket()
    test_a_memory_kill_is_counted_and_a_failure_is_not()
    test_each_run_freed_is_counted_by_the_status_of_its_checks()
    test_a_run_past_its_predicted_peak_is_counted_as_an_overrun()
    test_the_checks_are_counted_only_for_runs_freed_with_profiles_kept()
    print("test_sizes_fit: PASS")
