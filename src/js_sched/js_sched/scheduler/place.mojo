# =============================================================================
# place.mojo: one placement round.
#
# The port of `Scheduler::place` of crates/js-sched/src/scheduler.rs (lines
# 630-931): refuse the operations that lost their lease as often as the cap
# allows, apply the key floors, then walk the queue most urgent first, fitting
# each operation to a worker (`servable.fit`), holding a worker for a blocked
# head or a whole-machine request, noting each operation's verdict, and granting
# the leases (each as an `Effect.Commit` of its grant), up to `PLACEMENT_ROUND`.
#
# The lease an operation gets if placed is numbered `next_seq` plus the number
# placed before it this round; the round's placements are granted (the leases
# numbered, `next_seq` moved, the queue and the books written) only after the walk
# over the queue, and in the order they were fitted.
#
# Differences from the Rust code:
# - A free function taking the `Scheduler` first; `effects` is the list the round
#   appends to (Rust's `&mut Vec<Effect>`).
# - Rust borrows the operation's request across the walk; here the request, and
#   what is read of the operation, are copied once for each queue entry. The
#   verdicts are two lists, the operation and its `Verdict`; a `BTreeSet` is a
#   sorted list; `Servable.probe`, `fit` and the others are the free functions
#   of `scheduler.servable`.
# - The closures of `reserve` and `reservation_ended` are values.
# =============================================================================

from js_sched.admission.counters import Blocked
from js_sched.ordered import OrderedMap, set_contains, set_insert, set_remove
from js_sched.scheduler.core import (
    Held,
    PLACEMENT_ROUND,
    QueueKey,
    Scheduler,
)
from js_sched.scheduler.gate import tail_of
from js_sched.scheduler.gate_ops import backfill_ask, noted
from js_sched.scheduler.loss import refuse_lost
from js_sched.scheduler.matches import keep_matches
from js_sched.scheduler.memory import (
    apply_key_floors,
    reclamp_key_floor,
    undo_key_raise,
)
from js_sched.scheduler.note import note
from js_sched.scheduler.queueing import charging
from js_sched.scheduler.reservation_ops import reservation_ended
from js_sched.scheduler.servable.attempt import Attempt
from js_sched.scheduler.servable.fit import fit, probe
from js_sched.scheduler.servable.heads import (
    hold_for_head_by_start,
    pool,
    reserve,
    roomy,
)
from js_sched.scheduler.servable.servable import Servable, Verdict
from js_sched.scheduler.servable.verdict import verdict as verdict_of
from js_sched.scheduler.view import cap_wall, seqs_left
from js_sched.scheduler.whole_order import PlacedOp, drain_order, lease_ends
from js_sched.scheduler.whole_round import (
    hold_whole,
    off_marks,
    quiet_take,
    whole_round,
)
from js_sched.reservation import ReservationEnd
from js_sched.scheduler.servable.matches import Matches
from js_sched.state import OpState
from js_sched.unservable import Unservable
from js_sched.whole.drain import Drain
from js_types.sched import (
    ControlRecord,
    Effect,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    OperationId,
    WorkerId,
)


