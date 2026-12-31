# =============================================================================
# view.mojo: the reads of a scheduler: where an operation is and why it waits,
# what each worker holds and is charged, and the counters of admission; with the
# small setters that feed it (`set_cost`, `lease_cpu_used`, `set_provider_rank`).
#
# The port of crates/js-sched/src/scheduler/view.rs, rank.rs (`set_provider_rank`,
# `provider_rank`), ids.rs (`next_seq`, `seqs_left`) and host_end.rs
# (`host_end`, `max_wall`, `cap_wall`, `host_end_ms`, `lease_host_end`).
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first (`mut` where Rust has `&mut self`).
# - The Rust accessors that return a reference return an owned copy; the iterators
#   `unfinished`, `queued` and `not_held` return lists.
# - `(u64, u64)` figures are a `Charge`; `shape_demoted_runs` answers `RunsLeft`; a max
#   wall time is `UInt64` nanoseconds.
# - `avoided` here is the scheduler's read of every operation's avoid set; the pick of
#   the workers a request avoids in a round is `servable.avoided`.
# =============================================================================

from js_caps import NodeCaps
from js_sched.admission.profile import HORIZON_MINUTES
from js_sched.admission.counters import LoadCounters, Prediction
from js_sched.admission.guard import RunsLeft
from js_sched.admission.state import LoadView
from js_sched.cordon import Cordon
from js_sched.input import Request
from js_sched.load import Charge, H_PLUS
from js_sched.ordered import OrderedMap
from js_sched.provider_rank import ProviderRank
from js_sched.refusal import Refusals
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.queueing import charging
from js_sched.scheduler.servable.servable import charge_on
from js_sched.scheduler.servable.verdict import cordoned_could as servable_cordoned_could
from js_sched.state import OpState
from js_sched.unservable import Unservable
from js_types.sched import (
    FarmRun,
    FarmTime,
    LeaseId,
    NodePhase,
    OperationId,
    Qos,
    Resources,
    WaiterId,
    WorkerId,
)
from js_types.sched.usage import LeaseCost


def waiting(s: Scheduler, operation: OperationId) -> Optional[String]:
    """Why no live worker can run `operation` now, while it is queued and none can."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[String]()
    ref op = s.ops.value_ref(at)
    if not op.unservable:
        return Optional[String]()
    return Optional[String](op.unservable.value().text)


def unservable(s: Scheduler, operation: OperationId) -> Optional[Unservable]:
    """`waiting` as a value: the cause, to match on, count or group by."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[Unservable]()
    ref op = s.ops.value_ref(at)
    if not op.unservable:
        return Optional[Unservable]()
    return Optional[Unservable](op.unservable.value().reason.copy())


def request(s: Scheduler, operation: OperationId) -> Optional[Request]:
    """The request `operation` was submitted with, if the scheduler holds it."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[Request]()
    return Optional[Request](s.ops.value_ref(at).request.copy())


def cordoned_could(s: Scheduler, operation: OperationId) -> List[WorkerId]:
    """The cordoned (or not serving) live workers that could run `operation` if
    placement used them; empty for an operation not held."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return List[WorkerId]()
    return servable_cordoned_could(
        s.workers, s.cordons, s.now, s.ops.value_ref(at).request
    )


def state(s: Scheduler, operation: OperationId) -> Optional[OpState]:
    """Where `operation` is, if it exists: it was submitted, and is unfinished or
    finished within the retention."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[OpState]()
    return Optional[OpState](s.ops.value_ref(at).state.copy())


def farm_runs(s: Scheduler, operation: OperationId) -> Optional[List[FarmRun]]:
    """The runs of `operation` that ended as the farm's fault, oldest first;
    empty once the scheduler no longer holds it."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[List[FarmRun]]()
    return Optional[List[FarmRun]](s.ops.value_ref(at).farm_runs.copy())


def avoided(s: Scheduler) -> OrderedMap[OperationId, List[WorkerId]]:
    """The workers placement skips for each operation that has any: the ones its
    runs ended on as the farm's fault."""
    var out = OrderedMap[OperationId, List[WorkerId]]()
    for i in range(len(s.ops)):
        ref op = s.ops.value_ref(i)
        if len(op.avoid) > 0:
            out.insert(s.ops.key_at(i), op.avoid.copy())
    return out^


def twin(s: Scheduler, request: Request) -> Optional[OperationId]:
    """The operation in flight that a submission of `request` would join."""
    if not request.joinable():
        return Optional[OperationId]()
    return s.in_flight.get(request.key)


