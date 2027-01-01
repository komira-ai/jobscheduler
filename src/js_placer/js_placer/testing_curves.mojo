# =============================================================================
# testing_curves.mojo: what the tests of the live curve mode share: classes
# taught series that have a shape, and queued jobs of them that book nothing.
# Every clock is the test's.
#
# The port of the helpers of `crates/js-sched-placer/src/sizes_curve_rig.rs` that
# the ported tests call: `GRANULARITY`, `burst_at`, `run_booking`,
# `spec_falling_back`, `queued_falling_back`, `spec_of_action`, `queued_spec`,
# `queued_of`, `series_run`, `series_run_of`, `teach`, `without_series`,
# `without_series_of`, `failed`, `failed_of`, `cancelled_of`, `memory_run`, `memory_run_at`,
# `memory_run_of`, `teach_memory`, `teach_both` and `peak_run`.
#
# Differences from Rust:
# - The tuple arguments are separate arguments, in order: `(id, class)` is
#   `id, class_`, `(points, granularity)` is `points, granularity`.
# - A `Duration` is nanoseconds, and a series that `CpuSeries.new` or
#   `MemorySeries.new` refuses (they answer None) makes the helper raise, as
#   the Rust `unwrap` panics.
# - The helpers of the rig that no ported test calls (`booking`,
#   `spec_of_class`, `busy_until`, `teach_ends`, `teach_shaped`,
#   `teach_brief_burst`, the tracing captures) are not ported; `IDLE` and
#   `GRANULARITY` are the rig's constants.
# - The `assert!` of `teach` on whether a run was observed raises an `Error`.
# =============================================================================

from std.testing import assert_true

from js_jobs import (
    Booked,
    ClientName,
    CpuPeak,
    JobEnd,
    JobRecord,
    JobSpec,
    NewJob,
    Output,
    ResourceUsage,
)
from js_types import (
    CpuSeries,
    HistoryKey,
    JobId,
    Labels,
    MemorySeries,
    SIZE_CLASS_LABEL,
    SIZE_FALLBACK_LABEL,
    TextMap,
)

from js_placer.sizes import JobSizes
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables
from js_placer.testing_sizes import GIB, MIB, booked, exited, needs, of_class, output, ran_for

# The seconds each point of the series of this module covers: a series of more
# than 128 s has no more than 128 points.
comptime GRANULARITY: Int = 2

# The CPU a series of `burst_at` holds outside its burst: a quarter core (4
# sixteenths).
comptime IDLE: UInt16 = 4

# The nanoseconds of a sixteenth of a core for a second: 62 500 microseconds.
comptime _SIXTEENTH_NS: UInt64 = 62_500_000