def place(mut s: Scheduler, mut effects: List[Effect]):
    """One placement round. Each queued operation, most urgent first, goes to the
    least loaded live worker that serves its lease kind, satisfies its platform
    and has room for it, up to `PLACEMENT_ROUND` grants: the one with the least
    booked, as a share of its capacity (the larger of its CPU and memory shares),
    then the fewest leases, then the first by name (`Worker.load`), so work
    spreads over the farm instead of filling one worker after another. A round
    places no more leases than the block of sequences the scheduler was given has
    left (`use_seq_block`); the rest wait for the next round.

    Under admission by load (the default; `with_load_config`) an action has room
    where the load predicate admits it, and workers are ranked by what they are
    charged, measured and predicted, instead of by what is booked. A blocked head
    holds a worker (`hold_for_head_by_start`) and a whole-machine operation that
    fits nowhere, or an action that owns its worker, holds one worker that could
    run it; no operation after it in queue order is placed there but as backfill.
    Every queued operation is also checked against what live workers could ever
    give it (`note`). A probe (`Request.pin`) is judged by the probe rule
    (`admit_probe`) instead. The full text is that of `Scheduler::place` in
    crates/js-sched/src/scheduler.rs."""
    # A grant the store cannot take is useless, and a refusal as much.
    if s.store_down:
        return
    refuse_lost(s, effects)
    # Before any operation is fitted: a floor raised since it was queued applies.
    apply_key_floors(s)
    var now = s.now
    var left = seqs_left(s)
    var round = PLACEMENT_ROUND
    if left < UInt64(PLACEMENT_ROUND):
        round = Int(left)
    var kept_matches = s.matches.copy()
    s.matches = Matches()
    var servable = Servable.resume(s.workers, s.cordons, now, kept_matches^)
    var placed = List[PlacedOp]()
    var verdict_ids = List[OperationId]()
    var verdicts = List[Verdict]()
    var stuck = List[OperationId]()
    var start = s.backfill.round()
    var reserved = start.reserved.copy()
    var holds = start.holds.copy()
    var reservations = OrderedMap[OperationId, WorkerId]()
    var whole = whole_round(s)
    var head_holds = OrderedMap[OperationId, WorkerId]()
    var held_pools = List[Int]()
    var ids = List[OperationId]()
    for k in s.queue:
        ids.append(k.id)
    for position in range(len(ids)):
        var id = ids[position]
        var at = s.ops.index_of(id)
        var request = s.ops.value_ref(at).request.copy()
        var op_avoid = s.ops.value_ref(at).avoid.copy()
        var op_unservable = Bool(s.ops.value_ref(at).unservable)
        # A memory a key floor gave it never owns a worker whole while another
        # could take it.
        var key_raised = False
        var applied = s.ops.value_ref(at).key_applied
        if applied:
            key_raised = (
                not applied.value().undone
                and applied.value().applied == request.resources.memory_bytes
            )
        # The lease it gets if it is placed now: leases are numbered in the
        # order of `placed` below.
        var lease = LeaseId.new(s.term, s.next_seq + UInt64(len(placed)))
        servable.for_wall(s.max_walls.get(id))
        # Only an operation that can still be fitted this round (the round is not
        # full) is judged against the workers; the figures of an attempt are read
        # for nothing else.
        var attempt = Optional[Attempt]()
        if len(placed) < round:
            var charged = charging(s, id, request)
            var fit_minutes = s.admission.fit_minutes(id, charged.profile)
            # A whole-machine request avoids the workers in a back-off for it,
            # and is never granted one barred to it.
            var kept_off = s.drain.kept_off(id, now)
            var avoid = Drain.avoiding(op_avoid, kept_off.soft)
            # A whole-machine request is not placed on a worker another
            # request's mark is on.
            var takes_whole = request.kind == LeaseKind.WholeMachine and not request.pin
            var unmarked = Optional[List[WorkerId]]()
            if takes_whole:
                unmarked = off_marks(s, reserved, id)
            var round_reserved = reserved.copy()
            if unmarked:
                round_reserved = unmarked.value().copy()
            attempt = Optional[Attempt](
                Attempt(
                    request.copy(),
                    round_reserved^,
                    holds.starts.copy(),
                    backfill_ask(s, id),
                    kept_off.hard.copy(),
                    avoid^,
                    key_raised,
                    s.backfill.only_of(id),
                    s.backfill.judged_of(id),
                    s.backfill.memory_judged_of(id),
                    charged.cost,
                    charged.profile.copy(),
                    lease,
                    fit_minutes,
                )
            )
        # A probe is placed by the probe rule and its worker's room alone: it
        # never looks at another worker and holds none. A whole-machine probe is
        # held to the whole-node caps and counts as a whole worker, as any
        # whole-machine request. One the rule refuses is refused at once.
        if request.pin:
            var whole_kind = request.kind == LeaseKind.WholeMachine
            var refusal = probe(s.workers, s.cordons, now, request.pin.value(), request)
            if refusal:
                verdict_ids.append(id)
                verdicts.append(Verdict.Unservable(Unservable.Probe(refusal.take())))
            elif len(placed) < round and (
                not whole_kind or quiet_take(s, whole, id)
            ):
                var f = fit(servable, s.workers, s.admission, s.curves, attempt.value())
                if f.placed:
                    if whole_kind:
                        whole.placed_whole()
                    placed.append(PlacedOp(id, noted(f.placed.take(), attempt.value(), holds)))
            continue
        var blocked = Optional[Blocked]()
        var fitted = False
        # A whole-machine request over a cap takes no quiet worker; it waits as
        # any request that cannot be placed does.
        if len(placed) < round and (
            request.kind != LeaseKind.WholeMachine or quiet_take(s, whole, id)
        ):
            var f = fit(servable, s.workers, s.admission, s.curves, attempt.value())
            blocked = f.blocked
            if f.placed:
                placed.append(PlacedOp(id, noted(f.placed.take(), attempt.value(), holds)))
                fitted = True
        var found = Verdict.Servable()
        if not fitted:
            found = verdict_of(servable, s.workers, request)
        # A whole-machine request that is placed, or cannot be served, has no
        # hold to count; one that fits ahead of the rest counts as a whole
        # worker.
        if request.kind == LeaseKind.WholeMachine and (
            fitted or not found.is_servable()
        ):
            _ = s.drain.marks.remove(id)
            if fitted:
                whole.placed_whole()
        elif not fitted and request.kind != LeaseKind.WholeMachine:
            whole.waiting_ordinary(UInt64(position), id)
        # A whole-machine request holds a worker while it waits for it to
        # empty, and so does an action that owns its worker; the drain order of
        # a configured whole-node pool is for whole-machine requests alone.
        if (
            not fitted
            and (request.kind == LeaseKind.WholeMachine or request.owns_worker())
            and found.is_servable()
            and not s.backfill.only_of(id)
        ):
            s.backfill.blocked(id, now)
            var held_name = Optional[WorkerId]()
            var held_tail = Optional[UInt64]()
            if s.whole_node and request.kind == LeaseKind.WholeMachine:
                var turn = s.drain.turn(id, now)
                var hold = hold_whole(
                    s, servable, whole, id, UInt64(position), reserved, placed, turn^
                )
                if hold.is_held():
                    whole.marks.insert(id, hold.mark.take())
                    held_name = hold.worker.take()
                    held_tail = hold.start
                elif hold.is_stopped():
                    whole.waits.insert(id, hold.wait.take())
            else:
                # An action that owns its worker, and a whole-machine request
                # without whole-node settings: one worker per pool, by the least
                # tail, picked again every round, the first request in queue
                # order taking it (an owner action shares its pool's slot with a
                # blocked head below; a whole-machine request's pool holds only
                # whole-machine requests). The drain order is read only while
                # the pool's slot is open.
                var pool_at = pool(servable, s.workers, request)
                if not set_contains(held_pools, pool_at):
                    var drain = drain_order(s, placed)
                    var off = off_marks(s, reserved, id)
                    var from_reserved = reserved.copy()
                    if off:
                        from_reserved = off.value().copy()
                    var name = reserve(
                        servable,
                        s.workers,
                        request,
                        from_reserved,
                        op_avoid,
                        Optional[WorkerId](),
                        drain,
                    )
                    if name:
                        held_tail = tail_of(drain, name.value())
                        held_name = name^
                if held_name:
                    _ = set_insert(held_pools, pool_at)
            if held_name:
                var name = held_name.take()
                s.backfill.hold(holds, id, name, held_tail)
                _ = set_insert(reserved, name.copy())
                reservations.insert(id, name^)
        # A blocked head holds the worker with the most headroom, one per pool:
        # requests after it in queue order are not placed there (but as
        # backfill), so the worker empties as its leases end instead of being
        # refilled by small work. The pool's slot is taken only by a request
        # that holds a worker: one that cannot (an exclusive action, say) leaves
        # it to the next blocked request.
        var head_pool = Optional[Int]()
        if blocked and blocked.value() == Blocked.Load:
            head_pool = Optional[Int](pool(servable, s.workers, request))
        if (
            head_pool
            and not set_contains(held_pools, head_pool.value())
            and not s.backfill.only_of(id)
        ):
            var off = off_marks(s, reserved, id)
            var head_reserved = reserved.copy()
            if off:
                head_reserved = off.value().copy()
            var head_attempt = attempt.value().copy()
            head_attempt.reserved = head_reserved^
            head_attempt.starts = holds.starts.copy()
            head_attempt.avoid = op_avoid.copy()
            var kept = s.head_holds.get(id)
            # By the start time, whether or not whole-node settings are on.
            var ends = lease_ends(s, placed)
            var head = hold_for_head_by_start(
                servable, s.workers, s.admission, head_attempt, ends
            )
            if head:
                var name = head.value().worker.copy()
                if not (kept and kept.value() == name):
                    s.admission.counters.reservations += 1
                s.backfill.hold(holds, id, name, head.value().start)
                _ = set_insert(reserved, name.copy())
                head_holds.insert(id, name^)
                _ = set_insert(held_pools, head_pool.value())
        if (
            not fitted
            and key_raised
            and found.is_servable()
            and not roomy(servable, s.workers, request)
        ):
            # Only a worker the raise would own whole is left: it books what it
            # asked for before the floor instead.
            stuck.append(id)
        if op_unservable or not found.is_servable():
            verdict_ids.append(id)
            verdicts.append(found^)
    keep_matches(s, servable^.into_matches())
    for id in stuck:
        undo_key_raise(s, id)
    s.reservations = reservations^
    s.drain.marks = whole.marks.copy()
    s.drain.waits = whole.waits.copy()
    s.head_holds = head_holds^
    s.backfill.end_round(holds^, now)
    for i in range(len(verdicts)):
        var id = verdict_ids[i]
        # A size a key floor gave it and no live worker can hold is lowered, not
        # waited on: the next round judges the smaller request.
        if verdicts[i].is_unservable() and reclamp_key_floor(s, id):
            continue
        note(s, id, verdicts[i].copy(), effects)
    for i in range(len(placed)):
        var id = placed[i].operation
        var worker = placed[i].placed.worker.copy()
        reservation_ended(s, id, ReservationEnd.Started(worker.copy()))
        var lease = LeaseId.new(s.term, s.next_seq)
        s.next_seq += 1
        var at = s.ops.index_of(id)
        _ = set_remove(s.queue, QueueKey(s.ops.value_ref(at).request.qos.copy(), id))
        s.ops.value_mut(at).state = OpState.Leased(
            lease, worker.copy(), committed=False
        )
        var cost = placed[i].placed.cost
        s.held.insert(
            lease,
            Held(
                id,
                placed[i].placed.booked.copy(),
                cost,
                placed[i].placed.device.copy(),
                s.now,
                placed[i].placed.placement,
            ),
        )
        cap_wall(s, id, worker)
        effects.append(
            Effect.Commit(
                ControlRecord.Lease(
                    LeaseGrant(lease=lease, operation=id, worker=worker^, cost=cost)
                )
            )
        )
