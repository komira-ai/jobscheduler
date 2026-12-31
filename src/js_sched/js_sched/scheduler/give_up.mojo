# =============================================================================
# give_up.mojo: leases given up for a silent worker or a heartbeat that leaves
# them out.
#
# The port of crates/js-sched/src/scheduler/give_up.rs: `expire` and
# `reconcile`.
#
# Differences from the Rust code:
# - Free functions that take the `Scheduler` first.
# - The leases to give up are collected first in a `_Given` list, as Rust
#   collects a `Vec`, and then handled in lease order.
# =============================================================================

from js_sched.fence import START_GRACE_NS
from js_sched.requeue import RequeueReason
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.fault import not_started, restarted, unproven
from js_sched.scheduler.outage import settling
from js_sched.scheduler.queueing import requeue
from js_types.sched import Effect, FarmTime, LeaseId, OperationId, WorkerId


struct _Given(Copyable, Movable):
    """A lease to give up, and why."""

    var id: OperationId
    var lease: LeaseId
    var worker: WorkerId
    var reason: RequeueReason

    def __init__(
        out self,
        id: OperationId,
        lease: LeaseId,
        var worker: WorkerId,
        reason: RequeueReason,
    ):
        self.id = id
        self.lease = lease
        self.worker = worker^
        self.reason = reason


def expire(mut s: Scheduler) -> List[Effect]:
    """Sends every lease held on a worker not heard from for G back to the queue,
    except the lease a worker switches the GUI session for, which is kept until
    the switch grace ends.

    A lease whose `Start` was sent is charged to the operation's farm budget as a
    run lost to silence (`unproven`). Answers the result proposed for one past the
    budget, which ends the operation once committed.

    Gives up nothing while the state store is down or has not been back for the
    grace (`store_available`)."""
    if settling(s):
        return List[Effect]()
    var now = s.now
    var expired = List[_Given]()
    for h in range(len(s.held)):
        var lease = s.held.key_at(h)
        var operation = s.held.value_ref(h).operation
        ref op = s.ops.value_ref(s.ops.index_of(operation))
        var holding = op.state.holding()
        # A recovered lease waits for its worker to register again.
        if holding:
            var until = s.awaited.get(holding.value().worker)
            if until and now < until.value():
                continue
        var w = -1
        if holding:
            w = s.workers.index_of(holding.value().worker)
        if w >= 0:
            ref worker = s.workers.value_ref(w)
            if worker.alive(now) or worker.switching(lease, now):
                continue
        var switched = False
        if w >= 0:
            var switching = s.workers.value_ref(w).phase.switching()
            switched = Bool(switching) and switching.value() == lease
        var reason = RequeueReason.Silent
        if switched:
            reason = RequeueReason.SessionSwitch
        # The give-up's own result is on its way to the log.
        if op.gave_up:
            continue
        if not holding:
            continue
        expired.append(_Given(operation, lease, holding.value().worker.copy(), reason))
    var effects = List[Effect]()
    for given in expired:
        if given.reason == RequeueReason.Silent:
            for e in unproven(s, given.id, given.lease, given.worker, given.reason):
                effects.append(e.copy())
        else:
            requeue(s, given.id, given.reason)
    return effects^


def reconcile(mut s: Scheduler, worker: WorkerId, running: List[LeaseId]) -> List[Effect]:
    """Sends back to the queue every committed lease held on `worker` that
    `running` leaves out, if its `Start` went to an earlier session of the
    current daemon process, to the earlier process proven stopped (at once, as a
    farm fault: `farm_fault`), to another earlier process once the handover grace
    has ended, or to the current session and has been out for `START_GRACE_NS`. A
    lease whose result was reported is kept: that result is on its way to the
    log. A lease lost to a restart, or replaced, is charged to the operation's
    farm budget (`farm_fault`). Answers the result proposed for one past it, which
    ends the operation once committed. Not held back by the state store's outage:
    the heartbeat that asks is fresh evidence of what the worker runs."""
    var session = UInt64(0)
    var process = UInt64(0)
    var handover_ends = FarmTime.default()
    var stopped = Optional[UInt64]()
    var w = s.workers.index_of(worker)
    if w >= 0:
        ref known = s.workers.value_ref(w)
        session = known.session
        process = known.process
        handover_ends = known.handover_ends
        stopped = known.stopped_process
    var now = s.now
    var lost = List[_Given]()
    for h in range(len(s.held)):
        var lease = s.held.key_at(h)
        ref held = s.held.value_ref(h)
        if not held.start_sent:
            continue
        var sent = held.start_sent.value()
        var due: Bool
        var reason: RequeueReason
        if sent.process != process and stopped and stopped.value() == sent.process:
            # Its successor killed it before registering.
            due = True
            reason = RequeueReason.Restarted
        elif sent.process != process:
            # Another process may still run it: only its fence ends that.
            due = now >= handover_ends
            reason = RequeueReason.Replaced
        elif sent.session != session:
            # A `Start` sent to an earlier session of this process reached it
            # before it registered again, and then it lists it, or never will.
            due = True
            reason = RequeueReason.Reconnected
        else:
            due = now >= sent.at.saturating_add(START_GRACE_NS)
            reason = RequeueReason.NotStarted
        ref op = s.ops.value_ref(s.ops.index_of(held.operation))
        if not due or op.result_proposed:
            continue
        var listed = False
        for r in running:
            if r == lease:
                listed = True
                break
        if listed:
            continue
        var holding = op.state.holding()
        if not holding or holding.value().worker != worker:
            continue
        lost.append(_Given(held.operation, lease, worker.copy(), reason))
    var effects = List[Effect]()
    for given in lost:
        if given.reason == RequeueReason.Restarted:
            for e in restarted(s, given.id, given.lease, worker):
                effects.append(e.copy())
        elif given.reason == RequeueReason.Replaced:
            for e in unproven(s, given.id, given.lease, worker, given.reason):
                effects.append(e.copy())
        elif given.reason == RequeueReason.NotStarted:
            for e in not_started(s, given.id, given.lease, worker):
                effects.append(e.copy())
        else:
            requeue(s, given.id, given.reason)
    return effects^