def burst_at(start: Int, burst: UInt16, secs: Int) -> List[UInt16]:
    """A series of `secs` seconds (a point every `GRANULARITY` seconds) at `IDLE`
    but for `burst` sixteenths of a core in each of the four seconds from second
    `start`."""
    var points = List[UInt16]()
    for _ in range(secs // GRANULARITY):
        points.append(IDLE)
    for i in range(start // GRANULARITY, (start + 4) // GRANULARITY):
        points[i] = burst
    return points^


def run_booking() -> Booked:
    """What every run of this module booked: two cores and 4 GiB."""
    return booked(2000, 4 * GIB)


def peak_run(mut tables: Tables, id: String, class_: String, peak: UInt64) raises -> JobRecord:
    """A successful run of `class_` recorded as `id` and freed in `tables`, that
    peaked at `peak` bytes in 10 s and recorded no series."""
    var end = exited(0, peak, 10_000_000_000)
    var spec = of_class(class_, needs(0, 0))
    return ran_for(tables, id, Optional[String](), spec^, booked(2000, 16 * GIB), end^, 10_000_000_000)


def spec_falling_back(class_: String, fallback: String) raises -> JobSpec:
    """The spec of a job of `class_` that books nothing and names `fallback` as
    its fallback class (its kind)."""
    var spec = of_class(class_, needs(0, 0))
    var labels = TextMap()
    _ = labels.insert(String(SIZE_CLASS_LABEL), class_)
    _ = labels.insert(String(SIZE_FALLBACK_LABEL), fallback)
    spec.labels = Labels.from_caller(labels)
    return spec^


def queued_falling_back(
    mut tables: Tables, id: String, class_: String, fallback: String
) raises -> JobRecord:
    """The queued job `id` of `class_` that books nothing and names `fallback` as
    its fallback class, recorded in `tables`."""
    return queued_spec(tables, id, spec_falling_back(class_, fallback))


def spec_of_action(key: String, class_: String, kind: String) raises -> JobSpec:
    """The spec of a build action's job as a build farm sends it: `key` its
    history key (the action's target, kind and output path), `class_` its
    `size-class` label (the target and kind) and `kind` its `size-fallback`
    label; it books nothing."""
    var spec = spec_falling_back(class_, kind)
    spec.history_key = Optional[HistoryKey](HistoryKey.parse(key))
    return spec^


def queued_spec(mut tables: Tables, id: String, var spec: JobSpec) raises -> JobRecord:
    """The queued job `id` of `spec`, recorded in `tables`."""
    var new = NewJob(Optional[JobId](JobId.parse(id)), spec^, 0, Optional[ClientName]())
    var inserted = tables.jobs.insert_queued(new)
    return inserted.record.copy()


def queued_of(mut tables: Tables, id: String, class_: String) raises -> JobRecord:
    """The queued job `id` of `class_` that books nothing, recorded in
    `tables`."""
    return queued_spec(tables, id, of_class(class_, needs(0, 0)))


def _cpu_series_at(
    granularity: UInt32, points: List[UInt16], run_usec: UInt64
) raises -> CpuSeries:
    """The CPU series of `points` at `granularity` seconds a point over
    `run_usec`, which must be well formed."""
    var series = CpuSeries.new(granularity, points.copy(), run_usec, False)
    assert_true(Bool(series), "a CPU series that is not well formed")
    return series.take()


def _memory_series_at(
    granularity: UInt32, points: List[UInt32], run_usec: UInt64
) raises -> MemorySeries:
    """The memory series of `points` at `granularity` seconds a point over
    `run_usec`, which must be well formed."""
    var series = MemorySeries.new(granularity, points.copy(), run_usec, False)
    assert_true(Bool(series), "a memory series that is not well formed")
    return series.take()


def _without_peak(mut out: Output):
    """Takes the five-second CPU peak out of what a run reports, so that its
    class books the median of its runs' mean CPU."""
    var usage = out.usage.value().copy()
    usage.cpu_peak = Optional[CpuPeak]()
    out.usage = Optional[ResourceUsage](usage^)


def series_run(
    mut tables: Tables, id: String, class_: String, points: List[UInt16], granularity: UInt32
) raises -> JobRecord:
    """A successful run of `class_` recorded as `id` and freed in `tables`, whose
    CPU series is `points` (a point every `granularity` seconds, a sixteenth of a
    core for a second being 62 500 microseconds) and whose wall time is the
    series'. It reports no five-second peak, so its class books the median of its
    runs' mean CPU."""
    return series_run_of(tables, id, of_class(class_, needs(0, 0)), points, granularity)


def series_run_of(
    mut tables: Tables, id: String, var spec: JobSpec, points: List[UInt16], granularity: UInt32
) raises -> JobRecord:
    """A successful run of the spec `spec`, as `series_run` makes one of a
    class."""
    var sixteenths = UInt64(0)
    for i in range(len(points)):
        sixteenths += UInt64(points[i])
    var secs = UInt64(len(points)) * UInt64(granularity)
    var cpu_ns = sixteenths * UInt64(granularity) * _SIXTEENTH_NS
    var out = output(GIB, cpu_ns)
    out.cpu_series = Optional[CpuSeries](_cpu_series_at(granularity, points, secs * 1_000_000))
    _without_peak(out)
    var end = JobEnd.exited(0, out^)
    return ran_for(
        tables, id, Optional[String](), spec^, run_booking(), end^, secs * 1_000_000_000
    )


def teach(
    mut sizes: JobSizes,
    mut tables: Tables,
    class_: String,
    runs: Int,
    points: List[UInt16],
) raises:
    """Teaches `sizes` `runs` runs of `class_` whose CPU series is `points` at
    `GRANULARITY` seconds a point. One run gives the class its curve; 24 runs
    score 16 (a profile scores none of its first eight), which fills the window
    of its checks."""
    var granularity = UInt32(GRANULARITY)
    for at in range(runs):
        var id = _run_id(class_, at)
        var job = series_run(tables, id, class_, points, granularity)
        assert_true(
            observe(sizes, job, run_booking()),
            "the run " + id + " was not observed",
        )


def _run_id(class_: String, at: Int) -> String:
    """The id of the `at`-th run of `class_`: the class, a dash and the number in
    two digits."""
    var number = String(at)
    if at < 10:
        var joined = "0" + number
        number = joined^
    return class_ + "-" + number


def without_series(mut tables: Tables, id: String, class_: String) raises -> JobRecord:
    """A run of `class_` that succeeded and recorded no CPU series."""
    return without_series_of(tables, id, of_class(class_, needs(0, 0)))


def without_series_of(mut tables: Tables, id: String, var spec: JobSpec) raises -> JobRecord:
    """A run of the spec `spec` that succeeded and recorded no CPU series."""
    var end = exited(0, GIB, 10_000_000_000)
    return ran_for(
        tables, id, Optional[String](), spec^, run_booking(), end^, 10_000_000_000
    )


def failed(mut tables: Tables, id: String, class_: String) raises -> JobRecord:
    """A run of `class_` that exited with code 1, with no series."""
    return failed_of(tables, id, of_class(class_, needs(0, 0)))


def failed_of(mut tables: Tables, id: String, var spec: JobSpec) raises -> JobRecord:
    """A run of the spec `spec` that exited with code 1, with no series."""
    var end = exited(1, GIB, 10_000_000_000)
    return ran_for(
        tables, id, Optional[String](), spec^, run_booking(), end^, 10_000_000_000
    )


def cancelled_of(
    mut tables: Tables,
    id: String,
    var spec: JobSpec,
    peak: UInt64,
    swap: Optional[UInt64],
    secs: UInt64,
) raises -> JobRecord:
    """A run of the spec `spec` recorded as `id` and freed in `tables` that its
    client cancelled after `secs` seconds, having held `peak` bytes at most and
    swapped `swap` bytes (none: no swap reported), with a core of CPU time a
    second and no series."""
    var out = output(peak, secs * 1_000_000_000)
    out.usage.value().peak_swap_bytes = swap
    var end = JobEnd.cancelled(Optional[Int32](), out^)
    return ran_for(
        tables,
        id,
        Optional[String](),
        spec^,
        booked(2000, 4 * GIB),
        end^,
        secs * 1_000_000_000,
    )


def memory_run(
    mut tables: Tables, id: String, class_: String, points: List[UInt32]
) raises -> JobRecord:
    """A successful run of `class_` recorded as `id` and freed in `tables`, whose
    memory series is `points` MiB (one second a point) and whose wall time and
    peak are the series': it records no CPU series."""
    return memory_run_at(tables, id, class_, 1, points)


def memory_run_at(
    mut tables: Tables, id: String, class_: String, granularity: UInt32, points: List[UInt32]
) raises -> JobRecord:
    """A run as `memory_run` makes one, whose memory series is `points` MiB at
    `granularity` seconds a point, so a run can outlast the 128 points of a
    series of one second a point."""
    return memory_run_of(tables, id, of_class(class_, needs(0, 0)), granularity, points)


def memory_run_of(
    mut tables: Tables, id: String, var spec: JobSpec, granularity: UInt32, points: List[UInt32]
) raises -> JobRecord:
    """A run as `memory_run_at` makes one, of the spec `spec`."""
    var secs = UInt64(len(points)) * UInt64(granularity)
    var most = UInt32(0)
    for i in range(len(points)):
        if points[i] > most:
            most = points[i]
    var out = output(UInt64(most) * MIB, secs * 1_000_000_000)
    out.memory_series = Optional[MemorySeries](
        _memory_series_at(granularity, points, secs * 1_000_000)
    )
    var end = JobEnd.exited(0, out^)
    return ran_for(
        tables, id, Optional[String](), spec^, run_booking(), end^, secs * 1_000_000_000
    )


def teach_memory(
    mut sizes: JobSizes,
    mut tables: Tables,
    class_: String,
    runs: Int,
    points: List[UInt32],
) raises:
    """Teaches `sizes` `runs` runs of `class_` whose memory series is `points`
    MiB, one second a point; 24 runs score 16, which is what a class needs to
    have a memory curve."""
    for at in range(runs):
        var id = _run_id(class_, at)
        var job = memory_run(tables, id, class_, points)
        assert_true(
            observe(sizes, job, run_booking()),
            "the run " + id + " was not observed",
        )


def teach_both(
    mut sizes: JobSizes,
    mut tables: Tables,
    class_: String,
    runs: Int,
    cpu: UInt16,
    memory: UInt32,
    secs: Int,
) raises:
    """Teaches `sizes` `runs` runs of `class_` that each record both series over
    `secs` seconds: a CPU series of `cpu` sixteenths of a core at every point
    (`GRANULARITY` seconds a point) and a memory series of `memory` MiB at every
    second, so the class has a CPU curve and a memory curve, each flat at its
    figure."""
    var granularity = UInt32(GRANULARITY)
    var wall = UInt64(secs)
    var cpu_points = List[UInt16]()
    for _ in range(secs // GRANULARITY):
        cpu_points.append(cpu)
    var memory_points = List[UInt32]()
    for _ in range(secs):
        memory_points.append(memory)
    var used_ns = UInt64(cpu) * wall * _SIXTEENTH_NS
    for at in range(runs):
        var id = _run_id(class_, at)
        var out = output(UInt64(memory) * MIB, used_ns)
        out.cpu_series = Optional[CpuSeries](_cpu_series_at(granularity, cpu_points, wall * 1_000_000))
        out.memory_series = Optional[MemorySeries](
            _memory_series_at(1, memory_points, wall * 1_000_000)
        )
        _without_peak(out)
        var end = JobEnd.exited(0, out^)
        var job = ran_for(
            tables,
            id,
            Optional[String](),
            of_class(class_, needs(0, 0)),
            run_booking(),
            end^,
            wall * 1_000_000_000,
        )
        assert_true(
            observe(sizes, job, run_booking()),
            "the run " + id + " was not observed",
        )
