# =============================================================================
# testing_sizes.mojo: what the tests of the placer's sizes share: the job
# records of runs that ended, the needs and the bookings of a test, and the pass
# that books the queued jobs from their classes' histories.
#
# The port of the helpers of crates/js-sched-placer/src/sizes_tests.rs
# (`capacity`, `bounds`, `needs`, `booked`, `of_class`, `output`, `exited`,
# `ran`, `ran_for`, `runs`, `taught`, `size`, `queued`, `queued_by`, `submit`,
# `submit_by`, `finish`, `finish_at`, `allocation`) and of the pass its tests run
# the sizes through.
#
# Differences from Rust:
#
#   - A job's id and client are two arguments of `ran` and `ran_for`, not a
#     tuple; a duration is a `UInt64` of nanoseconds.
#   - `sizes_pass` is not `SchedPlacer::place_jobs_with` (the engine is not in
#     this package): it reads the live allocations and teaches the sizes the
#     freed ones (`learn_freed`), then for each queued job takes the sized needs
#     as the booking, places the job on host `a`, counts the allocation live
#     (`placed`) and writes the sizes (`write_sizes`), and answers the ids
#     placed. It sets no bounds and logs nothing.
#   - `finish_at`, `finish`, `submit` and `submit_by` take the tables by
#     reference as Rust does; the helpers that read no store and parse nothing
#     do not raise.
# =============================================================================

from std.testing import assert_true

from js_caps import TextMap
from js_jobs import (
    Booked,
    ClientName,
    CpuPeak,
    CpuThrottle,
    EndReason,
    JobEnd,
    JobId,
    JobRecord,
    JobSpec,
    JobState,
    Needs,
    NewJob,
    Output,
    ResourceUsage,
)
from js_sizing import Bounds, Day, GIB, MIB
from js_types import Labels, Resources, SIZE_CLASS_LABEL
from js_types.sched import FarmTime
from js_types.sched import Resources as SchedResources

from .sizes import JobSizes
from .sizes_base import ColdSize, bounds_of, day_of
from .sizes_mean_on import set_bounds
from .sizes_observe_on import learn_freed, observe, placed
from .sizes_on import sized
from .sizes_stored_on import write_sizes
from .testing import Tables, host, spec_of

# The cold size of the tests of the sizes: two cores and 4 GiB, a quarter of
# `bounds`'s host memory, so that a cold booking leaves the host room.
comptime MODULE_COLD = ColdSize(2000, 4 * GIB)


def capacity(cpu_millis: UInt64, memory_bytes: UInt64) -> SchedResources:
    """A host's bookable capacity: `cpu_millis` and `memory_bytes`."""
    return SchedResources(
        cpu_millis=cpu_millis,
        memory_bytes=memory_bytes,
        gpus=0,
        vms=0,
        disk_bytes=0,
        leases=Optional[UInt64](),
    )


def bounds() raises -> Bounds:
    """The bounds of one host of 32 cores (a class books at most eight of them)
    and 16 GiB; `JobSizes.with_cold(MODULE_COLD)` puts its cold booking at two
    cores and 4 GiB."""
    var hosts = List[SchedResources]()
    hosts.append(capacity(32_000, 16 * GIB))
    var found = bounds_of(hosts)
    assert_true(Bool(found), "testing_sizes: the bounds of one host")
    return found.value()


def needs(cpu_millis: UInt64, memory_bytes: UInt64) raises -> Needs:
    """Needs of `cpu_millis` and `memory_bytes`."""
    return Needs.shape(Resources.new(cpu_millis, memory_bytes, 0, Optional[String]()))


def booked(cpu_millis: UInt64, memory_bytes: UInt64) -> Booked:
    """A share booked at `cpu_millis` and `memory_bytes`."""
    return Booked.shape(cpu_millis, memory_bytes, 0, 0, 0)


def of_class(class_: String, needs: Needs) raises -> JobSpec:
    """The spec of a job of the class `class_` (by its label) that asks for
    `needs`."""
    var spec = spec_of(needs, 600)
    var caller = TextMap()
    _ = caller.insert(String(SIZE_CLASS_LABEL), class_)
    spec.labels = Labels.from_caller(caller)
    return spec^


