# =============================================================================
# test_whole_node_restore.mojo: restored whole-node state and bars at their
# edges (`restore_whole`, `bar_whole`, `unplace_keeping_queued_at`): bars
# restored for workers that register later, a hard bar next to a soft
# preference, a restore that replaces what the operation had, a deadline already
# passed, restored marks over the ceiling, the history a requeue keeps, bars on a
# probe, a held operation and an action, and the backfill start of a mark whose
# tail is unknown or restored. Every time is farm time fed to the scheduler;
# nothing waits.
#
# The port of crates/js-sched/tests/whole_node_restore.rs: the tests
# `a_hard_bar_does_not_hide_the_worker_left_to_avoid`,
# `restored_bars_hold_and_apply_to_workers_that_register_later`,
# `a_restore_replaces_what_the_operation_had`,
# `restored_deadlines_and_marks_meet_the_caps`,
# `a_requeue_keeps_the_restored_history_and_refuses_what_unplace_refuses`,
# `bars_on_a_probe_a_held_operation_and_an_action`,
# `a_mark_made_with_no_known_tail_admits_no_backfill`,
# `a_restored_mark_bounds_backfill_by_its_own_tail` and
# `a_mark_the_caps_refuse_a_move_stays_on_its_worker`.
#
# Differences from the Rust tests: the rigs are `js_sched.testing_whole`; the
# bars read back are compared as text (`bars_text`); a refused call is a
# `WholeError` raised and caught, compared with `==`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.backfill import Backfill
from js_sched.input import Event
from js_sched.scheduler.cancel import cancel_whole
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.gate_ops import with_backfill
from js_sched.scheduler.ids import unplace_keeping_queued_at
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, take_in
from js_sched.scheduler.snapshot import queue_snapshot
from js_sched.scheduler.view import booked, leases_on, next_operation
from js_sched.scheduler.view import state as op_state
from js_sched.scheduler.whole_api import set_max_wall, whole_mark, whole_wait
from js_sched.scheduler.whole_restore import (
    RestoredMark,
    WholeError,
    bar_whole,
    restore_whole,
    whole_barred,
)
from js_sched.scheduler.whole_view import whole_state, whole_summary
from js_sched.state import OpState
from js_sched.testing_whole import (
    DAY,
    Farm,
    MAX_WALL,
    ask,
    bars_text,
    booked as booked_rule,
    cfg,
    farm,
    job,
    mark_on,
    placed,
    request,
    restored,
    secs,
    snapshot,
    t,
    w,
)
from js_sched.whole.bar import Bar
from js_types.sched import (
    ControlRecord,
    FarmTime,
    LeaseGrant,
    LeaseId,
    LeaseKind,
    OperationId,
    WaiterId,
    WorkerId,
)
from js_whole import WholeNodeConfig


def _only(grants: List[LeaseGrant], op: OperationId, name: String) -> Bool:
    var at = placed(grants)
    return len(at) == 1 and at[0].operation == op and at[0].worker == w(name)


def test_a_hard_bar_does_not_hide_the_worker_left_to_avoid() raises:
    var f = farm(cfg(0, 2))
    f.worker("a")
    f.worker("b")
    var op = next_operation(f.s)
    f.next_n += 1
    var avoiding = Fate()
    avoiding.avoid.append(w("b"))
    var taken = take_in(
        f.s,
        Recovered(
            op,
            request(f.next_n, LeaseKind.WholeMachine),
            WaiterId(1),
            Optional[RecoveredLease](),
            0,
            Optional[Fate](avoiding^),
        ),
    )
    assert_true(taken)
    bar_whole(f.s, op, w("a"), Bar.ForLife)
    assert_true(_only(f.grants(), op, "b"))

    var g = farm(cfg(0, 2))
    g.worker("a")
    g.worker("b")
    var second = g.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    bar_whole(g.s, second, w("a"), Bar.ForLife)
    bar_whole(g.s, second, w("b"), Bar.Backoff(t(100_000)))
    assert_true(_only(g.grants(), second, "b"))