def next_operation(s: Scheduler) -> OperationId:
    """The id the next operation that joins no twin gets."""
    return OperationId(value=s.next_op)


def unfinished(s: Scheduler) -> List[OperationId]:
    """Every operation not finished, in id order: the ones a successor process
    takes up."""
    var out = List[OperationId]()
    for i in range(len(s.ops)):
        if not s.ops.value_ref(i).state.is_done():
            out.append(s.ops.key_at(i))
    return out^


def waiters(s: Scheduler, operation: OperationId) -> Optional[List[WaiterId]]:
    """The waiters attached to `operation`, in attach order."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[List[WaiterId]]()
    return Optional[List[WaiterId]](s.ops.value_ref(at).waiters.copy())


def size_key(s: Scheduler, operation: OperationId) -> Optional[UInt64]:
    """The size key `operation` was given (`set_size_key`), if it has one."""
    return s.size_keys.get(operation)


def qos(s: Scheduler, operation: OperationId) -> Optional[Qos]:
    """The QoS level `operation` is queued at (raised when a more urgent caller
    joins)."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[Qos]()
    return Optional[Qos](s.ops.value_ref(at).request.qos.copy())


def term(s: Scheduler) -> UInt64:
    """The leader term this scheduler grants leases under."""
    return s.term


def queued_len(s: Scheduler) -> Int:
    """How many operations wait for a lease."""
    return len(s.queue)


def leases_held(s: Scheduler) -> Int:
    """How many leases are held (granted or running), on all workers."""
    return len(s.held)


def queued(s: Scheduler) -> List[OperationId]:
    """Queued operations in the order placement will consider them."""
    var out = List[OperationId]()
    for key in s.queue:
        out.append(key.id)
    return out^


def cordon(s: Scheduler, worker: WorkerId) -> Optional[Cordon]:
    """Whether `worker` is cordoned, and where its drain is; empty while
    placement uses it."""
    return s.cordons.get(worker)


def leases_on(s: Scheduler, worker: WorkerId) -> List[LeaseId]:
    """The leases `worker` holds (granted or running), in lease order."""
    var out = List[LeaseId]()
    for i in range(len(s.held)):
        var at = s.ops.index_of(s.held.value_ref(i).operation)
        var holding = s.ops.value_ref(at).state.holding()
        if holding and holding.value().worker == worker:
            out.append(s.held.key_at(i))
    return out^


def phase(s: Scheduler, worker: WorkerId) -> Optional[NodePhase]:
    """What `worker`'s newest `Hello` says it is doing (`Event.Phase`), if it is
    registered."""
    var at = s.workers.index_of(worker)
    if at < 0:
        return Optional[NodePhase]()
    return Optional[NodePhase](s.workers.value_ref(at).phase.copy())


def reservation(s: Scheduler, operation: OperationId) -> Optional[WorkerId]:
    """The worker queued `operation` holds while it waits for it to empty, if
    any."""
    return s.reservations.get(operation)


def booked(s: Scheduler, worker: WorkerId) -> Optional[Resources]:
    """What is booked on `worker`, if it is registered. Its memory is what the
    leases' bookings sum to."""
    var at = s.workers.index_of(worker)
    if at < 0:
        return Optional[Resources]()
    return Optional[Resources](s.workers.value_ref(at).booked.copy())


def set_cost(mut s: Scheduler, operation: OperationId, prediction: Prediction):
    """Feeds the estimator's prediction for `operation`: what placement charges
    the lease."""
    s.admission.set_prediction(operation, prediction)


def has_cost(s: Scheduler, operation: OperationId) -> Bool:
    """Whether a prediction set with `set_cost` is held for `operation`."""
    return s.admission.hinted(operation)


def lease_cost(s: Scheduler, lease: LeaseId) -> Optional[LeaseCost]:
    """What admission charged `lease`, which a worker holds: the cost in its
    grant record."""
    var at = s.held.index_of(lease)
    if at < 0:
        return Optional[LeaseCost]()
    return Optional[LeaseCost](s.held.value_ref(at).cost)


def lease_cpu_used(mut s: Scheduler, lease: LeaseId, cpu_usage_usec: UInt64):
    """Feeds the CPU time `lease`'s run used, `cpu_usage_usec` microseconds, as
    its result reported it, for the plausibility check."""
    var now = s.now
    # At most one worker holds or waits for a lease: stop at it.
    for i in range(len(s.workers)):
        if s.workers.value_mut(i).load_state.lease_cpu(lease, cpu_usage_usec, now):
            break


