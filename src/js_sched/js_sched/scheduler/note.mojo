# =============================================================================
# note.mojo: a placement round's verdict on a queued operation, into effects.
#
# The port of `Scheduler::note` of crates/js-sched/src/scheduler.rs (lines
# 926-991).
#
# Differences from the Rust code:
# - A free function taking the `Scheduler` first; `effects` is the list the
#   verdict appends to; `verdict` is taken by value.
# - The wait is `UInt64` nanoseconds; the refusal text names whole seconds.
# =============================================================================

from js_sched.ordered import set_remove
from js_sched.scheduler.core import QueueKey, Scheduler, UnservableWait
from js_sched.scheduler.servable.servable import Verdict
from js_types.sched import (
    ControlRecord,
    Effect,
    OperationId,
    RefusalRecord,
    Waiting,
)

comptime _NS_PER_SEC: UInt64 = 1_000_000_000


def note(mut s: Scheduler, id: OperationId, var verdict: Verdict, mut effects: List[Effect]):
    """Records this round's verdict on queued operation `id`: tells its waiters
    when the reason it waits changes, and proposes its refusal once no worker,
    cordoned or not, could run it for the unservable wait. Time spent waiting
    only for a cordon does not count: the wait starts again when the work becomes
    unservable. A probe the probe rule refuses (`Unservable.Probe`) is refused in
    the same round, its reason the rule's sentence alone."""
    var now = s.now
    # A probe the probe rule refuses is refused at once: waiting changes none
    # of it.
    var probe = verdict.is_unservable() and verdict.why().is_probe()
    var wait = UInt64(0)
    if not probe:
        wait = s.unservable_wait
    var at = s.ops.index_of(id)
    if verdict.is_servable():
        # Only an operation that was waiting has a servable verdict noted.
        s.ops.value_mut(at).unservable = Optional[UnservableWait]()
        effects.append(Effect.Waiting(Waiting(operation=id, reason=Optional[String]())))
        return
    var reason = verdict.why()
    var refusable = verdict.is_unservable()
    var same = False
    var kept_since = now
    if s.ops.value_ref(at).unservable:
        ref current = s.ops.value_ref(at).unservable.value()
        same = current.reason == reason
        if current.refusable and refusable:
            kept_since = current.since
    if not same:
        var text = String(reason)
        effects.append(
            Effect.Waiting(Waiting(operation=id, reason=Optional[String](text)))
        )
        s.ops.value_mut(at).unservable = Optional[UnservableWait](
            UnservableWait(kept_since, reason^, text^, refusable)
        )
    ref unservable = s.ops.value_ref(at).unservable.value()
    if unservable.refusable and now >= unservable.since.saturating_add(wait):
        var text: String
        if probe:
            text = unservable.text
        else:
            text = (
                unservable.text
                + " (waited "
                + String(wait // _NS_PER_SEC)
                + " s for a worker that can run it)"
            )
        _ = set_remove(s.queue, QueueKey(s.ops.value_ref(at).request.qos.copy(), id))
        effects.append(
            Effect.Commit(
                ControlRecord.Refusal(RefusalRecord(operation=id, reason=text^))
            )
        )
