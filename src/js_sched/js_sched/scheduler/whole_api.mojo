# =============================================================================
# whole_api.mojo: the reads and settings of the whole-node state a caller uses.
#
# The port of crates/js-sched/src/scheduler/whole.rs lines 312-370: `whole_mark`,
# `whole_wait`, `set_max_wall`, `restore_start` and `set_whole_holder`.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first; a max wall time is
#   `UInt64` nanoseconds.
# =============================================================================

from js_sched.ordered import set_insert
from js_sched.scheduler.core import Scheduler
from js_sched.whole.drain import WholeMark, WholeWait
from js_types.sched import FarmTime, LeaseId, OperationId


def whole_mark(s: Scheduler, operation: OperationId) -> Optional[WholeMark]:
    """The mark queued whole-machine `operation` has on the worker it holds, with
    whole-node settings on (`with_whole_node`): its time, its deadline and the tail
    end it was made with. The marks and the bars are in memory only: a recovered
    scheduler starts without them unless the caller puts them back
    (`restore_whole`)."""
    return s.drain.marks.get(operation)


def whole_wait(s: Scheduler, operation: OperationId) -> Optional[WholeWait]:
    """Why queued whole-machine `operation` holds no worker, with whole-node
    settings on: the cap that stops it, or that every worker it could hold is the
    last one of an older ordinary request. Empty when it holds a worker, is placed,
    or no placement round has seen it; as of the last placement round."""
    return s.drain.waits.get(operation)


def set_max_wall(mut s: Scheduler, operation: OperationId, max_wall_ns: UInt64):
    """Names the longest `operation` may run once leased, which the caller knows
    from the request's wall time: no scheduler input and no log record carries it.
    A lease's end bound is its start plus this; a lease whose operation has none is
    taken to end at the latest time there is, so a worker holding it drains last.
    Set it with the submit and again for an operation taken up after a restart (a
    recovered lease's start is the recovery, so its bound is that plus this).
    Dropped with the operation. When the operation is placed on a worker whose host
    ends (`Event.HostEnd`), the time is cut to the time left (`max_wall`)."""
    s.max_walls.insert(operation, max_wall_ns)


def restore_start(mut s: Scheduler, lease: LeaseId, at: FarmTime):
    """Names `lease`, taken up after a restart (`recover`, `take_in`), as started
    at `at`, which the caller knows from outside (its own record of the lease): its
    end bound and its estimated end count from there, not from the recovery. A
    lease whose start was reported since keeps that; a lease the scheduler does not
    hold is left alone."""
    var idx = s.held.index_of(lease)
    if idx >= 0 and not s.held.value_ref(idx).started_at:
        s.held.value_mut(idx).started_at = Optional[FarmTime](at)


def set_whole_holder(mut s: Scheduler, operation: OperationId):
    """Names `operation` as holding its worker whole while it holds one, though its
    kind is not `LeaseKind.WholeMachine` (a whole-node lease the caller places as an
    action that owns its worker): such a worker is whole already, as one a
    whole-machine lease holds is. It is never marked for a whole-machine request,
    and the caps count it once, as held. Dropped with the operation."""
    _ = set_insert(s.drain.holders, operation)
