# =============================================================================
# hold.mojo: taking back a refusal for want of a worker, when a worker the
# scheduler does not know could run the operation.
#
# The port of crates/js-sched/src/scheduler/hold.rs: `hold_refusal`.
#
# A scheduler knows the workers connected to it. Several schedulers may share one
# state store, each with workers of its own, so an operation no worker of this one
# can run may be one that a worker of another can. The caller, which reads the
# store, knows; the scheduler only has to put the operation back.
#
# Differences from the Rust code:
# - Rust takes a closure `FnOnce(&Request) -> bool`; Mojo takes a value of a type
#   that conforms to `Elsewhere`.
# =============================================================================

from js_sched.input import Request
from js_sched.ordered import set_insert
from js_sched.scheduler.core import QueueKey, Scheduler
from js_sched.state import OpState
from js_types.sched import OperationId


trait Elsewhere:
    """Whether a worker the scheduler does not hold could run a request."""

    def could_run(self, request: Request) -> Bool:
        """Whether a worker the scheduler does not hold could run `request`."""
        ...


def hold_refusal[E: Elsewhere](mut s: Scheduler, operation: OperationId, elsewhere: E) -> Bool:
    """Takes back the refusal this scheduler has proposed for `operation` because
    no worker it holds could run it, if `elsewhere` says that a worker it does not
    hold could: the operation goes back in the queue, and the wait that ends in a
    refusal starts again from now, so the caller asks again only after another
    `with_unservable_wait`. Answers whether it did.

    Call it for a refusal that has been proposed (an `Effect.Commit` of a
    `ControlRecord.Refusal`) and not yet fed back as committed. It takes nothing
    back from an operation the scheduler does not hold or that is not queued, from
    one whose refusal is for its lost leases (`with_loss_requeues`), which no
    worker elsewhere changes, or when `elsewhere` says no worker could. A method of
    the scheduler, not an `Event`, as `unplace` is: the caller learns of the
    workers elsewhere from the state store, which no replay of events shows."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return False
    ref op = s.ops.value_mut(at)
    if op.state != OpState.Queued():
        return False
    if op.losses >= s.loss_cap:
        return False
    if not elsewhere.could_run(op.request):
        return False
    if op.unservable:
        op.unservable.value().since = s.now
    _ = set_insert(s.queue, QueueKey(op.request.qos.copy(), operation))
    return True