def test_restored_bars_hold_and_apply_to_workers_that_register_later() raises:
    var f = farm(cfg(0, 2))
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var state = restored(op, Optional[RestoredMark]())
    state.bars.insert(w("a"), Bar.ForLife)
    state.bars.insert(w("b"), Bar.Until(t(50_000)))
    state.bars.insert(w("c"), Bar.Backoff(t(50_000)))
    restore_whole(f.s, state^)
    assert_equal(
        bars_text(whole_barred(f.s, op, t(0))),
        "a:ForLife b:Until(50000) c:Backoff(50000)",
    )
    f.worker("a")
    f.worker("b")
    assert_equal(len(f.grants()), 0)
    assert_false(Bool(whole_mark(f.s, op)))
    f.worker("c")
    assert_true(_only(f.grants(), op, "c"))


def test_a_restore_replaces_what_the_operation_had() raises:
    var f = farm(cfg(0, 2))
    f.worker("a")
    _ = f.lease_on("a", secs(MAX_WALL))
    f.worker("c")
    _ = f.lease_on("c", secs(2 * MAX_WALL))
    var op = ask(f)
    var full = restored(op, Optional[RestoredMark](mark_on("a")))
    full.bars.insert(w("c"), Bar.ForLife)
    restore_whole(f.s, full^)
    assert_true(whole_mark(f.s, op).value().deadline == t(600_000))
    var before = snapshot(f)
    var refused = False
    try:
        restore_whole(f.s, restored(op, Optional[RestoredMark](mark_on("z"))))
    except e:
        refused = True
        assert_true(e == WholeError.UnknownWorker(op, w("z")))
    assert_true(refused)
    assert_equal(snapshot(f), before)
    restore_whole(f.s, restored(op, Optional[RestoredMark]()))
    assert_false(Bool(whole_mark(f.s, op)))
    assert_equal(len(whole_barred(f.s, op, t(0))), 0)
    var cleared = snapshot(f)
    restore_whole(f.s, restored(op, Optional[RestoredMark]()))
    assert_equal(snapshot(f), cleared)


struct _Marked(Movable):
    var f: Farm
    var lease: LeaseGrant
    var op: OperationId

    def __init__(out self, var f: Farm, var lease: LeaseGrant, op: OperationId):
        self.f = f^
        self.lease = lease^
        self.op = op


def _marked(var config: WholeNodeConfig) raises -> _Marked:
    """One worker `a` with a lease that may run ten minutes from zero, and a
    whole-machine request that marks it: the farm, the lease and the request."""
    var f = farm(config^)
    f.worker("a")
    var lease = f.lease(secs(MAX_WALL))
    var op = ask(f)
    return _Marked(f^, lease^, op)


def test_restored_deadlines_and_marks_meet_the_caps() raises:
    var m = _marked(cfg(0, 2))
    var passed_mark = mark_on("a")
    passed_mark.deadline = t(30_000)
    restore_whole(m.f.s, restored(m.op, Optional[RestoredMark](passed_mark^)))
    assert_equal(len(m.f.advance(40_000)), 0)
    var state = whole_state(m.f.s, m.op).value().copy()
    assert_true(state.is_holding())
    assert_true(state.worker.value() == w("a"))
    assert_true(state.deadline == t(30_000))
    m.f.finish(m.lease)
    assert_true(_only(m.f.grants(), m.op, "a"))

    var z = _marked(cfg(0, 2))
    var zero_mark = mark_on("a")
    zero_mark.deadline = t(0)
    restore_whole(z.f.s, restored(z.op, Optional[RestoredMark](zero_mark^)))
    assert_equal(len(z.f.grants()), 0)
    assert_true(whole_mark(z.f.s, z.op).value().worker == w("a"))
    assert_equal(len(whole_barred(z.f.s, z.op, t(0))), 0)

    var one = cfg(0, 2)
    one.max_whole_node = Optional[UInt64](UInt64(1))
    var g = farm(one^)
    g.worker("a")
    _ = g.lease_on("a", secs(MAX_WALL))
    g.worker("c")
    _ = g.lease_on("c", secs(2 * MAX_WALL))
    var older = g.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var newer = g.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    restore_whole(g.s, restored(older, Optional[RestoredMark](mark_on("a"))))
    var later = mark_on("c")
    later.made = t(5_000)
    restore_whole(g.s, restored(newer, Optional[RestoredMark](later^)))
    assert_equal(len(g.grants()), 0)
    assert_true(whole_mark(g.s, older).value().worker == w("a"))
    assert_false(Bool(whole_mark(g.s, newer)))
    var wait = whole_wait(g.s, newer)
    assert_true(Bool(wait) and Bool(wait.value().blocked()))
    assert_equal(whole_summary(g.s).value().marks, 1)


