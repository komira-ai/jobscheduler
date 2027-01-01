# =============================================================================
# testing_sizes.mojo: what the tests of the teaching of the job sizes share: the
# ended jobs of a rig, the sizes of a host of eight cores, the pass that books
# the queued jobs from their classes' histories, and the line a log said.
#
# The port of the helpers of crates/js-lease-server/src/job_sizes_tests.rs:
# `MEASURED`, `ran`, `capture`/`said`, `on_host_a` and `naming_nothing`; of the
# part of `SchedPlacer::place_jobs` those tests read: `sizes_pass`; and of the
# helpers of job_sizes_busy_tests.rs: `all_said`, and the pauses a start is
# given (`NoPause`, Rust's `&|_| {}`, and `RecordedPause`, its closures that
# push the wait onto a list).
#
# This module is in the package, not in `tests/`, so that the tests share one
# copy and its lines are measured.
#
# Differences from the Rust code:
# - `capture` is `PlaceLog.capturing_targets()` on the `JobSizes` (the sizes'
#   log, js_placer.log); `said` reads its lines and takes the target off the
#   line as Rust's helper takes the module path.
# - `on_host_a` gives the `JobSizes` the bounds of a host of eight cores and
#   16 GiB (`set_bounds`), as `host_up` does the placer's.
# - `sizes_pass` is the placer's pass without the engine: it teaches the sizes
#   the allocations freed since the last pass (`learn_freed`), books each
#   queued job as `sized` says on host `a`, counts the allocation live
#   (`placed`) and writes the sizes (`write_sizes`). It answers the ids placed.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal

from clock import ManualClock

from js_jobs import (
    Booked,
    CpuPeak,
    CpuThrottle,
    EndReason,
    IdSource,
    JobEnd,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    NewJob,
    Output,
    ResourceUsage,
)
from js_placer import JobSizes, learn_freed, placed, set_bounds, write_sizes
from js_placer import sized as sized_job
from js_placer.log import PlaceLog
from js_placer.sizes_base import bounds_of, day_of
from js_placer.testing_sizes import capacity
from js_sizing import GIB
from js_state import Store
from js_types import HostId, RetryPolicy
from js_types.sched import FarmTime
from js_types.sched import Resources as SchedResources

from .sizes import Pause
from .testing import Tables, secs, spec
from .testing import sized as sized_spec

# The prefix a line of the teaching has before its message.
comptime _PREFIX: String = "js_lease_server::job_sizes: "


def measured() -> ResourceUsage:
    """What a host of a measured run reported: 40 s of CPU and a 512 MiB
    peak."""
    return ResourceUsage(
        cpu_time_ns=secs(40),
        peak_memory_bytes=UInt64(1) << 29,
        cpu_throttle=Optional[CpuThrottle](),
        cpu_pressure_some_ns=Optional[UInt64](),
        cpu_peak=Optional[CpuPeak](),
        peak_swap_bytes=Optional[UInt64](),
        peak_open_files=Optional[UInt64](),
    )


def ran(r: Tables, name: String, usage: Optional[ResourceUsage]) raises:
    """Runs the job `name` to its exit with `usage` as what its host reported:
    queued, placed on host `a` booking 1500 millicores and 1 GiB, started, run
    for a minute and ended with exit code 0."""
    ran_on(r.jobs, r.clock, name, usage)


def ran_on[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I],
    clock: ManualClock,
    name: String,
    usage: Optional[ResourceUsage],
) raises:
    """`ran` on any job store, with the manual clock `clock` that the store
    reads."""
    var id = JobId.parse(name)
    _ = jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=spec(Optional[RetryPolicy]()),
            priority=0,
            client=None,
        )
    )
    _ = jobs.place(
        id.copy(), HostId.new("a"), Booked.shape(1500, UInt64(1) << 30, 0, 0, 0)
    )
    _ = jobs.transition(id, JobState.Placed, JobState.Starting)
    _ = jobs.transition(id, JobState.Starting, JobState.Running)
    clock.advance_ns(secs(60))
    var output = Output()
    output.usage = usage.copy()
    _ = jobs.end_and_free(id, JobEnd.exited(0, output^), EndReason.Exited)


def on_host_a() raises -> JobSizes:
    """Sizes of the placer that knows the host `a` of eight cores and 16 GiB,
    with its log capturing the lines (`said`)."""
    var sizes = JobSizes()
    sizes.log = PlaceLog.capturing_targets()
    var hosts = List[SchedResources]()
    hosts.append(capacity(8000, 16 * GIB))
    set_bounds(sizes, bounds_of(hosts))
    return sizes^


def naming_nothing[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String) raises -> JobId:
    """Records the queued job `name` of the rig's class, naming no CPU and no
    memory."""
    var id = JobId.parse(name)
    _ = jobs.insert_queued(
        NewJob(
            id=Optional[JobId](id.copy()),
            spec=sized_spec(Optional[RetryPolicy]()),
            priority=0,
            client=None,
        )
    )
    return id^


def sizes_pass[
    S: Store, I: IdSource
](jobs: JobStore[S, I], mut sizes: JobSizes, now: FarmTime) raises -> List[JobId]:
    """A pass over the job tables at `now`: teaches the sizes the allocations
    freed since the last pass, books each queued job as `sized` says, places it
    on host `a`, and writes the sizes. The ids of the jobs placed."""
    var rows = jobs.live_allocations()
    learn_freed(jobs, sizes, rows)
    var queue = jobs.queued()
    var out = List[JobId]()
    for i in range(len(queue)):
        var job = sized_job(sizes, queue[i], day_of(now))
        var books = job.spec.needs.resources()
        var share = Booked.shape(
            books.cpu_millis(),
            books.memory_bytes(),
            books.disk_bytes(),
            books.gpus(),
            books.open_files(),
        )
        _ = jobs.place(queue[i].id, HostId.new("a"), share)
        placed(sizes, queue[i].id, share)
        out.append(queue[i].id.copy())
    write_sizes(jobs, sizes)
    return out^


def said(lines: List[String], message: String) raises -> String:
    """The one line of `lines` that holds `message`, without the target: its
    level, message and fields. Raises when no line, or more than one, does."""
    var found = List[String]()
    for i in range(len(lines)):
        if lines[i].find(message).or_else(-1) >= 0:
            found.append(lines[i].replace(_PREFIX, ""))
    assert_equal(
        len(found),
        1,
        "expected one line holding '" + message + "', found " + String(len(found)),
    )
    return found[0].copy()


def all_said(lines: List[String], message: String) -> List[String]:
    """The lines of `lines` that hold `message`, without the target: each its
    level, message and fields."""
    var found = List[String]()
    for i in range(len(lines)):
        if lines[i].find(message).or_else(-1) >= 0:
            found.append(lines[i].replace(_PREFIX, ""))
    return found^


struct NoPause(Pause):
    """A pause that does not wait and records nothing."""

    def __init__(out self):
        pass

    def wait(self, duration_ns: UInt64):
        """Does nothing."""
        pass


struct RecordedPause(Copyable, Movable, Pause):
    """A pause that waits for nothing and records each wait it is given; the
    copies of it share the record."""

    var _waits: ArcPointer[List[UInt64]]

    def __init__(out self):
        self._waits = ArcPointer[List[UInt64]](List[UInt64]())

    def wait(self, duration_ns: UInt64):
        """Records `duration_ns`."""
        self._waits[].append(duration_ns)

    def waits(self) -> List[UInt64]:
        """The waits given so far, in order."""
        return self._waits[].copy()
