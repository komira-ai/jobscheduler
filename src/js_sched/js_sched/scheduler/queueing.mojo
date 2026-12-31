# =============================================================================
# queueing.mojo: the operations a scheduler holds: retiring the finished ones,
# queueing a submitted request, releasing a lease's holding, and putting an
# operation back in the queue; the cost an operation is charged if placed now.
#
# The port of crates/js-sched/src/scheduler.rs `retire`, `submit`, `release`,
# `requeue` and `charging`, and of `Scheduler::floored` of memory.rs, which
# `submit` calls and `memory.mojo` (which calls `requeue`) would otherwise
# make a cycle of modules.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first.
# - `floored` is here and not in `memory.mojo`; it reads only `s.memory`.
# - `charging` answers a `Charging` for Rust's `(LeaseCost, Option<Arc<Profile>>)`,
#   and reads the curves of `s.curves`.
# - `release` takes the `RunEnd` and `requeue` the `RequeueReason` by value; a
#   missing operation stops the program where Rust's `expect` panics (a caller
#   passes an id the scheduler holds).
# =============================================================================

from js_sched.admission.profile import Profile
from js_sched.input import Request
from js_sched.ordered import set_insert, set_remove
from js_sched.requeue import Requeue, RequeueReason
from js_sched.scheduler.core import (
    Held,
    Operation,
    QueueKey,
    Scheduler,
)
from js_sched.scheduler.reservation_ops import record_release
from js_sched.state import OpState
from js_types.sched import (
    Effect,
    LeaseKind,
    OperationId,
    WaiterId,
    Waiting,
)
from js_types.sched.usage import LeaseCost, RunEnd


struct Charging(Copyable, Movable):
    """What operation is charged if placed now: its cost and how that is charged
    over time (empty: flat)."""

    var cost: LeaseCost
    var profile: Optional[Profile]

    def __init__(out self, cost: LeaseCost, var profile: Optional[Profile]):
        """A cost and its profile."""
        self.cost = cost
        self.profile = profile^


def retire(mut s: Scheduler):
    """Drops every finished operation kept for the finished retention or longer.
    A finished operation holds no lease and is in no queue or in-flight entry, so
    nothing else names it; an input that does (a late report, a stale record)
    finds no operation and is dropped, as for any unknown one."""
    while len(s.finished) > 0:
        var first = s.finished[0]
        if first.at.saturating_add(s.finished_retention) > s.now:
            break
        _ = s.finished.pop(0)
        var id = first.operation
        _ = s.ops.remove(id)
        s.memory.forget(id)
        _ = s.size_keys.remove(id)
        _ = s.max_walls.remove(id)
        _ = s.capped_walls.remove(id)
        s.drain.forget(id)
        s.admission.forget(id)
        s.backfill.forget(id)


def floored(s: Scheduler, var request: Request) -> Request:
    """Raises `request`'s memory booking to its key's floor, if it has one and is
    not a probe."""
    # A probe books what it asks: a floor learned on a larger worker could make
    # it too large for the one worker it may run on.
    if not request.pin:
        var floor = s.memory.floors.get(request.key)
        if floor:
            request.resources.memory_bytes = max(
                request.resources.memory_bytes, floor.value()
            )
    return request^


def submit(mut s: Scheduler, waiter: WaiterId, var request: Request) -> List[Effect]:
    """Queues `request` for `waiter`, or attaches `waiter` to a running twin. A
    twin that waits for a worker that can run it tells its waiters why again, so
    the new one learns it too."""
    var effects = List[Effect]()
    if request.joinable():
        var found = s.in_flight.get(request.key)
        if found:
            var id = found.value()
            ref op = s.ops.value_mut(s.ops.index_of(id))
            op.waiters.append(waiter)
            if request.qos > op.request.qos:
                if set_remove(s.queue, QueueKey(op.request.qos.copy(), id)):
                    _ = set_insert(s.queue, QueueKey(request.qos.copy(), id))
                op.request.qos = request.qos.copy()
            if op.unservable:
                effects.append(
                    Effect.Waiting(
                        Waiting(
                            operation=id,
                            reason=Optional[String](op.unservable.value().text),
                        )
                    )
                )
            return effects^
    var id = OperationId(value=s.next_op)
    s.next_op += 1
    var floored_request = floored(s, request^)
    if floored_request.joinable():
        s.in_flight.insert(floored_request.key.copy(), id)
    _ = set_insert(s.queue, QueueKey(floored_request.qos.copy(), id))
    var waiters = List[WaiterId]()
    waiters.append(waiter)
    s.ops.insert(id, Operation(floored_request^, waiters^, s.now))
    return effects^


def release(mut s: Scheduler, id: OperationId, end: RunEnd):
    """Releases `operation`'s holding (booking and lease), if it has one. `end` is
    how its run ended, for the shape guard (`Admission.run_ended`)."""
    record_release(s, id)
    var now = s.now
    var at = s.ops.index_of(id)
    var holding = s.ops.value_ref(at).state.holding()
    if holding:
        var lease = holding.value().lease.copy()
        var taken = s.held.remove(lease)
        var w = s.workers.index_of(holding.value().worker)
        if w >= 0 and taken:
            ref worker = s.workers.value_mut(w)
            worker.booked = worker.booked.saturating_sub(taken.value().booked)
            var ended = worker.load_state.end(lease, now)
            if ended:
                s.admission.run_ended(ended.value().copy(), end)
            worker.leases -= 1
            if taken.value().device:
                _ = set_remove(worker.devices, taken.value().device.value())
            # A whole-machine lease, or an action at the whole host's memory,
            # is the node's only lease.
            if worker.leases == 0:
                worker.whole = False
    ref op = s.ops.value_mut(at)
    op.result_proposed = False
    op.gave_up = False


def requeue(mut s: Scheduler, id: OperationId, reason: RequeueReason):
    """Releases `operation`'s holding and puts it back in the queue, recording
    why. It keeps its place: the queue is ordered by urgency and then by
    operation id, which a requeue keeps, and its queue time stays its
    submission, since every give-up is the farm's fault, not the work's (a lost
    lease, a rerun after a kill for memory, a `Start` that never ran)."""
    var holding = s.ops.value_ref(s.ops.index_of(id)).state.holding()
    if holding and s.requeues:
        s.requeues.value().append(
            Requeue(
                operation=id,
                lease=holding.value().lease.copy(),
                worker=holding.value().worker.copy(),
                reason=reason,
            )
        )
    release(s, id, reason.run_end())
    ref op = s.ops.value_mut(s.ops.index_of(id))
    # Only an operation that holds a lease is requeued, so every call is a
    # give-up.
    if reason.is_loss():
        op.losses += 1
    op.state = OpState.Queued()
    _ = set_insert(s.queue, QueueKey(op.request.qos.copy(), id))


def charging(s: Scheduler, id: OperationId, request: Request) -> Charging:
    """What operation `id`, asking `request`, is charged if placed now: its cost
    and how that is charged over time (empty: flat)."""
    var retried = len(s.memory.runs(id)) > 0
    var cost = s.admission.cost_of(id, request, retried)
    # The shape guard judges a key's runs together: the caller's size key, which
    # the curves are learned under, else the request's own key.
    var guard_key = cost.key_hash
    var size_key = s.size_keys.get(id)
    if size_key:
        guard_key = size_key.value()
    var profile = s.admission.profile_of(s.curves, id, request, cost, guard_key)
    return Charging(cost, profile^)
