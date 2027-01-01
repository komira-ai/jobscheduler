# =============================================================================
# handoff.mojo: forgetting an operation or a worker another scheduler took over.
#
# The port of crates/js-sched/src/scheduler/handoff.rs: `forget_queued`,
# `drop_operation` and `forget_worker`.
#
# Several schedulers over one state store each queue what the store queues, and
# each may place it. The store decides which one does: the grant is a conditional
# write, and the others lose it. A scheduler that learns from the store that an
# operation it holds queued is no longer queued there drops it, so that it places
# nothing the store gave to another. A worker whose host the caller no longer
# lists is forgotten here too (`forget_worker`).
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first.
# =============================================================================

from js_sched.ordered import set_remove
from js_sched.reservation import ReservationEnd
from js_sched.scheduler.core import QueueKey, Scheduler
from js_sched.scheduler.gate_ops import release_outside
from js_sched.scheduler.reservation_ops import reservation_ended
from js_sched.state import OpState
from js_types.sched import OperationId, WaiterId, WorkerId


def forget_queued(mut s: Scheduler, operation: OperationId) -> Optional[List[WaiterId]]:
    """Forgets `operation`, which this scheduler holds queued and another one took:
    it leaves the queue and every table that names it, and nothing is recorded (no
    give-up, no loss, no fault). Answers the callers it had, for the caller to
    answer from the state store when the other scheduler finishes it.

    Empty leaves everything as it was: the scheduler holds no such operation, or
    it is not queued (it holds a lease, or it is finished and kept for the
    finished retention)."""
    var at = s.ops.index_of(operation)
    if at < 0 or s.ops.value_ref(at).state != OpState.Queued():
        return Optional[List[WaiterId]]()
    reservation_ended(s, operation, ReservationEnd.TakenElsewhere())
    return Optional[List[WaiterId]](drop_operation(s, operation))


def drop_operation(mut s: Scheduler, operation: OperationId) -> List[WaiterId]:
    """Removes `operation` from the queue and every table that names it, recording
    nothing; answers the callers it had (none for one it does not hold). Its lease,
    if it holds one, is released first by the caller."""
    var taken = s.ops.remove(operation)
    if not taken:
        return List[WaiterId]()
    var op = taken.take()
    _ = set_remove(s.queue, QueueKey(op.request.qos.copy(), operation))
    var flying = s.in_flight.get(op.request.key)
    if flying and flying.value() == operation:
        _ = s.in_flight.remove(op.request.key)
    _ = s.reservations.remove(operation)
    s.memory.forget(operation)
    _ = s.size_keys.remove(operation)
    _ = s.max_walls.remove(operation)
    _ = s.capped_walls.remove(operation)
    s.drain.forget(operation)
    s.backfill.forget(operation)
    s.admission.forget(operation)
    return op.waiters.copy()


def forget_worker(mut s: Scheduler, worker: WorkerId) -> Bool:
    """Forgets `worker`, whose host its caller no longer lists: from now on it is
    no worker of this scheduler, and its readings, its cordon and any hold put on
    it from outside (`reserve_outside`) go with it. Only a worker that holds no
    lease and for which no recovered lease waits is forgotten; answers whether it
    was. A worker this scheduler does not know is left as it is."""
    var holds = False
    for h in range(len(s.held)):
        var operation = s.held.value_ref(h).operation
        var holder = s.ops.value_ref(s.ops.index_of(operation)).state.holding()
        if holder and holder.value().worker == worker:
            holds = True
            break
    if holds or s.awaited.contains(worker):
        return False
    s.cordons.uncordon(worker)
    release_outside(s, worker)
    return Bool(s.workers.remove(worker))
