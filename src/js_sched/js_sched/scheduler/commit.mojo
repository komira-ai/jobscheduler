# =============================================================================
# commit.mojo: what a committed record, a started lease and a worker's report do.
#
# The port of crates/js-sched/src/scheduler/commit.rs: `run_end_of`,
# `refusal_committed`, `lease_committed`, `started`, `report` and
# `result_committed`.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first; records are taken by value.
# - `reservation_ended` takes the `ReservationEnd` itself, not a closure.
# - A grant or a result for an operation the scheduler holds but whose
#   `Operation` is missing cannot happen; the Rust `expect` is not ported as a
#   branch: the operation is looked up once.
# =============================================================================

from js_sched.ordered import set_remove
from js_sched.reservation import ReservationEnd
from js_sched.scheduler.core import (
    FinishedAt,
    QueueKey,
    Scheduler,
    StartSent,
    UnservableWait,
)
from js_sched.scheduler.fault import rerun_after_infra, rerun_after_lost
from js_sched.scheduler.memory import rerun_after_memory_kill
from js_sched.scheduler.queueing import release
from js_sched.scheduler.reservation_ops import reservation_ended
from js_sched.state import Holding, OpState
from js_types.sched import (
    Answer,
    ControlRecord,
    Effect,
    Failure,
    LeaseGrant,
    FarmTime,
    LeaseId,
    OperationId,
    Outcome,
    Refusal,
    RefusalRecord,
    ResultRecord,
    StartLease,
)
from js_types.sched.usage import RunEnd


def run_end_of(outcome: Outcome) -> RunEnd:
    """How a run that ends the operation ended: on its own, killed at its own
    memory limit or by the node's backstop, or cut short (its result says nothing
    about how the action runs)."""
    if outcome.is_completed():
        return RunEnd.Clean
    var failure = outcome.value
    if failure.is_out_of_memory():
        return RunEnd.KilledAtLimit
    if failure.is_node_memory_pressure():
        return RunEnd.BackstopKilled
    if failure.is_infra() or failure.is_lost():
        return RunEnd.Requeued
    return RunEnd.Cancelled


def _leased(state: OpState, committed: Bool) -> Optional[Holding]:
    """The lease and worker of `state` if it is `Leased` with `committed` as
    given, else empty."""
    var holding = state.holding()
    if not holding:
        return Optional[Holding]()
    if state == OpState.Leased(
        holding.value().lease, holding.value().worker.copy(), committed=committed
    ):
        return holding^
    return Optional[Holding]()


def refusal_committed(mut s: Scheduler, record: RefusalRecord) -> List[Effect]:
    """A committed refusal: the operation is finished, and its waiters are
    answered. A refusal of an operation that is no longer queued is stale and
    dropped."""
    var id = record.operation
    var at = s.ops.index_of(id)
    if at < 0:
        return List[Effect]()
    if s.ops.value_ref(at).state != OpState.Queued():
        return List[Effect]()
    var key = s.ops.value_ref(at).request.key.copy()
    var qos = s.ops.value_ref(at).request.qos.copy()
    var waiters = s.ops.value_ref(at).waiters.copy()
    ref op = s.ops.value_mut(at)
    op.state = OpState.Refused(record.reason)
    op.unservable = Optional[UnservableWait]()
    _ = set_remove(s.queue, QueueKey(qos^, id))
    var flying = s.in_flight.get(key)
    if flying and flying.value() == id:
        _ = s.in_flight.remove(key)
    s.finished.append(FinishedAt(s.now, id))
    var refused = List[Effect]()
    refused.append(
        Effect.Refuse(
            Refusal(operation=id, waiters=waiters^, reason=record.reason)
        )
    )
    reservation_ended(s, id, ReservationEnd.Refused())
    return refused^


def lease_committed(mut s: Scheduler, grant: LeaseGrant, mut effects: List[Effect]):
    """A committed lease grant: its `Start` is emitted if the grant is still the
    operation's current one."""
    var at = s.ops.index_of(grant.operation)
    if at < 0:
        return
    if s.ops.value_ref(at).state.is_done():
        return
    # Only the operation's current lease is its committed one: lease numbers come
    # in blocks per frontend, so a larger one is not a later one, and a grant that
    # is no longer current must not shadow the current lease's result.
    var uncommitted = _leased(s.ops.value_ref(at).state, False)
    var committed = _leased(s.ops.value_ref(at).state, True)
    if (committed and committed.value().lease == grant.lease) or (
        uncommitted and uncommitted.value().lease == grant.lease
    ):
        s.ops.value_mut(at).committed_lease = Optional[LeaseId](grant.lease)
    if not uncommitted or uncommitted.value().lease != grant.lease:
        return
    var holding = uncommitted^
    var worker = holding.value().worker.copy()
    var lease = grant.lease
    s.ops.value_mut(at).state = OpState.Leased(lease, worker.copy(), committed=True)
    var session = UInt64(0)
    var process = UInt64(0)
    var w = s.workers.index_of(worker)
    if w >= 0:
        session = s.workers.value_ref(w).session
        process = s.workers.value_ref(w).process
    var sent = StartSent(at=s.now, session=session, process=process)
    # A leased operation's lease is always held: no branch on it.
    var booked = s.ops.value_ref(at).request.resources.copy()
    var device = Optional[String]()
    var h = s.held.index_of(lease)
    if h >= 0:
        ref held = s.held.value_mut(h)
        held.start_sent = Optional[StartSent](sent)
        booked = held.booked.copy()
        device = held.device.copy()
    ref op = s.ops.value_ref(at)
    effects.append(
        Effect.Start(
            StartLease(
                worker=worker^,
                lease=lease,
                operation=grant.operation,
                key=op.request.key.copy(),
                kind=op.request.kind,
                resources=booked^,
                fence=op.request.fence(),
                device=device^,
            )
        )
    )


