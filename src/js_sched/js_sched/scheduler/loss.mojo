# =============================================================================
# loss.mojo: the cap on how many times an operation's lease may be lost.
#
# The port of crates/js-sched/src/scheduler/loss.rs: `LOSS_REQUEUES` and
# `refuse_lost` (`with_loss_requeues` is in `core.mojo`).
#
# A lease is lost when it is given up for a silent node, a replaced or restarted
# daemon, or a daemon that reconnected without it (`RequeueReason.is_loss`); a
# restart of the scheduler itself is one of these, so an action that takes its host
# down is counted whichever process notices. The count is separate from the farm
# reruns a worker's own report spends (`FARM_RERUNS`) and from the not-started
# budget (`NOT_STARTED_RERUNS`): a lease lost to a reconnect charges neither. It is
# kept by the caller across restarts (`Recovered.losses`).
#
# =============================================================================

from js_sched.ordered import set_remove
from js_sched.scheduler.core import QueueKey, Scheduler
from js_types.sched import ControlRecord, Effect, RefusalRecord

# How many leases an operation may lose before it is refused instead of run
# again: the loss that reaches it refuses the operation, so the third loss does.
comptime LOSS_REQUEUES: UInt32 = 3


def refuse_lost(mut s: Scheduler, mut effects: List[Effect]):
    """Proposes the refusal of every queued operation that has lost its lease as
    many times as the cap allows, and takes it out of the queue: nothing places it
    while the refusal is on its way to the log."""
    var cap = s.loss_cap
    var lost = List[QueueKey]()
    for key in s.queue:
        var at = s.ops.index_of(key.id)
        if at >= 0 and s.ops.value_ref(at).losses >= cap:
            lost.append(key.copy())
    for entry in lost:
        _ = set_remove(s.queue, entry)
        var operation = entry.id
        var times = s.ops.value_ref(s.ops.index_of(operation)).losses
        var reason = (
            "its lease was lost "
            + String(times)
            + " times (a node silent past the lease grace, or a daemon that"
            " restarted, was replaced or reconnected without it), so the farm"
            " does not run it again"
        )
        effects.append(
            Effect.Commit(ControlRecord.Refusal(RefusalRecord(operation, reason^)))
        )
