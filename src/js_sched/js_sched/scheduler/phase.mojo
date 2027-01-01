# =============================================================================
# phase.mojo: a worker's phase.
#
# The port of crates/js-sched/src/scheduler/phase.rs: `take_phase`.
#
# Taking a worker's phase, and sending a switching lease's `Start` again to the
# session that names it after the daemon restarted for the switch. How long a
# silent switching worker keeps its lease is `expire`'s, by `Worker.switching`.
#
# Differences from the Rust code:
# - A free function that takes the `Scheduler` first.
# =============================================================================

from js_sched.fence import SESSION_SWITCH_GRACE_NS
from js_sched.scheduler.core import Scheduler, StartSent
from js_types.sched import Effect, LeaseId, NodePhase, StartLease, WorkerId


def take_phase(mut s: Scheduler, worker: WorkerId, var phase: NodePhase) -> List[Effect]:
    """Takes `worker`'s phase (see `Event.Phase`); returns the `Start` sent again
    for the lease it switches the session for, if that `Start` went to an earlier
    session. The switch grace moves only when the phase changes."""
    var now = s.now
    var w = s.workers.index_of(worker)
    if w < 0:
        return List[Effect]()
    ref known = s.workers.value_mut(w)
    if known.last_heard < now:
        known.last_heard = now
    if known.phase != phase:
        known.switch_ends = now.saturating_add(SESSION_SWITCH_GRACE_NS)
    known.phase = phase^
    var session = known.session
    var process = known.process
    var switching = known.phase.switching()
    if not switching:
        return List[Effect]()
    var lease = switching.value()
    var h = s.held.index_of(lease)
    if h < 0:
        return List[Effect]()
    var operation = s.held.value_ref(h).operation
    ref op = s.ops.value_ref(s.ops.index_of(operation))
    var holding = op.state.holding()
    var here = Bool(holding) and holding.value().worker == worker
    # Not committed yet (its `Start` goes out when it is), or already sent to this
    # session.
    ref held = s.held.value_mut(h)
    if not held.start_sent:
        return List[Effect]()
    if not (here and held.start_sent.value().session != session):
        return List[Effect]()
    held.start_sent = Optional[StartSent](StartSent(at=now, session=session, process=process))
    var effects = List[Effect]()
    effects.append(
        Effect.Start(
            StartLease(
                worker=worker.copy(),
                lease=lease,
                operation=operation,
                key=op.request.key.copy(),
                kind=op.request.kind,
                resources=held.booked.copy(),
                fence=op.request.fence(),
                device=held.device.copy(),
            )
        )
    )
    return effects^
