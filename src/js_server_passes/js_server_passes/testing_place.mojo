# =============================================================================
# testing_place.mojo: what the tests of the queued jobs placed by the engine
# share: hosts and placers over the job tables, queued jobs, runs to their
# exit and one pass of a placer.
#
# The port of the helpers of crates/js-lease-server/src/sched/jobs_tests.rs that
# the other tests of `sched/` import (`host`, `shape`, `clock`, `placer_on`,
# `open_hosts`, `open`, `sized`, `on_the_machine`, `booked`, `queue_spec`,
# `queue`, `state`, `run_to_exit`, `finish`, `pass`, `served`; the Rust `NONE` is `List[String]()`).
#
# Differences from the Rust code:
# - `pass_of` is Rust's `pass`: `pass` is not a name in Mojo. It takes the
#   job tables as `mut`, as the placer's pass does.
# - The placer's pass is told no start and no metrics: `NoStarts` of the placer
#   and `NoMetrics`, a sink that tells nothing.
# - `served` is a `Rig` of the pool of one host `h1` of 8 cores and 16 GiB
#   with `--placement js-sched`, that said hello claiming 16 cores and 32 GiB:
#   the store it runs on is `rig.store`.
# - `gib` and `priority` are numbers; `priority` is an `Int`.
# =============================================================================

from clock import ManualClock
from js_jobs import (
    Booked,
    Constraints,
    IdSource,
    Isolation,
    JobEnd,
    JobId,
    JobSpec,
    JobState,
    JobStore,
    Needs,
    NewJob,
    Output,
)
from js_placer.engine import Settings
from js_placer.pass_sinks import NoStarts
from js_placer.pass_sinks import PassMetrics as PlacerMetrics
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs
from js_placer.room import OpenHost
from js_sched.ordered import OrderedMap
from js_state import Store
from js_types import HostId, Resources, Shape, TextMap

from .alloc import Freed, free_allocation
from .testing import spec
from .testing_engine import GIB, Rig, T0, hello_of, pool, rig, config_of, rig_of


struct NoMetrics(PlacerMetrics, Copyable, Movable):
    """A sink for a pass that tells its metrics nothing."""

    def __init__(out self):
        """The sink."""
        pass

    def job_placed(self, waited_ns: UInt64):
        """Tells nothing."""
        pass

    def store_write_failed(self):
        """Tells nothing."""
        pass


def host(name: String) raises -> HostId:
    """The host `name`."""
    return HostId.new(name)


def shape() raises -> Shape:
    """A host of 8 cores and 16 GiB, with an `arch`."""
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    return Shape.new(Resources.new(8000, 16 * GIB, 0, Optional[String]()), caps^)


def clock() -> ManualClock:
    """A clock at `T0` milliseconds."""
    return ManualClock(T0 * 1_000_000)


def placer_on(clock: ManualClock, hosts: List[String]) raises -> SchedPlacer[ManualClock]:
    """A placer on `clock` whose engine was told of `hosts` saying hello, each
    of `shape`."""
    var placer = SchedPlacer[ManualClock](Settings(), clock.copy())
    for name in hosts:
        placer.host_up(host(name), shape())
    return placer^


def open_hosts(names: List[String], host_jobs: Bool) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts `names`, each advertising no network and no port, and
    `host_jobs` for whether each reported that it runs host jobs."""
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        var offer = OpenHost()
        offer.host_jobs = host_jobs
        open.insert(host(name), offer^)
    return open^


def open(names: List[String]) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts `names`, each advertising no network and no port, and none
    running host jobs."""
    return open_hosts(names, False)


def sized(gib: UInt64) raises -> JobSpec:
    """A job asking for one core and `gib` GiB."""
    var job = spec(None)
    job.needs = Needs.shape(Resources.new(1000, gib * GIB, 0, Optional[String]()))
    return job^


def on_the_machine(gib: UInt64) raises -> JobSpec:
    """A job asking for one core and `gib` GiB that runs on the machine itself."""
    var job = sized(gib)
    var constraints = Constraints.default()
    constraints.isolation = Isolation.Host
    job.constraints = constraints^
    return job^


def booked(gib: UInt64) -> Booked:
    """A booking of one core and `gib` GiB."""
    return Booked.shape(1000, gib * GIB, 0, 0, 0)


def queue_spec[S: Store, I: IdSource](jobs: JobStore[S, I], id: String, var job: JobSpec, priority: Int) raises -> JobId:
    """Records the job `id`, queued with `job` at `priority`."""
    var new = NewJob(id=Optional[JobId](JobId.parse(id)), spec=job^, priority=Int32(priority), client=None)
    return jobs.insert_queued(new).record.id.copy()


def queue[S: Store, I: IdSource](jobs: JobStore[S, I], id: String, gib: UInt64, priority: Int) raises -> JobId:
    """Records the job `id`, queued asking for `gib` GiB at `priority`."""
    return queue_spec(jobs, id, sized(gib), priority)


def state[S: Store, I: IdSource](jobs: JobStore[S, I], id: String) raises -> JobState:
    """The state of the job `id`."""
    return jobs.get_job(JobId.parse(id)).value().state


def run_to_exit[S: Store, I: IdSource](jobs: JobStore[S, I], id: JobId) raises:
    """Runs the placed job `id` to its exit."""
    _ = jobs.transition(id, JobState.Placed, JobState.Starting)
    _ = jobs.transition(id, JobState.Starting, JobState.Running)
    _ = jobs.end_job(id, JobEnd.exited(0, Output()))


def finish[S: Store, I: IdSource](jobs: JobStore[S, I], id: JobId) raises:
    """Runs the placed job `id` to its exit and frees its allocation on its
    host's confirmation."""
    run_to_exit(jobs, id)
    _ = free_allocation(jobs, id, Freed.HostConfirmed)


def pass_of[
    S: Store, I: IdSource
](placer: SchedPlacer[ManualClock], mut jobs: JobStore[S, I], names: List[String]) raises -> List[String]:
    """One pass of `placer` over `jobs` on the hosts `names`: the jobs it
    placed."""
    var placed = place_jobs(placer, jobs, open(names), NoStarts(), NoMetrics())
    var out = List[String]()
    for id in placed:
        out.append(String(id))
    return out^


def served() raises -> Rig:
    """The agent side of a server under `--placement js-sched` holding job
    tables over a store that can fail, with `h1` registered."""
    var extra = List[String]()
    extra.append("--placement")
    extra.append("js-sched")
    var built = rig(pool(1, 8000, ""), List[String](), extra)
    built.hello(hello_of("h1", 16_000, 32 * GIB))
    return built^
