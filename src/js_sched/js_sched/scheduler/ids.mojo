# =============================================================================
# ids.mojo: the lease sequences a scheduler may hand out, and the undoing of a
# placement.
#
# The port of crates/js-sched/src/scheduler/ids.rs: `use_seq_block`, `unplace`,
# `unplace_keeping_queued_at` and `unplace_as`. (`next_seq` and `seqs_left` are in
# `view.mojo`.)
#
# Several schedulers over one state store must not number leases from counters of
# their own: each is given a block of sequences that no other has (reserved in the
# store), uses them in order, and places no lease past the block's end until it is
# given another.
#
# Differences from the Rust code:
# - `use_seq_block` takes the block's start and end (Rust takes a `Range<u64>`).
# =============================================================================

from js_sched.ordered import set_insert
from js_sched.scheduler.core import QueueKey, Scheduler
from js_sched.scheduler.queueing import release
from js_sched.state import OpState
from js_types.sched import LeaseId, OperationId
from js_types.sched.usage import RunEnd


def use_seq_block(mut s: Scheduler, start: UInt64, end: UInt64):
    """Hands out lease sequences from `start` on, and none at or past `end`. The
    sequences of the block the scheduler used before and did not use up are given
    up: a sequence is never handed out twice. The caller reserved the block in the
    state store, so no other scheduler of the store uses a sequence in it."""
    s.next_seq = max(s.next_seq, start)
    s.seq_limit = end


def unplace(mut s: Scheduler, lease: LeaseId) -> Optional[OperationId]:
    """Undoes the placement of `lease`, which the scheduler granted and whose run
    has not started: the operation is queued again, its worker's booking is
    released, and the lease is forgotten. Nothing is recorded: no `Requeue`, no
    loss against the operation, no farm fault. The sequence of the lease is not
    handed out again. Answers the operation put back in the queue, or empty if the
    scheduler holds no such lease or its run has started."""
    return unplace_as(s, lease, False)


def unplace_keeping_queued_at(mut s: Scheduler, lease: LeaseId) -> Optional[OperationId]:
    """As `unplace`, but the operation's queue time is left as it was instead of
    being set to the scheduler's time now, so a request put back after its prepare
    failed on the worker keeps its age in `queue_snapshot`. Its whole-node bars are
    kept, as `unplace` keeps them."""
    return unplace_as(s, lease, True)


def unplace_as(mut s: Scheduler, lease: LeaseId, keep: Bool) -> Optional[OperationId]:
    """`unplace`, keeping the operation's queue time if `keep`."""
    var h = s.held.index_of(lease)
    if h < 0:
        return Optional[OperationId]()
    var id = s.held.value_ref(h).operation
    var holding = s.ops.value_ref(s.ops.index_of(id)).state.holding()
    # Only a lease that is not running: the holding of a `Running` state is the
    # one a started run has.
    if not holding:
        return Optional[OperationId]()
    if s.ops.value_ref(s.ops.index_of(id)).state == OpState.Running(
        holding.value().lease, holding.value().worker.copy()
    ):
        return Optional[OperationId]()
    release(s, id, RunEnd.Requeued)
    var now = s.now
    ref op = s.ops.value_mut(s.ops.index_of(id))
    if op.committed_lease and op.committed_lease.value() == lease:
        op.committed_lease = Optional[LeaseId]()
    op.state = OpState.Queued()
    if not keep:
        op.queued_at = now
    _ = set_insert(s.queue, QueueKey(op.request.qos.copy(), id))
    return Optional[OperationId](id)
