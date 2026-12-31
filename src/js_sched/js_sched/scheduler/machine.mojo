# =============================================================================
# machine.mojo: the scheduler as a state machine: one input in, effects out.
#
# The port of crates/js-sched/src/scheduler/machine.rs: `lease_grant`,
# `result_record`, `refusal_record`, `committed` and `StateMachine::apply`.
#
# Differences from the Rust code:
# - `apply` is a free function, not the `StateMachine` conformance: Mojo cannot
#   add a method to `Scheduler` from another module, and `core.mojo` cannot
#   import this one.
# - The three record readers answer the `Optional` fields of `ControlRecord`.
# =============================================================================

from js_sched.fence import HANDOVER_GRACE_NS
from js_sched.input import Event, Input
from js_sched.scheduler.commit import (
    lease_committed,
    refusal_committed,
    report,
    result_committed,
    started,
)
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.give_up import expire, reconcile
from js_sched.scheduler.phase import take_phase
from js_sched.scheduler.place import place
from js_sched.scheduler.queueing import retire, submit
from js_sched.scheduler.recover import adopt
from js_sched.scheduler.worker import Worker
from js_types.sched import (
    ControlRecord,
    Effect,
    LeaseGrant,
    RefusalRecord,
    ResultRecord,
    WorkerId,
)


def lease_grant(record: ControlRecord) -> Optional[LeaseGrant]:
    """The grant, if `record` is a lease record."""
    return record.lease.copy()


def result_record(record: ControlRecord) -> Optional[ResultRecord]:
    """The result, if `record` is a result record."""
    return record.result.copy()


def refusal_record(record: ControlRecord) -> Optional[RefusalRecord]:
    """The refusal, if `record` is a refusal record."""
    return record.refusal.copy()


def committed(mut s: Scheduler, record: ControlRecord) -> List[Effect]:
    """What the log committing `record` does. A record of another core of the log
    (jobs, alerts) is none of the kinds above and is not the scheduler's: it does
    nothing. Each kind is looked for on its own, so that the record of another
    kind is the case that the others share."""
    var effects = List[Effect]()
    var grant = lease_grant(record)
    if grant:
        lease_committed(s, grant.take(), effects)
    var result = result_record(record)
    if result:
        for e in result_committed(s, result.take()):
            effects.append(e.copy())
    var refusal = refusal_record(record)
    if refusal:
        for e in refusal_committed(s, refusal.take()):
            effects.append(e.copy())
    return effects^


def apply(mut s: Scheduler, input: Input) -> List[Effect]:
    """Applies `input` and returns the effects it calls for, in the order they
    should be carried out (Rust `StateMachine::apply`): farm time never goes back,
    `retire` and the cordons' progress run after every event, `Uncordon` places at
    once and `Tick` expires then places."""
    if input.now > s.now:
        s.now = input.now
    var effects = List[Effect]()
    ref event = input.event
    if event.is_worker_up():
        _worker_up(s, event)
    elif event.is_capacity():
        # The worker's capabilities are written: no kept match stands.
        s.matches.forget()
        var capacity = event.capacity.value().copy()
        var raw_memory_bytes = capacity.memory_bytes
        capacity = s.memory_percent.of_capacity(capacity)
        var at = s.workers.index_of(event.worker.value())
        if at >= 0:
            ref w = s.workers.value_mut(at)
            w.capacity = capacity^
            w.raw_memory_bytes = raw_memory_bytes
            w.caps = event.caps.value().copy()
            if w.last_heard < s.now:
                w.last_heard = s.now
    elif event.is_host_end():
        var at = s.workers.index_of(event.worker.value())
        if at >= 0:
            s.workers.value_mut(at).ends_at = event.ends_at
    elif event.is_heartbeat():
        var name = event.worker.value().copy()
        var at = s.workers.index_of(name)
        if at >= 0:
            var now = s.now
            var cfg = s.admission.cfg
            ref w = s.workers.value_mut(at)
            if w.last_heard < now:
                w.last_heard = now
            if event.load:
                var capacity = w.capacity.copy()
                w.load_state.accept(
                    event.load.value().copy(),
                    now,
                    capacity,
                    w.raw_memory_bytes,
                    w.leases > 0,
                    cfg,
                    s.admission.counters,
                )
            effects = reconcile(s, name^, event.running.copy())
    elif event.is_phase():
        effects = take_phase(s, event.worker.value().copy(), event.phase.value().copy())
    elif event.is_submit():
        effects = submit(s, event.waiter.value(), event.request.value().copy())
    elif event.is_committed():
        effects = committed(s, event.record.value().copy())
    elif event.is_started():
        started(s, event.operation.value(), event.lease.value())
    elif event.is_report():
        effects = report(
            s, event.operation.value(), event.lease.value(), event.outcome.value().copy()
        )
    elif event.is_tick():
        for e in expire(s):
            effects.append(e.copy())
        place(s, effects)
    elif event.is_cordon():
        s.cordons.cordon(event.worker.value().copy())
    elif event.is_drain():
        s.cordons.drain(event.worker.value().copy(), event.deadline.value())
    else:
        # Work may have waited for this worker alone: place it now, not at the
        # next tick.
        s.cordons.uncordon(event.worker.value())
        place(s, effects)
    retire(s)
    var holding = List[WorkerId]()
    for h in range(len(s.held)):
        var operation = s.held.value_ref(h).operation
        var held_by = s.ops.value_ref(s.ops.index_of(operation)).state.holding()
        if held_by:
            holding.append(held_by.value().worker.copy())
    s.cordons.progress(s.now, holding)
    return effects^


def _worker_up(mut s: Scheduler, event: Event):
    """The `Event.WorkerUp` arm of `apply`: a worker registered, or registered
    again."""
    # The worker's capabilities are written: no kept match stands.
    s.matches.forget()
    var name = event.worker.value().copy()
    var capacity = event.capacity.value().copy()
    var raw_memory_bytes = capacity.memory_bytes
    capacity = s.memory_percent.of_capacity(capacity)
    var now = s.now
    var at = s.workers.index_of(name)
    if at >= 0:
        ref w = s.workers.value_mut(at)
        if not event.instance.same_as(w.instance):
            # The replaced process was last heard no later than now, and is not
            # acknowledged from now on. Its leases are not given up here even when
            # it is proven stopped: the phase, taken next, may send a switching
            # lease's `Start` to the new process, and the first heartbeat decides
            # the rest.
            if event.predecessor_stopped:
                w.stopped_process = Optional[UInt64](w.process)
            w.process += 1
            # Not before a hold made for the leases taken in for it
            # (`hold_recovered_leases`).
            var ends = w.last_heard.saturating_add(HANDOVER_GRACE_NS)
            if ends > w.handover_ends:
                w.handover_ends = ends
        w.instance = event.instance.copy()
        w.capacity = capacity^
        w.raw_memory_bytes = raw_memory_bytes
        w.caps = event.caps.value().copy()
        w.last_heard = now
        w.session += 1
        # The readings of the session before say nothing about this one: its `seq`
        # starts again.
        w.load_state.new_session()
    else:
        var fresh = Worker(
            capacity^,
            raw_memory_bytes,
            event.caps.value().copy(),
            now,
            event.instance.copy(),
        )
        adopt(s, name, fresh)
        s.workers.insert(name^, fresh^)
