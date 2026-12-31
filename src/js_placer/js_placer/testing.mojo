# =============================================================================
# testing.mojo: what the placer's tests share: the job tables on the in-memory
# store behind the wrapper that fails or races a commit, a clock the tests move
# by hand, the farm time and the store time of a number of milliseconds, a host
# id, a job spec and the test of whether a request can run on a host.
#
# The port of the parts of crates/js-sched-placer/src/whole_jobs_rig.rs the
# tests of this package use (`Tables`, `at`, `store`, `host`, `spec_of`) and of
# `Request::runnable_on` of crates/js-sched/src/input.rs.
#
# Differences from Rust:
#
#   - `Tables.store` is a `TestStore` (testing_store.mojo), which wraps `Fake`
#     alone; the `Interfere` of `js_jobs_suite` is not used.
#   - `Tables.hold` (the `hold` of Rust's `Rig`, which the tests of the room
#     use) records the job `id` and places it on `on` booked as `booked`.
#   - `Tables.submit_with` takes the whole spec, not the needs and the wall
#     limit: `spec_of` builds one of those.
#   - `Tables.set_ms` is forward only and saturates, as Rust's does; the store
#     moves the clock on by itself with every commit, so the time it reaches
#     may already be past `ms`.
#   - `runnable_on` is a free function: `js_sched` does not have the method.
#   - `at` and `store` do not raise; `host`, `spec_of` and `Tables()` raise
#     where Rust would `unwrap`.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_caps import NodeCaps
from js_jobs import (
    AllocationRecord,
    Booked,
    ClientName,
    Constraints,
    DeclaredPort,
    JobCallback,
    JobFiles,
    JobRecord,
    JobSpec,
    JobStore,
    Needs,
    NetworkPolicy,
    NewJob,
    RandomIds,
    VmJob,
)
from js_jobs._ordered import OrderedMap
from js_sched import Request
from js_state import StoreTime
from js_types import HistoryKey, HostId, ImageDigestRef, JobId, Labels, Resources, RetryPolicy
from js_wire import HostPort, JobMount, Layer
from js_types.sched import FarmTime
from js_types.sched import Resources as SchedResources

from .testing_store import TestStore


def at(ms: UInt64) -> FarmTime:
    """`ms` milliseconds on the scheduler's clock."""
    return FarmTime.from_millis(ms)


def store(ms: UInt64) -> StoreTime:
    """`ms` milliseconds on the store's clock."""
    return StoreTime(ms * 1_000_000)


def host(name: String) raises -> HostId:
    """The host `name`; raises when it is not a host id."""
    return HostId.new(name)


def spec_of(needs: Needs, wall_limit_secs: UInt64) raises -> JobSpec:
    """A job that asks for `needs` and may run `wall_limit_secs`: the image
    `team/app` by digest, the command `run`, no host constraint, no network and
    nothing else."""
    var image = Optional[ImageDigestRef](ImageDigestRef.parse("team/app@sha256:" + "a" * 64))
    var command = List[String]()
    command.append("run")
    return JobSpec(
        image=image^,
        command=command^,
        args=List[String](),
        env=OrderedMap[String, String](),
        needs=needs.copy(),
        constraints=Constraints.default(),
        wall_limit_secs=wall_limit_secs,
        network=NetworkPolicy.Nothing,
        ports=List[DeclaredPort](),
        files=JobFiles(),
        labels=Labels(),
        layers=List[Layer](),
        mounts=List[JobMount](),
        host_ports=List[HostPort](),
        history_key=Optional[HistoryKey](),
        retry=Optional[RetryPolicy](),
        callback=Optional[JobCallback](),
        vm=Optional[VmJob](),
    )


def runnable_on(request: Request, caps: NodeCaps, capacity: SchedResources) -> Bool:
    """Whether `request` can run on a node of `caps` and `capacity`: one of the
    node's drivers serves the request's lease kind, the node's capabilities meet
    the request's needs, and the capacity holds the request's demand."""
    var served = False
    var drivers = request.kind.drivers()
    for i in range(len(drivers)):
        if caps.drivers.contains(drivers[i]):
            served = True
    return served and request.needs.matches(caps) and capacity.fits(request.demand())


struct Tables(Movable):
    """The job tables over the in-memory store, behind the wrapper that fails or
    races a commit, on a clock at zero."""

    var clock: ManualClock
    """The store's clock; moved by `set_ms`, and by each commit."""
    var store: ArcPointer[TestStore]
    """The wrapped store."""
    var jobs: JobStore[TestStore, RandomIds]
    """The job tables."""

    def __init__(out self) raises:
        """Empty tables on a clock at zero."""
        self.clock = ManualClock()
        self.store = ArcPointer[TestStore](TestStore.new(self.clock))
        self.jobs = JobStore[TestStore, RandomIds].new(self.store, RandomIds())

    def set_ms(self, ms: UInt64):
        """Moves the store's clock to `ms` milliseconds, never back."""
        var now = self.clock.now_ns() // 1_000_000
        if ms > now:
            self.clock.advance_ns((ms - now) * 1_000_000)

    def submit_with(self, id: String, var spec: JobSpec) raises -> JobRecord:
        """Records the queued job `id` of `spec`, at the store's time now."""
        var new = NewJob(
            id=Optional[JobId](JobId.parse(id)),
            spec=spec^,
            priority=0,
            client=Optional[ClientName](),
        )
        return self.jobs.insert_queued(new).record.copy()

    def hold(self, id: String, on: HostId, booked: Booked) raises -> AllocationRecord:
        """Records the job `id`, which asks for what `booked` books (the whole
        host when it books that), and places it on `on` booked as `booked`: the
        allocation row."""
        var needs = Needs.whole_host()
        if booked.is_shape():
            needs = Needs.shape(Resources.new(booked.cpu_millis, booked.memory_bytes, 0, Optional[String]()))
        var job = JobId.parse(id)
        _ = self.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](job.copy()),
                spec=spec_of(needs, 600),
                priority=0,
                client=Optional[ClientName](),
            )
        )
        var placed = self.jobs.place(job, on.copy(), booked)
        return placed[1].copy()
