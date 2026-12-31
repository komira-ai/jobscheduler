# =============================================================================
# testing_profile.mojo: what the tests of the profiles a class learns in shadow
# share: a history that profiles, the series of a run and the run that recorded
# them, and the lines a checked run logs. Every clock is the test's.
#
# The port of the helpers of `crates/js-sched-placer/src/sizes_profile_tests.rs`
# (lines 20-210).
#
# Differences from Rust:
# - The `tracing` capture (`Lines`, `capture`) is the `PlaceLog` of the history:
#   `sizes_with` installs `PlaceLog.capturing()`, a test takes `sizes.log.copy()`
#   (a handle on the same lines), and `checked` and `profile_lines` read it.
# - `run_with` and its closure `tweak` are `run_output`, which builds what the
#   host reported, and `run_ended`, which ends a run with it: a test that
#   changes the output in between calls the two itself. `run_with` is both with
#   no change.
# - `drop_profiles_ended_by` is the `#[cfg(test)]` `JobSizes::drop_profiles_ended_by`
#   (sizes_profile.rs) with `Classes::bound_to_ended_after` (sizes_profile_bound.rs)
#   written out over the public API of `Classes`, as a free function.
# - The series of the helpers are built by `CpuSeries.new` and
#   `MemorySeries.new`, which answer None for a series that is not well formed:
#   a helper that is given one raises.
# =============================================================================

from std.testing import assert_true

from js_jobs import Booked, JobEnd, JobId, JobRecord, Output
from js_state import StoreTime
from js_types import CpuSeries, MemorySeries

from js_placer.log import PlaceLog
from js_placer.sizes import JobSizes
from js_placer.sizes_base import ColdSize, key_of
from js_placer.sizes_class import ClassProfile, Curves
from js_placer.sizes_profile_bound import class_bytes
from js_placer.testing import Tables
from js_placer.testing_sizes import GIB, booked, needs, of_class, output, ran

# The start of every line a checked run logs.
comptime PREFIX: String = " INFO a run was checked against its class's profile"

# The message of the line that says the shadow checks start.
comptime START: String = " INFO placement curves: the shadow checks start, the profiles learned from the ended jobs"


def bk() -> Booked:
    """What every run of this module booked."""
    return booked(2000, 4 * GIB)


def sizes_with(curves: Curves) -> JobSizes:
    """A history that profiles by `curves`, with the cold size of two cores and
    4 GiB, whose log keeps its INFO and WARN lines."""
    var sizes = JobSizes.with_cold(ColdSize(2000, 4 * GIB)).with_curves(curves)
    return sizes^.with_log(PlaceLog.capturing())


def cpu_series(points: List[UInt16], partial: Bool) raises -> CpuSeries:
    """A CPU series of `points` sixteenths of a core, one second a point."""
    var run_usec = UInt64(len(points)) * 1_000_000
    var series = CpuSeries.new(1, points.copy(), run_usec, partial)
    assert_true(Bool(series), "a CPU series that is not well formed")
    return series.take()


def memory_series(points: List[UInt32], partial: Bool) raises -> MemorySeries:
    """A memory series of `points` MiB, one second a point."""
    var run_usec = UInt64(len(points)) * 1_000_000
    var series = MemorySeries.new(1, points.copy(), run_usec, partial)
    assert_true(Bool(series), "a memory series that is not well formed")
    return series.take()


def run_output(
    code: Int32, cpu: Optional[CpuSeries], memory: Optional[MemorySeries]
) raises -> Output:
    """What the host reports of a run that exited with `code` and recorded `cpu`
    and `memory`: its CPU time is what its CPU series holds (ten seconds without
    one), a sixteenth of a core for a second being 62 500 microseconds."""
    var cpu_ns = UInt64(10_000_000_000)
    if cpu:
        var sixteenths = UInt64(0)
        ref points = cpu.value().points
        for i in range(len(points)):
            sixteenths += UInt64(points[i])
        cpu_ns = sixteenths * 62_500 * 1_000
    var reported = output(GIB, cpu_ns)
    reported.cpu_series = cpu.copy()
    reported.memory_series = memory.copy()
    return reported^


def run_ended(
    mut tables: Tables, id: String, class_: String, code: Int32, var reported: Output
) raises -> JobRecord:
    """The run of `class_` recorded as `id`, ended and freed in `tables` ten
    seconds after the last, that exited with `code` and reported `reported`."""
    var end = JobEnd.exited(code, reported^)
    return ran(tables, id, Optional[String](), of_class(class_, needs(0, 0)), bk(), end^)