def test_a_requeue_keeps_the_restored_history_and_refuses_what_unplace_refuses() raises:
    var f = farm(cfg(30_000, 2))
    f.worker("a")
    var running = f.lease(secs(MAX_WALL))
    f.worker("b")
    var empty = booked(f.s, w("b"))
    assert_equal(len(f.advance(100_000)), 0)
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var state = restored(op, Optional[RestoredMark]())
    state.queued_at = t(20_000)
    state.bars.insert(w("c"), Bar.ForLife)
    restore_whole(f.s, state^)
    var grants = f.grants()
    assert_true(_only(grants, op, "b"))
    assert_equal(len(f.advance(110_000)), 0)
    _ = f.feed(Event.Committed(ControlRecord.Lease(grants[0].copy())))
    _ = f.feed(Event.Cordon(w("b")))

    var before = snapshot(f)
    assert_false(Bool(unplace_keeping_queued_at(f.s, LeaseId.new(9, 9))))
    assert_false(Bool(unplace_keeping_queued_at(f.s, running.lease)))
    assert_equal(snapshot(f), before)

    assert_true(unplace_keeping_queued_at(f.s, grants[0].lease).value() == op)
    var undone = snapshot(f)
    assert_false(Bool(unplace_keeping_queued_at(f.s, grants[0].lease)))
    assert_equal(snapshot(f), undone)
    assert_true(booked(f.s, w("b")).value() == empty.value())
    var late = f.feed(Event.Committed(ControlRecord.Lease(grants[0].copy())))
    for e in late:
        assert_false(e.is_start())
    assert_equal(len(f.grants()), 0)
    var mark = whole_mark(f.s, op).value().copy()
    assert_true(mark.worker == w("a"))
    assert_true(mark.made == t(110_000))
    assert_equal(bars_text(whole_barred(f.s, op, t(110_000))), "c:ForLife")
    assert_equal(queue_snapshot(f.s).oldest_age.value(), secs(90))


def test_bars_on_a_probe_a_held_operation_and_an_action() raises:
    var f = farm(cfg(0, 2))
    f.worker("a")
    var action = f.lease(secs(MAX_WALL))
    f.worker("p")
    _ = f.feed(Event.Cordon(w("p")))
    var probe = next_operation(f.s)
    f.next_n += 1
    var pinned = request(f.next_n, LeaseKind.WholeMachine)
    pinned.pin = Optional[WorkerId](w("p"))
    f.submit(pinned^)
    bar_whole(f.s, probe, w("p"), Bar.ForLife)
    assert_equal(len(f.grants()), 0)
    assert_true(op_state(f.s, probe).value() == OpState.Queued())
    var cancelled = cancel_whole(f.s, probe)
    assert_true(cancelled.is_queued())
    assert_false(Bool(cancelled.mark))

    f.worker("b")
    var held = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var grants = f.grants()
    assert_true(_only(grants, held, "b"))
    _ = f.feed(Event.Committed(ControlRecord.Lease(grants[0].copy())))
    bar_whole(f.s, held, w("b"), Bar.ForLife)
    var leased = op_state(f.s, held).value().copy()
    assert_true(leased._committed)
    var on = leases_on(f.s, w("b"))
    assert_equal(len(on), 1)
    assert_true(on[0] == grants[0].lease)
    assert_true(unplace_keeping_queued_at(f.s, grants[0].lease).value() == held)
    assert_equal(len(f.grants()), 0)
    assert_true(op_state(f.s, held).value() == OpState.Queued())

    var before = snapshot(f)
    var refused = False
    try:
        bar_whole(f.s, action.operation, w("a"), Bar.ForLife)
    except e:
        refused = True
        assert_true(e == WholeError.NotWholeMachine(action.operation))
    assert_true(refused)
    assert_equal(snapshot(f), before)


