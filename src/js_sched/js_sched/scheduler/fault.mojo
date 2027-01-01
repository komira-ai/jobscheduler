# =============================================================================
# fault.mojo: the farm's faults: runs that end because the farm, not the work,
# failed, and the budgets that bound how often the farm runs them again.
#
# The port of crates/js-sched/src/scheduler/fault.rs: `farm_fault`,
# `rerun_after_lost`, `rerun_after_infra`, `rerun_after_farm_result`,
# `restarted`, `unproven`, `not_started` and `give_up_charged`.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first; `worker` is taken by value
#   where Rust takes it by value or by reference.
# - The operations the Rust code `expect`s exist are looked up once; a missing
#   one cannot happen (the caller holds the lease).
# =============================================================================

from js_sched.ordered import set_insert
from js_sched.requeue import RequeueReason
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.memory_ladder import FARM_RERUNS, NOT_STARTED_RERUNS
from js_sched.scheduler.queueing import requeue
from js_types.sched import (
    ControlRecord,
    Effect,
    Failure,
    FarmFault,
    FarmRun,
    LeaseId,
    LostWhy,
    OperationId,
    Outcome,
    ResultRecord,
    WorkerId,
)


def farm_fault(
    mut s: Scheduler,
    id: OperationId,
    var worker: WorkerId,
    fault: FarmFault,
    reason: RequeueReason,
) -> Bool:
    """Records that `operation`'s run on `worker` ended with `fault`. Runs it
    again, within `FARM_RERUNS`, and answers whether it does; when it does not,
    the caller finishes it with the failure."""
    ref op = s.ops.value_mut(s.ops.index_of(id))
    _ = set_insert(op.avoid, worker.copy())
    op.farm_runs.append(FarmRun(worker=worker^, fault=fault))
    var ended = UInt32(len(op.farm_runs)) if len(op.farm_runs) <= Int(UInt32.MAX) else UInt32.MAX
    if ended > FARM_RERUNS:
        return False
    requeue(s, id, reason)
    return True


def rerun_after_lost(mut s: Scheduler, record: ResultRecord, why: LostWhy) -> Bool:
    """A committed lost run of `record`'s operation, whose newest committed grant
    is the record's lease: answers whether the operation runs again. It runs
    again, charged nothing, when it no longer holds the lease (given up, and
    waiting to be granted again)."""
    var fault = FarmFault.Lost(why)
    return rerun_after_farm_result(s, record, fault, RequeueReason.Lost(why))


def rerun_after_infra(mut s: Scheduler, record: ResultRecord) -> Bool:
    """A committed result of `record`'s operation that the farm could not run:
    answers whether the operation runs again, charged like a lost run."""
    return rerun_after_farm_result(s, record, FarmFault.Infra(), RequeueReason.Infra)


def rerun_after_farm_result(
    mut s: Scheduler, record: ResultRecord, fault: FarmFault, reason: RequeueReason
) -> Bool:
    """The part of `rerun_after_lost` and `rerun_after_infra` the two share."""
    var id = record.operation
    var holding = s.ops.value_ref(s.ops.index_of(id)).state.holding()
    if not holding or holding.value().lease != record.lease:
        return True
    var worker = holding.value().worker.copy()
    return farm_fault(s, id, worker^, fault, reason)


def restarted(
    mut s: Scheduler, id: OperationId, lease: LeaseId, worker: WorkerId
) -> List[Effect]:
    """`operation`'s `lease` on `worker` was given up: the daemon that ran it was
    proven to have stopped. Charged as a lost run (`give_up_charged`)."""
    var why = LostWhy.DaemonRestarted
    return give_up_charged(s, id, lease, worker, why, RequeueReason.Restarted)


def unproven(
    mut s: Scheduler,
    id: OperationId,
    lease: LeaseId,
    worker: WorkerId,
    reason: RequeueReason,
) -> List[Effect]:
    """`operation`'s `lease` on `worker`, whose `Start` was sent, was given up for
    `reason` (silence or replacement) with no proof of how the run ended. Charged
    as a fenced run (`give_up_charged`). A lease whose `Start` was never sent ran
    nothing: it is requeued, charged nothing."""
    var h = s.held.index_of(lease)
    var sent = h >= 0 and Bool(s.held.value_ref(h).start_sent)
    var proposed = s.ops.value_ref(s.ops.index_of(id)).result_proposed
    # A worker's result already on its way to the log decides the operation. (A
    # lease whose `Start` was sent is the newest committed grant: the send is the
    # commit.)
    if not sent or proposed:
        requeue(s, id, reason)
        return List[Effect]()
    return give_up_charged(s, id, lease, worker, LostWhy.Fenced, reason)


def not_started(
    mut s: Scheduler, id: OperationId, lease: LeaseId, worker: WorkerId
) -> List[Effect]:
    """`operation`'s `lease` on `worker` was given up as not started. Runs it
    again preferring another node while `NOT_STARTED_RERUNS` lasts, charging no
    farm run; past it, proposes the lease's result (`Failure.Infra`), which the
    caller emits."""
    ref op = s.ops.value_mut(s.ops.index_of(id))
    if op.not_started >= NOT_STARTED_RERUNS:
        op.result_proposed = True
        op.gave_up = True
        var effects = List[Effect]()
        effects.append(
            Effect.Commit(
                ControlRecord.Result(
                    ResultRecord(
                        lease=lease,
                        operation=id,
                        outcome=Outcome.Failed(Failure.Infra()),
                    )
                )
            )
        )
        return effects^
    op.not_started += 1
    _ = set_insert(op.avoid, worker.copy())
    requeue(s, id, RequeueReason.NotStarted)
    return List[Effect]()


def give_up_charged(
    mut s: Scheduler,
    id: OperationId,
    lease: LeaseId,
    worker: WorkerId,
    why: LostWhy,
    reason: RequeueReason,
) -> List[Effect]:
    """Charges a given-up lease to the operation's farm budget as a run lost for
    `why`: runs it again, or proposes its failure when the budget is spent (the
    loss is that run's result), which the caller emits."""
    ref op = s.ops.value_mut(s.ops.index_of(id))
    var ended = UInt32(len(op.farm_runs)) if len(op.farm_runs) <= Int(UInt32.MAX) else UInt32.MAX
    if ended >= FARM_RERUNS:
        op.result_proposed = True
        op.gave_up = True
        var effects = List[Effect]()
        effects.append(
            Effect.Commit(
                ControlRecord.Result(
                    ResultRecord(
                        lease=lease,
                        operation=id,
                        outcome=Outcome.Failed(Failure.Lost(why)),
                    )
                )
            )
        )
        return effects^
    _ = farm_fault(s, id, worker.copy(), FarmFault.Lost(why), reason)
    return List[Effect]()
