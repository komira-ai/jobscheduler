# =============================================================================
# engine_jobs.mojo: the job allocations the engine holds: taking one up,
# holding it, letting it go, and bringing them to the job table's live
# allocations.
#
# The port of crates/js-sched-placer/src/jobs.rs, the `impl Engine` of its first
# half (`rank_hosts`, `take_job`, `hold_job`, `sync_jobs`, `still_held`,
# `job_cpu_used`, `job_failed`) and `Decided`'s companion `Waiting`. The walk
# over the queued jobs (`walk_jobs`, `walk_holding`, `walk_from`, `try_job`) is
# in `engine_walk` and `engine_try`; `holds_jobs_on`, `job_leases_on` and
# `port_held_on` are methods of `Engine`.
#
# The allocation table is the one record of what a job books on a host: its
# resources and its host ports. A booking freed (by the host's confirmation or
# the provider's absence) is let go, with its ports; a booking the engine does
# not hold (after a restart) is taken up before anything is placed, with the
# ports the table records for it, so it is never offered again and its job is
# never placed twice. Booked and releasing allocations both book, and both hold
# their ports until freed.
#
# Differences from Rust:
#
#   - Free functions that take the engine first.
#   - `sync_jobs` takes the jobs that run in a VM as a sorted list in place of the
#     predicate `is_vm`, which Rust asks only of an allocation the engine does
#     not hold: the caller reads them from the store before the call.
#   - `Waiting` is the tuple `(JobId, bool)` a walk answers for a job placed
#     nowhere: whether some open host could run it (it waits for room) or none
#     could.
# =============================================================================

from js_jobs import AllocationRecord, Booked
from js_sched.ordered import OrderedMap, set_contains, set_of
from js_sched.scheduler.gate_ops import place_only_on
from js_sched.scheduler.recover import take_in
from js_sched.scheduler.view import lease_cpu_used, leases_on, next_operation, set_provider_rank
from js_types import HostId, JobId
from js_types.sched import LeaseId, LeaseKind, WorkKey, WorkerId

from .engine import Engine, JobHold, Placed
from .engine_hosts import recovered_as, release
from .map import worker
from .room import OpenHost
from .walker import booking


struct Waiting(Copyable, Movable):
    """A walked job placed nowhere: whether some open host could run it (it
    waits for room) or none could."""

    var job: JobId
    """The job."""
    var capable: Bool
    """Whether some open host could run it."""

    def __init__(out self, var job: JobId, capable: Bool):
        """A job that waits, `capable` of some open host."""
        self.job = job^
        self.capable = capable


def rank_hosts(mut engine: Engine, open: OrderedMap[HostId, OpenHost]):
    """Tells the scheduler the machine provider of each host of `open`
    (`OpenHost.rank`), read again on every pass: the placements of the pass, and
    the marks and quiet hosts of the jobs that need the whole host, follow it."""
    for i in range(len(open)):
        set_provider_rank(engine.sched, worker(open.key_at(i)), open.value_at(i).rank.copy())


def take_job(
    mut engine: Engine,
    job: JobId,
    host: HostId,
    booked: Booked,
    var host_ports: List[UInt16],
    vm: Bool,
):
    """Takes up the allocation of `job` on `host`, booking `booked` and the host
    ports `host_ports`, and one VM slot as a VM lease when `vm` (the job runs in a
    VM), as a lease recovered after a restart is: held there (on a host that has
    not said hello yet, until its first heartbeat lists it or the engine's grace
    runs out), and never placed again by the engine alone."""
    var placed = Placed(LeaseId.new(0, engine.taken), next_operation(engine.sched))
    if engine.taken != UInt64.MAX:
        engine.taken += 1
    var key = WorkKey.new("job", job.as_str())
    var held = booking(booked)
    var resources = held[0].copy()
    var kind = LeaseKind.Action
    if vm:
        kind = LeaseKind.Vm
        resources = resources.with_vms(1)
    var recovered = recovered_as(placed, host, key, kind, resources, held[1])
    _ = take_in(engine.sched, recovered^)
    hold_job(engine, job, host, host_ports^, placed)


def hold_job(
    mut engine: Engine,
    job: JobId,
    host: HostId,
    var host_ports: List[UInt16],
    placed: Placed,
):
    """Records that the engine holds the allocation of `job` on `host` as
    `placed`, holding the host ports `host_ports`, and holds its operation to no
    host."""
    place_only_on(engine.sched, placed.operation, List[WorkerId]())
    engine.jobs.insert(job.copy(), JobHold(host.copy(), host_ports^, placed))


def still_held(engine: Engine, hold: JobHold) -> Bool:
    """Whether the scheduler still books `hold` on its host."""
    return set_contains(leases_on(engine.sched, worker(hold.host)), hold.placed.lease)


def sync_jobs(mut engine: Engine, live: List[AllocationRecord], vm_jobs: List[JobId]):
    """Brings the job allocations the engine holds to `live`, the live
    allocations of the job table: one the table no longer holds live, or holds on
    another host, is let go; one the scheduler gave up (its host silent past the
    engine's grace) is taken up again, since silence frees nothing; one the
    engine does not hold (the table's after a restart) is taken up, as a VM lease
    with its VM slot when its job is one of `vm_jobs` (a sorted set)."""
    var listed = OrderedMap[JobId, Int]()
    for i in range(len(live)):
        listed.insert(live[i].job.copy(), i)
    var stale = List[JobId]()
    for i in range(len(engine.jobs)):
        var job = engine.jobs.key_at(i)
        var hold = engine.jobs.value_at(i)
        var at = listed.get(job)
        var is_listed = False
        if at:
            is_listed = live[at.value()].host == hold.host
        if not is_listed or not still_held(engine, hold):
            stale.append(job^)
    for job in stale:
        job_failed(engine, job)
    var vms = set_of(vm_jobs)
    for i in range(len(listed)):
        var allocation = live[listed.value_at(i)].copy()
        if engine.jobs.contains(allocation.job):
            continue
        var vm = set_contains(vms, allocation.job)
        take_job(
            engine,
            allocation.job,
            allocation.host,
            allocation.booked,
            allocation.host_ports.copy(),
            vm,
        )


def job_cpu_used(mut engine: Engine, job: JobId, cpu_usage_usec: UInt64):
    """Tells the scheduler the CPU time the allocation of `job` used,
    `cpu_usage_usec` microseconds as its result reported it, for the
    plausibility check of its host's load readings. A job the engine does not
    hold changes nothing."""
    var hold = engine.jobs.get(job)
    if hold:
        lease_cpu_used(engine.sched, hold.value().placed.lease, cpu_usage_usec)


def job_failed(mut engine: Engine, job: JobId):
    """Lets go of the allocation of `job`: its placement was not committed, or
    the table no longer holds it live. Its booking is free again. A job the
    engine does not hold changes nothing."""
    var hold = engine.jobs.remove(job)
    if hold:
        release(engine, hold.value().placed)