def run_with(
    mut tables: Tables,
    id: String,
    class_: String,
    code: Int32,
    cpu: Optional[CpuSeries],
    memory: Optional[MemorySeries],
) raises -> JobRecord:
    """The run of `class_` recorded as `id`, ended and freed in `tables` ten
    seconds after the last, that exited with `code` and recorded `cpu` and
    `memory`; its CPU time is what its CPU series holds (ten seconds without
    one)."""
    return run_ended(tables, id, class_, code, run_output(code, cpu, memory))


def good(mut tables: Tables, id: String, class_: String, points: List[UInt16]) raises -> JobRecord:
    """A successful run of `class_` whose CPU series is `points` and which
    recorded no memory series."""
    var series = Optional[CpuSeries](cpu_series(points, False))
    return run_with(tables, id, class_, 0, series, Optional[MemorySeries]())


def good_like(template: JobRecord, id: String, class_: String, later_ns: UInt64) raises -> JobRecord:
    """`template`, an ended run that `good` recorded, as the run `id` of `class_`
    that was submitted, placed, started and ended `later_ns` nanoseconds after
    it: the record `good` would answer for it, without a pass through the store.
    For a test of many classes whose runs only teach the sizes (`freed_run`
    reads the ended record alone): each run through the store costs a copy of
    the whole store per commit."""
    var job = template.copy()
    job.id = JobId.parse(id)
    job.spec.labels = of_class(class_, needs(0, 0)).labels.copy()
    job.submitted_at = job.submitted_at.saturating_add(later_ns)
    if job.placed_at:
        job.placed_at = Optional[StoreTime](job.placed_at.value().saturating_add(later_ns))
    if job.started_at:
        job.started_at = Optional[StoreTime](job.started_at.value().saturating_add(later_ns))
    if job.ended_at:
        job.ended_at = Optional[StoreTime](job.ended_at.value().saturating_add(later_ns))
    return job^


def phased(burst: UInt16) -> List[UInt16]:
    """A 30 second series that is idle but for a burst of `burst` sixteenths of
    a core from the 20th second to the 24th."""
    var points = List[UInt16]()
    for i in range(30):
        if i >= 20 and i < 24:
            points.append(burst)
        else:
            points.append(0)
    return points^


def class_of(sizes: JobSizes, job: JobRecord) raises -> ClassProfile:
    """The profiles of `job`'s class in `sizes` (a copy); raises when the history
    keeps no profiles or has none for the class."""
    assert_true(Bool(sizes.profiles), "the history keeps no profiles")
    var found = sizes.profiles.value().classes.get(key_of(job))
    assert_true(Bool(found), "the class has no profiles")
    return found.take()


def checked(log: PlaceLog) -> List[String]:
    """The lines of a checked run written to `log` so far, emptied."""
    var out = List[String]()
    var lines = log.taken()
    for i in range(len(lines)):
        if "a run was checked against its class's profile" in lines[i]:
            out.append(lines[i].copy())
    return out^


def profile_lines(log: PlaceLog) -> List[String]:
    """The check lines and the lines saying the checks start, written to `log`
    so far, in order, emptied."""
    var out = List[String]()
    var lines = log.taken()
    for i in range(len(lines)):
        if lines[i].startswith(PREFIX) or lines[i].startswith(START):
            out.append(lines[i].copy())
    return out^


def drop_profiles_ended_by(mut sizes: JobSizes, ended_ms: UInt64) raises:
    """Drops from the profiles, as their bound drops classes, every class whose
    last run ended at or before `ended_ms`, keeping the others; the summaries
    the flat sizes read keep every class. The classes are bounded at the bytes
    of those whose last run ended after `ended_ms`, and the class whose last run
    ended latest is taken and put back, so that `put` drops the classes whose
    last run ended by then, the earliest first, as a farm's profiles drop a class
    idle for hours while busier classes learn. The profiles hold at least one
    class."""
    assert_true(Bool(sizes.profiles), "profiles are kept")
    var keys = sizes.profiles.value().classes.keys()
    var classes = sizes.profiles.value().classes.values()
    var later = 0
    for i in range(len(keys)):
        if classes[i].last_ended_ms > ended_ms:
            later += class_bytes(keys[i], classes[i])
    sizes.profiles.value().classes.set_bound(later)
    var by_end = sizes.profiles.value().classes.by_end_index()
    assert_true(len(by_end) > 0, "a class")
    var latest = by_end[len(by_end) - 1][1].copy()
    var taken = sizes.profiles.value().classes.take(latest)
    assert_true(Bool(taken), "the latest class")
    sizes.profiles.value().classes.put(latest, taken.take())