def _backfilled() -> Farm:
    """A scheduler with whole-node settings and backfill enforced up to a day, by
    the booked rule."""
    var s = Scheduler(1)
    with_load_config(s, booked_rule())
    with_whole_node(s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))
    with_backfill(s, Backfill.enforced(DAY))
    return Farm(s^)


def test_a_mark_made_with_no_known_tail_admits_no_backfill() raises:
    var f = _backfilled()
    f.worker("a")
    var lease = f.place_on("a", Optional[UInt64]())
    var whole = f.whole()
    assert_false(Bool(whole_mark(f.s, whole).value().tail_end))
    set_max_wall(f.s, lease.operation, secs(600))
    f.at(10_000)
    f.beat()
    assert_false(Bool(job(f, secs(1))))
    assert_false(Bool(whole_mark(f.s, whole).value().tail_end))


def test_a_restored_mark_bounds_backfill_by_its_own_tail() raises:
    var f = _backfilled()
    f.worker("a")
    var lease = f.lease_on("a", secs(600))
    var whole = f.whole()
    var mark = whole_mark(f.s, whole).value().copy()
    assert_true(mark.tail_end.value() == t(600_000))
    set_max_wall(f.s, lease.operation, secs(1_200))
    var replaced = RestoredMark(w("a"), t(5_000), mark.deadline, Optional[FarmTime](t(900_000)))
    restore_whole(f.s, restored(whole, Optional[RestoredMark](replaced^)))
    f.at(10_000)
    f.beat()
    assert_false(Bool(job(f, secs(850))))
    assert_true(job(f, secs(700)).value() == w("a"))

    var g = _backfilled()
    g.worker("a")
    _ = g.place_on("a", Optional[UInt64]())
    var second = g.whole()
    var made = whole_mark(g.s, second).value().copy()
    var known = RestoredMark(w("a"), made.made, made.deadline, Optional[FarmTime](t(400_000)))
    restore_whole(g.s, restored(second, Optional[RestoredMark](known^)))
    g.at(20_000)
    g.beat()
    assert_false(Bool(job(g, secs(350))))
    assert_true(job(g, secs(300)).value() == w("a"))
    assert_true(whole_mark(g.s, second).value().tail_end.value() == t(400_000))


def test_a_mark_the_caps_refuse_a_move_stays_on_its_worker() raises:
    var config = cfg(0, 2)
    config.max_draining = 1
    var f = farm(config^)
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    var walls = List[UInt64]()
    walls.append(MAX_WALL)
    walls.append(MAX_WALL)
    walls.append(60)
    for i in range(3):
        f.worker(names[i])
        _ = f.lease_on(names[i], secs(walls[i]))
    var first = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var second = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    restore_whole(f.s, restored(first, Optional[RestoredMark](mark_on("a"))))
    restore_whole(f.s, restored(second, Optional[RestoredMark](mark_on("b"))))
    var times = List[UInt64]()
    times.append(0)
    times.append(10_000)
    for ms in times:
        f.at(ms)
        f.beat()
        assert_equal(len(f.grants()), 0)
        var on_first = whole_mark(f.s, first).value().copy()
        var on_second = whole_mark(f.s, second).value().copy()
        assert_true(on_first.worker == w("a") and on_first.made == t(0))
        assert_true(on_second.worker == w("b") and on_second.made == t(0))
        assert_false(Bool(whole_wait(f.s, first)))
        assert_false(Bool(whole_wait(f.s, second)))


def main() raises:
    test_a_hard_bar_does_not_hide_the_worker_left_to_avoid()
    test_restored_bars_hold_and_apply_to_workers_that_register_later()
    test_a_restore_replaces_what_the_operation_had()
    test_restored_deadlines_and_marks_meet_the_caps()
    test_a_requeue_keeps_the_restored_history_and_refuses_what_unplace_refuses()
    test_bars_on_a_probe_a_held_operation_and_an_action()
    test_a_mark_made_with_no_known_tail_admits_no_backfill()
    test_a_restored_mark_bounds_backfill_by_its_own_tail()
    test_a_mark_the_caps_refuse_a_move_stays_on_its_worker()
    print("test_whole_node_restore: PASS")