def load_counters(s: Scheduler) -> LoadCounters:
    """What admission has done since the scheduler was built (with the live
    fallback and implausible counts of the workers)."""
    var counters = s.admission.counters
    if s.admission.by_load():
        var limited = UInt64(0)
        var marked = UInt64(0)
        for i in range(len(s.workers)):
            ref w = s.workers.value_ref(i)
            if not w.alive(s.now):
                continue
            if w.load_state.cpu_limited():
                limited += 1
            if w.load_state.check().implausible():
                marked += 1
        counters.fallback_cpu_limited = limited
        counters.fallback_implausible = marked
    return counters


def take_refusals(mut s: Scheduler) -> Refusals:
    """The refusals of hosts to requests since the last call, with the figures
    each was made on."""
    return s.admission.take_refusals()


def covered_leases(s: Scheduler, worker: WorkerId) -> List[LeaseId]:
    """The leases on `worker` the newest accepted reading covers, in lease
    order."""
    var at = s.workers.index_of(worker)
    if at < 0:
        return List[LeaseId]()
    return s.workers.value_ref(at).load_state.covered()


def load_view(s: Scheduler, worker: WorkerId) -> Optional[LoadView]:
    """How `worker` is charged as of the newest input, if it is registered."""
    var at = s.workers.index_of(worker)
    if at < 0:
        return Optional[LoadView]()
    ref w = s.workers.value_ref(at)
    return Optional[LoadView](
        LoadView.of(w.load_state, w.capacity, s.now, s.admission.cfg)
    )


def charged_ahead(s: Scheduler, worker: WorkerId, minutes: UInt32) -> Optional[Charge]:
    """What `worker` is charged `minutes` minutes ahead, before a new lease."""
    var slot = Int(minutes)
    if minutes > HORIZON_MINUTES:
        slot = H_PLUS
    return load_at(s, worker, slot)


def load_at(s: Scheduler, worker: WorkerId, slot: Int) -> Optional[Charge]:
    """The predicate's left side at `slot` for `worker`, without a new lease."""
    var at = s.workers.index_of(worker)
    if at < 0 or slot < 0 or slot > H_PLUS:
        return Optional[Charge]()
    ref w = s.workers.value_ref(at)
    return Optional[Charge](
        w.load_state.left_at(slot, s.now, w.capacity, s.admission.cfg)
    )


def charge_at(
    s: Scheduler, operation: OperationId, worker: WorkerId, slot: Int
) -> Optional[Charge]:
    """What the new lease of `operation` is charged at `slot` if placed on
    `worker`."""
    var op_at = s.ops.index_of(operation)
    if op_at < 0:
        return Optional[Charge]()
    var w_at = s.workers.index_of(worker)
    if w_at < 0:
        return Optional[Charge]()
    if slot < 0 or slot > H_PLUS:
        return Optional[Charge]()
    var request = s.ops.value_ref(op_at).request.copy()
    ref w = s.workers.value_ref(w_at)
    var charged = charging(s, operation, request)
    var left = w.load_state.left(s.now, w.capacity, s.admission.cfg)
    return Optional[Charge](
        charge_on(w, request, charged.cost, charged.profile, left, slot)
    )


def shape_demoted_runs(s: Scheduler, guard_key: UInt64) -> RunsLeft:
    """The runs left that the shape guard charges a key's CPU and memory flat."""
    return s.admission.shape_runs_left(guard_key)


def head_hold(s: Scheduler, operation: OperationId) -> Optional[WorkerId]:
    """The worker a blocked head of the queue, `operation`, holds for headroom,
    if any."""
    return s.head_holds.get(operation)


def fallback_workers(s: Scheduler) -> Int:
    """How many live registered workers are charged by prediction alone (no
    usable measurement)."""
    var count = 0
    for i in range(len(s.workers)):
        ref w = s.workers.value_ref(i)
        if w.alive(s.now) and not w.load_state.fresh(s.now, s.admission.cfg):
            count += 1
    return count


def capacity(s: Scheduler, worker: WorkerId) -> Optional[Resources]:
    """What `worker` can run at once, if it is registered: its newest `Hello`'s
    capacity, cut to `memory_percent`."""
    var at = s.workers.index_of(worker)
    if at < 0:
        return Optional[Resources]()
    return Optional[Resources](s.workers.value_ref(at).capacity.copy())