def output(peak: UInt64, cpu_ns: UInt64) -> Output:
    """What the host of a new agent reported: `peak` bytes at most and `cpu_ns`
    of CPU time, no CPU pressure and no throttled period, and a CPU peak equal
    to the run's mean over the ten seconds `ran` gives each run."""
    var out = Output()
    out.usage = Optional[ResourceUsage](
        ResourceUsage(
            cpu_time_ns=cpu_ns,
            peak_memory_bytes=peak,
            cpu_throttle=Optional[CpuThrottle](CpuThrottle(0, 0)),
            cpu_pressure_some_ns=Optional[UInt64](0),
            cpu_peak=Optional[CpuPeak](CpuPeak(cpu_ns // 1_000_000 // 10, 5_000_000)),
            peak_swap_bytes=Optional[UInt64](),
            peak_open_files=Optional[UInt64](),
        )
    )
    return out^


def exited(code: Int32, peak: UInt64, cpu_ns: UInt64) -> JobEnd:
    """An exit with `code` after using `peak` bytes and `cpu_ns` of CPU time."""
    return JobEnd.exited(code, output(peak, cpu_ns))


def _client_of(client: Optional[String]) raises -> Optional[ClientName]:
    """The client name of `client`, if any."""
    if client:
        return Optional[ClientName](ClientName.parse(client.value()))
    return Optional[ClientName]()


def ran_for(
    mut tables: Tables,
    id: String,
    client: Optional[String],
    spec: JobSpec,
    booked: Booked,
    end: JobEnd,
    wall_ns: UInt64,
) raises -> JobRecord:
    """Records the job `id` of `spec` (for `client`, when one is given), places
    it booked as `booked`, starts it, ends it as `end` after `wall_ns`
    nanoseconds of the store's clock and frees its allocation: the ended
    record."""
    var job = JobId.parse(id)
    _ = tables.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](job.copy()),
            spec=spec.copy(),
            priority=0,
            client=_client_of(client),
        )
    )
    _ = tables.jobs.place(job, host("a"), booked)
    _ = tables.jobs.transition(job, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(job, JobState.Starting, JobState.Running)
    tables.clock.advance_ns(wall_ns)
    var ended = tables.jobs.end_and_free(job, end.copy(), EndReason.Exited)
    return ended[0].copy()


def ran(
    mut tables: Tables,
    id: String,
    client: Optional[String],
    spec: JobSpec,
    booked: Booked,
    end: JobEnd,
) raises -> JobRecord:
    """`ran_for` with a wall time of ten seconds."""
    return ran_for(tables, id, client, spec, booked, end, 10_000_000_000)


def runs(
    mut tables: Tables,
    prefix: String,
    n: Int,
    class_: String,
    booked: Booked,
    end: JobEnd,
) raises -> List[JobRecord]:
    """`n` runs of `class_` booked as `booked`, each ending as `end` gives: the
    ended records, for the ids `<prefix>-<k>`."""
    var out = List[JobRecord]()
    for k in range(n):
        out.append(
            ran(
                tables,
                prefix + "-" + String(k),
                Optional[String](),
                of_class(class_, needs(0, 0)),
                booked,
                end,
            )
        )
    return out^


def taught(jobs: List[JobRecord], booked: Booked) raises -> JobSizes:
    """Sizes taught `jobs` (each booked as `booked`) under `bounds`."""
    var sizes = JobSizes.with_cold(MODULE_COLD)
    set_bounds(sizes, Optional[Bounds](bounds()))
    for i in range(len(jobs)):
        assert_true(
            observe(sizes, jobs[i], booked),
            String(jobs[i].id.as_str()) + " teaches a run",
        )
    return sizes^


def size(sizes: JobSizes, job: JobRecord) raises -> Tuple[UInt64, UInt64]:
    """The CPU and memory `sizes` books for the queued job `job` on day 0."""
    var got = sized(sizes, job, Day(0))
    assert_true(
        got.spec.needs.is_shape(), "testing_sizes: a share is sized as a share"
    )
    var resources = got.spec.needs.resources()
    return (resources.cpu_millis(), resources.memory_bytes())


def queued_by(
    client: Optional[String], id: String, spec: JobSpec
) raises -> JobRecord:
    """A queued job of `spec` submitted by `client`, recorded in fresh tables as
    `id`."""
    var tables = Tables()
    var named = _client_of(client)
    var parsed = JobId.parse(id)
    var new = NewJob(
        id=Optional[JobId](parsed^),
        spec=spec.copy(),
        priority=0,
        client=named^,
    )
    return tables.jobs.insert_queued(new).record.copy()


def queued(id: String, spec: JobSpec) raises -> JobRecord:
    """A queued job of `spec`, recorded in fresh tables as `id`."""
    return queued_by(Optional[String](), id, spec)


def allocation(tables: Tables, id: String) raises -> Booked:
    """What the allocation of `id` books."""
    var row = tables.jobs.get_allocation(JobId.parse(id))
    return row.value().booked


def submit_by(tables: Tables, id: String, class_: String, client: Optional[String]) raises:
    """Records the queued job `id` of `class_` that books nothing, submitted by
    `client`."""
    _ = tables.jobs.insert_queued(
        NewJob(
            id=Optional[JobId](JobId.parse(id)),
            spec=of_class(class_, needs(0, 0)),
            priority=0,
            client=_client_of(client),
        )
    )


def submit(tables: Tables, id: String, class_: String) raises:
    """Records the queued job `id` of `class_` that books nothing."""
    submit_by(tables, id, class_, Optional[String]())


def finish_at(mut tables: Tables, id: String, peak: UInt64) raises:
    """Starts the placed job `id` and ends it with a peak of `peak` bytes and
    three cores, freeing it."""
    var job = JobId.parse(id)
    _ = tables.jobs.transition(job, JobState.Placed, JobState.Starting)
    _ = tables.jobs.transition(job, JobState.Starting, JobState.Running)
    tables.clock.advance_ns(10_000_000_000)
    _ = tables.jobs.end_and_free(job, exited(0, peak, 30_000_000_000), EndReason.Exited)


def finish(mut tables: Tables, id: String) raises:
    """Starts the placed job `id` and ends it with a 2 GiB peak and three
    cores, freeing it."""
    finish_at(tables, id, 2 * GIB)


def sizes_pass(mut tables: Tables, mut sizes: JobSizes, now: FarmTime) raises -> List[JobId]:
    """A pass over the job tables at `now`: teaches the sizes the allocations
    freed since the last pass, books each queued job as `sized` says, places it
    on host `a`, and writes the sizes. The ids of the jobs placed."""
    var rows = tables.jobs.live_allocations()
    learn_freed(tables.jobs, sizes, rows)
    var queue = tables.jobs.queued()
    var out = List[JobId]()
    for i in range(len(queue)):
        var job = sized(sizes, queue[i], day_of(now))
        var books = job.spec.needs.resources()
        var share = Booked.shape(
            books.cpu_millis(),
            books.memory_bytes(),
            books.disk_bytes(),
            books.gpus(),
            books.open_files(),
        )
        _ = tables.jobs.place(queue[i].id, host("a"), share)
        placed(sizes, queue[i].id, share)
        out.append(queue[i].id.copy())
    write_sizes(tables.jobs, sizes)
    return out^