def started(mut s: Scheduler, id: OperationId, lease: LeaseId):
    """The worker holding `lease` of operation `id` reported it started."""
    var at = s.ops.index_of(id)
    if at < 0:
        return
    var holding = _leased(s.ops.value_ref(at).state, True)
    if not holding or holding.value().lease != lease:
        return
    ref op = s.ops.value_mut(at)
    op.state = OpState.Running(lease, holding.value().worker.copy())
    # A leased operation's lease is always held: no branch on it.
    var h = s.held.index_of(lease)
    if h >= 0:
        s.held.value_mut(h).started_at = Optional[FarmTime](s.now)


def report(
    mut s: Scheduler, id: OperationId, lease: LeaseId, var outcome: Outcome
) -> List[Effect]:
    """A worker's report of how `lease` of operation `id` ended: its result is
    proposed if the lease is the one the operation holds under a committed grant,
    at most once per holding."""
    var at = s.ops.index_of(id)
    if at < 0:
        return List[Effect]()
    ref op = s.ops.value_mut(at)
    var current = Optional[LeaseId]()
    var holding = op.state.holding()
    if holding:
        if _leased(op.state, False):
            pass
        else:
            current = Optional[LeaseId](holding.value().lease)
    if not current or current.value() != lease or op.result_proposed:
        return List[Effect]()
    op.result_proposed = True
    var effects = List[Effect]()
    effects.append(
        Effect.Commit(
            ControlRecord.Result(
                ResultRecord(lease=lease, operation=id, outcome=outcome^)
            )
        )
    )
    return effects^


def result_committed(mut s: Scheduler, record: ResultRecord) -> List[Effect]:
    """A committed result: accepted only if its lease is the operation's newest
    committed grant and the operation is not finished; a memory kill or lost run
    that runs the operation again finishes nothing."""
    var id = record.operation
    var at = s.ops.index_of(id)
    if at < 0:
        return List[Effect]()
    if s.ops.value_ref(at).state.is_done():
        return List[Effect]()
    var committed = s.ops.value_ref(at).committed_lease
    if not committed or committed.value() != record.lease:
        return List[Effect]()
    if record.outcome.is_failed():
        var failure = record.outcome.value
        if failure.is_out_of_memory() or failure.is_node_memory_pressure():
            if rerun_after_memory_kill(s, record, failure):
                return List[Effect]()
        if failure.is_lost():
            if rerun_after_lost(s, record, failure.value):
                return List[Effect]()
        # The scheduler's own give-up for a lease that never started is not a run
        # to charge.
        if failure.is_infra():
            if not s.ops.value_ref(at).gave_up and rerun_after_infra(s, record):
                return List[Effect]()
    release(s, id, run_end_of(record.outcome))
    reservation_ended(s, id, ReservationEnd.Finished())
    at = s.ops.index_of(id)
    if record.outcome.is_completed():
        s.ops.value_mut(at).state = OpState.Completed(
            record.lease, record.outcome.action_result.copy()
        )
    else:
        s.ops.value_mut(at).state = OpState.Failed(record.lease, record.outcome.value)
    var key = s.ops.value_ref(at).request.key.copy()
    var qos = s.ops.value_ref(at).request.qos.copy()
    # A queued operation (expired, not yet re-granted) leaves the queue too.
    _ = set_remove(s.queue, QueueKey(qos^, id))
    var flying = s.in_flight.get(key)
    if flying and flying.value() == id:
        _ = s.in_flight.remove(key)
    s.finished.append(FinishedAt(s.now, id))
    var memory_runs = s.memory.runs(id)
    ref op = s.ops.value_ref(at)
    var effects = List[Effect]()
    effects.append(
        Effect.Answer(
            Answer(
                operation=id,
                lease=record.lease,
                waiters=op.waiters.copy(),
                outcome=record.outcome.copy(),
                memory_runs=memory_runs^,
                farm_runs=op.farm_runs.copy(),
            )
        )
    )
    return effects^