def not_held(s: Scheduler, worker: WorkerId, running: List[LeaseId]) -> List[LeaseId]:
    """The leases in `running` (a heartbeat's running set) that this scheduler
    granted to `worker` and no longer holds."""
    var out = List[LeaseId]()
    for lease in running:
        var granted = lease.term == s.term and lease.seq < s.next_seq
        var held_here = False
        var at = s.held.index_of(lease)
        if at >= 0:
            var op_at = s.ops.index_of(s.held.value_ref(at).operation)
            var holding = s.ops.value_ref(op_at).state.holding()
            held_here = Bool(holding) and holding.value().worker == worker
        if granted and not held_here:
            out.append(lease)
    return out^


def losses(s: Scheduler, operation: OperationId) -> Optional[UInt32]:
    """How many of `operation`'s leases were lost so far (`RequeueReason.is_loss`);
    empty once the scheduler no longer holds it."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Optional[UInt32]()
    return Optional[UInt32](s.ops.value_ref(at).losses)


def set_provider_rank(mut s: Scheduler, worker: WorkerId, var rank: Optional[ProviderRank]):
    """Tells the scheduler that the host of `worker` is of the provider `rank`
    names, or, with none, of no provider its platform lists. Kept across a
    registration or a change of capacity; not part of the log, so the caller tells
    it again after a restart. Ignored for a worker that never registered.

    Pass 1 takes, among the workers that could take a request now, those of the
    first provider in order, and the score (or, where none is read, the load)
    decides among them alone: the rank is the first key of the comparison, never a
    weight a lighter load can overcome."""
    var at = s.workers.index_of(worker)
    if at >= 0:
        s.workers.value_mut(at).rank = rank^


def provider_rank(s: Scheduler, worker: WorkerId) -> Optional[ProviderRank]:
    """The provider the host of `worker` is of (`set_provider_rank`); empty when
    it was told none, or the worker is not registered."""
    var at = s.workers.index_of(worker)
    if at < 0:
        return Optional[ProviderRank]()
    return s.workers.value_ref(at).rank.copy()


def next_seq(s: Scheduler) -> UInt64:
    """The sequence the next lease gets."""
    return s.next_seq


def seqs_left(s: Scheduler) -> UInt64:
    """How many leases may still be placed before the end of the block of
    sequences. A scheduler never given a block has no end."""
    if s.seq_limit <= s.next_seq:
        return 0
    return s.seq_limit - s.next_seq


def host_end(s: Scheduler, worker: WorkerId) -> Optional[FarmTime]:
    """When the host of `worker` ends (`Event.HostEnd`); empty when it does not,
    or the worker is not registered."""
    var at = s.workers.index_of(worker)
    if at < 0:
        return Optional[FarmTime]()
    return s.workers.value_ref(at).ends_at.copy()


def max_wall(s: Scheduler, operation: OperationId) -> Optional[UInt64]:
    """The longest `operation` may run once leased, in nanoseconds: the time
    given with `set_max_wall`, cut to the time its worker's host had left when it
    was placed there if that host ends. The cut holds only while the operation
    holds that worker: requeued, the operation has the time given again, and
    placed anew it is cut again for its new worker. Empty for an operation with no
    max wall time that holds no worker with an end."""
    var at = s.ops.index_of(operation)
    var holds = at >= 0 and Bool(s.ops.value_ref(at).state.holding())
    if holds:
        var capped = s.capped_walls.get(operation)
        if capped:
            return capped
    return s.max_walls.get(operation)


def cap_wall(mut s: Scheduler, operation: OperationId, worker: WorkerId):
    """Cuts the max wall time of `operation`, just placed on `worker`, to the time
    left until the host of `worker` ends; an operation with none gets that time.
    The time given stays in `max_walls` for a later placement. On a worker with
    no end the operation keeps the time given."""
    var end = host_end(s, worker)
    if not end:
        _ = s.capped_walls.remove(operation)
        return
    var left = end.value().saturating_duration_since(s.now)
    var given = s.max_walls.get(operation)
    var wall = left
    if given:
        wall = min(given.value(), left)
    s.capped_walls.insert(operation, wall)


def host_end_ms(s: Scheduler, worker: WorkerId) -> UInt64:
    """The host end of `worker` as farm milliseconds, the latest time there is
    (`UInt64.MAX`) for a worker with none."""
    var end = host_end(s, worker)
    if not end:
        return UInt64.MAX
    return end.value().as_millis()


def lease_host_end(s: Scheduler, operation: OperationId) -> UInt64:
    """The host end (`host_end_ms`) of the worker `operation` holds, the latest
    time there is for an operation that holds none."""
    var at = s.ops.index_of(operation)
    var holding = s.ops.value_ref(at).state.holding()
    if not holding:
        return UInt64.MAX
    return host_end_ms(s, holding.value().worker)
