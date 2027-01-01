# =============================================================================
# test_whole_node_api.mojo: the whole-node state a caller gives the scheduler
# from outside, and reads back: restored marks, counts and bars, hard bars, the
# queue time kept across a requeue, cancel in every state, and the tail a mark
# keeps. Every time is farm time fed to the scheduler; nothing waits.
#
# The port of crates/js-sched/tests/whole_node_api.rs: the tests
# `restore_whole_keeps_queued_at_and_the_mark`, `a_requeue_keeps_queued_at`,
# `a_hard_bar_is_never_offered`, `a_bar_on_the_marked_worker_drops_the_mark`,
# `cancel_whole_ends_a_leased_and_a_running_operation`,
# `whole_marked_worker_holder_and_room_read_the_last_round`,
# `the_mark_keeps_the_tail_it_was_chosen_on` and
# `restore_refuses_what_it_cannot_hold`.
#
# Differences from the Rust tests: the rigs are `js_sched.testing_whole`;
# `snapshot` is the text of the fields a whole-node call could change
# (`scheduler_text`); the error comparisons are by `==` of the error and by its
# text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.backfill import Backfill
from js_sched.input import Event
from js_sched.ordered import OrderedMap
from js_sched.scheduler.cancel import Cancelled, cancel_whole
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.gate_ops import with_backfill
from js_sched.scheduler.ids import unplace, unplace_keeping_queued_at
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, take_in
from js_sched.scheduler.snapshot import queue_snapshot
from js_sched.scheduler.view import next_operation
from js_sched.scheduler.view import state as op_state
from js_sched.scheduler.whole_api import set_max_wall, whole_mark
from js_sched.scheduler.whole_restore import (
    RestoredMark,
    RestoredWhole,
    WholeError,
    bar_whole,
    restore_whole,
    whole_barred,
)
from js_sched.scheduler.whole_room import Room, whole_holder, whole_marked_worker, whole_room
from js_sched.scheduler.whole_view import whole_state
from js_sched.testing_whole import (
    DAY,
    Farm,
    MAX_WALL,
    ask,
    bars_text,
    booked,
    busy,
    cfg,
    done_ref,
    farm,
    job,
    mark_on,
    ordinary_worker,
    placed,
    placed_is,
    request,
    restored,
    secs,
    snapshot,
    t,
    times_text,
    w,
    waiter,
)
from js_sched.whole.bar import Bar
from js_sched.whole.drain import WholeMark
from js_types.sched import (
    ControlRecord,
    FarmTime,
    LeaseKind,
    OperationId,
    Outcome,
    WaiterId,
    WorkerId,
)
from js_whole import WholeNodeConfig


struct _Requeued(Movable):
    var f: Farm
    var op: OperationId

    def __init__(out self, var f: Farm, op: OperationId):
        self.f = f^
        self.op = op


def test_restore_whole_keeps_queued_at_and_the_mark() raises:
    var f = busy(cfg(30_000, 2))
    assert_equal(len(f.advance(200_000)), 0)
    var op = next_operation(f.s)
    f.next_n += 1
    var taken = take_in(
        f.s,
        Recovered(
            op,
            request(f.next_n, LeaseKind.WholeMachine),
            WaiterId(1),
            Optional[RecoveredLease](),
            0,
            Optional[Fate](),
        ),
    )
    assert_true(taken)
    var mark = RestoredMark(w("a"), t(150_000), t(260_000), Optional[FarmTime](t(500_000)))
    var state = RestoredWhole(
        op, t(100_000), OrderedMap[WorkerId, Bar](), Optional[RestoredMark](mark^)
    )
    restore_whole(f.s, state^)
    assert_equal(len(f.grants()), 0)
    var standing = WholeMark(
        worker=w("a"), made=t(150_000), deadline=t(260_000), tail_end=Optional[FarmTime](t(500_000))
    )
    assert_true(whole_mark(f.s, op).value() == standing)
    assert_true(f.held_for(op).value() == w("a"))
    assert_equal(len(f.advance(259_999)), 0)
    assert_true(whole_mark(f.s, op).value() == standing)
    assert_equal(len(f.advance(260_000)), 0)
    assert_equal(len(f.advance(400_000)), 0)
    assert_true(whole_mark(f.s, op).value() == standing)
    assert_equal(len(whole_barred(f.s, op, t(400_000))), 0)


def _requeued(keep: Bool) raises -> _Requeued:
    """Worker `a` busy and `b` quiet; a whole-machine request granted `b` at
    zero, then at 40 s `b` cordoned and the grant committed and undone (its run
    never started, as when the prepare fails), keeping the queue time if `keep`.
    `drain_after` is set to 30 s and is not read. The farm after a round at 40 s,
    and the request."""
    var f = busy(cfg(30_000, 2))
    f.worker("b")
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var grants = f.grants()
    assert_true(placed_is(grants, op, "b"))
    assert_equal(len(f.advance(40_000)), 0)
    _ = f.feed(Event.Cordon(w("b")))
    _ = f.feed(Event.Committed(ControlRecord.Lease(grants[0].copy())))
    var lease = grants[0].lease
    var back: Optional[OperationId]
    if keep:
        back = unplace_keeping_queued_at(f.s, lease)
    else:
        back = unplace(f.s, lease)
    assert_true(back.value() == op)
    assert_equal(len(f.grants()), 0)
    return _Requeued(f^, op)


def test_a_requeue_keeps_queued_at() raises:
    for round in range(2):
        var keep = round == 0
        var age = secs(40) if keep else secs(0)
        var r = _requeued(keep)
        var mark = whole_mark(r.f.s, r.op).value().copy()
        assert_true(mark.worker == w("a"))
        assert_true(mark.made == t(40_000))
        var state = whole_state(r.f.s, r.op)
        assert_true(state.value().is_holding())
        assert_true(state.value().worker.value() == w("a"))
        var queue = queue_snapshot(r.f.s)
        assert_equal(queue.depth, 1)
        if keep:
            assert_equal(queue.oldest_age.value(), age)
        else:
            assert_equal(queue.oldest_age.value(), UInt64(0))


def test_a_hard_bar_is_never_offered() raises:
    var f = farm(cfg(0, 2))
    f.worker("a")
    var first = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    bar_whole(f.s, first, w("a"), Bar.Until(t(50_000)))
    assert_equal(len(f.grants()), 0)
    assert_false(Bool(whole_mark(f.s, first)))
    assert_equal(bars_text(whole_barred(f.s, first, t(0))), "a:Until(50000)")
    var state = whole_state(f.s, first).value().copy()
    assert_true(state.is_barred())
    assert_equal(times_text(state.workers), "a:50000")
    var other = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var grants = f.grants()
    assert_true(placed_is(grants, other, "a"))
    assert_equal(len(f.advance(10_000)), 0)
    f.start(grants[0])
    f.finish(grants[0])
    assert_equal(len(f.grants()), 0)
    assert_equal(len(f.advance(49_999)), 0)
    grants = f.advance(50_000)
    assert_true(placed_is(grants, first, "a"))
    var last = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    bar_whole(f.s, last, w("a"), Bar.ForLife)
    f.start(grants[0])
    f.finish(grants[0])
    assert_equal(len(f.grants()), 0)
    assert_equal(len(f.advance(1_000_000)), 0)
    assert_equal(bars_text(whole_barred(f.s, last, t(1_000_000))), "a:ForLife")
    var forever = whole_state(f.s, last).value().copy()
    assert_true(forever.is_barred())
    assert_equal(times_text(forever.workers), "a:" + String(UInt64.MAX))


def test_a_bar_on_the_marked_worker_drops_the_mark() raises:
    var f = busy(cfg(0, 2))
    var op = ask(f)
    var mark = whole_mark(f.s, op).value().copy()
    assert_true(mark.worker == w("a"))
    bar_whole(f.s, op, w("a"), Bar.Until(t(0)))
    assert_true(whole_mark(f.s, op).value() == mark)
    bar_whole(f.s, op, w("b"), Bar.ForLife)
    assert_true(whole_mark(f.s, op).value() == mark)
    bar_whole(f.s, op, w("a"), Bar.Until(t(30_000)))
    assert_false(Bool(whole_mark(f.s, op)))
    assert_equal(bars_text(whole_barred(f.s, op, t(0))), "a:Until(30000) b:ForLife")
    assert_equal(len(f.advance(29_999)), 0)
    assert_false(Bool(whole_mark(f.s, op)))
    assert_equal(len(f.advance(30_000)), 0)
    var again = whole_mark(f.s, op).value().copy()
    assert_true(again.worker == w("a"))
    assert_true(again.made == t(30_000))


def test_cancel_whole_ends_a_leased_and_a_running_operation() raises:
    var f = busy(cfg(0, 2))
    var marked = ask(f)
    var marked_by = waiter(f)
    var waiters = List[WaiterId]()
    waiters.append(marked_by)
    assert_true(
        cancel_whole(f.s, marked) == Cancelled.Queued(waiters^, Optional[WorkerId](w("a")))
    )
    assert_false(Bool(whole_mark(f.s, marked)))
    assert_false(Bool(op_state(f.s, marked)))
    assert_false(Bool(whole_room(f.s, w("a")).marked_for))
    f.next_n += 1
    f.submit(request(f.next_n, LeaseKind.Action))
    var action = f.grants()
    assert_true(placed(action)[0].worker == w("a"))
    f.start(action[0])

    f.worker("b")
    var leased = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var leased_by = waiter(f)
    var grants = f.grants()
    assert_true(placed_is(grants, leased, "b"))
    _ = f.feed(Event.Committed(ControlRecord.Lease(grants[0].copy())))
    assert_true(whole_holder(f.s, w("b")).value() == leased)
    var leased_waiters = List[WaiterId]()
    leased_waiters.append(leased_by)
    assert_true(
        cancel_whole(f.s, leased) == Cancelled.Held(grants[0].lease, w("b"), leased_waiters^)
    )
    assert_false(Bool(whole_holder(f.s, w("b"))))
    assert_true(whole_room(f.s, w("b")).quiet)

    var running = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var running_by = waiter(f)
    grants = f.grants()
    assert_true(placed_is(grants, running, "b"))
    f.start(grants[0])
    assert_true(whole_marked_worker(f.s, running).value() == w("b"))
    var running_waiters = List[WaiterId]()
    running_waiters.append(running_by)
    assert_true(
        cancel_whole(f.s, running) == Cancelled.Held(grants[0].lease, w("b"), running_waiters^)
    )
    assert_true(whole_room(f.s, w("b")).quiet)
    var late = f.feed(Event.Report(running, grants[0].lease, Outcome.Completed(done_ref())))
    assert_equal(len(late), 0)

    f.finish(action[0])
    var done = action[0].operation
    var finished = op_state(f.s, done).value().copy()
    assert_true(finished.is_done())
    assert_true(cancel_whole(f.s, done) == Cancelled.Nothing())
    assert_true(op_state(f.s, done).value() == finished)

    var before = snapshot(f)
    assert_true(cancel_whole(f.s, leased) == Cancelled.Nothing())
    assert_equal(snapshot(f), before)


def test_whole_marked_worker_holder_and_room_read_the_last_round() raises:
    var f = farm(cfg(0, 2))
    f.worker("a")
    var action = f.lease_on("a", secs(MAX_WALL))
    f.worker("c")
    _ = f.lease_on("c", secs(2 * MAX_WALL))
    var op = ask(f)
    var barred = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    bar_whole(f.s, barred, w("c"), Bar.ForLife)
    f.worker("q")
    ordinary_worker(f, "n")
    f.worker("k")
    _ = f.feed(Event.Cordon(w("k")))
    var before = snapshot(f)

    var room_a = whole_room(f.s, w("a"))
    var expected_a = Room()
    expected_a.marked_for = Optional[OperationId](op)
    assert_true(room_a == expected_a)
    var state = whole_state(f.s, op)
    assert_true(state.value().is_holding())
    assert_true(state.value().worker.value() == w("a"))
    var expected_c = Room()
    expected_c.barred_for.append(barred)
    assert_true(whole_room(f.s, w("c")) == expected_c)
    var expected_q = Room()
    expected_q.quiet = True
    assert_true(whole_room(f.s, w("q")) == expected_q)
    assert_true(whole_room(f.s, w("n")) == Room())
    assert_true(whole_room(f.s, w("k")) == Room())
    assert_true(whole_room(f.s, w("z")) == Room())
    assert_true(whole_marked_worker(f.s, op).value() == w("a"))
    assert_false(Bool(whole_marked_worker(f.s, barred)))
    assert_false(Bool(whole_marked_worker(f.s, action.operation)))
    assert_false(Bool(whole_marked_worker(f.s, OperationId(999))))
    assert_false(Bool(whole_holder(f.s, w("a"))))
    assert_equal(snapshot(f), before)


def test_the_mark_keeps_the_tail_it_was_chosen_on() raises:
    var s = Scheduler(1)
    with_load_config(s, booked())
    with_whole_node(s, WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4))))
    with_backfill(s, Backfill.enforced(DAY))
    var f = Farm(s^)
    f.worker("a")
    var lease = f.lease_on("a", secs(600))
    var whole = f.whole()
    var mark = whole_mark(f.s, whole).value().copy()
    assert_true(mark.worker == w("a"))
    assert_true(mark.tail_end.value() == t(600_000))
    set_max_wall(f.s, lease.operation, secs(3_600))
    f.at(10_000)
    f.beat()
    assert_false(Bool(job(f, secs(1_000))))
    assert_true(job(f, secs(300)).value() == w("a"))
    assert_true(whole_mark(f.s, whole).value() == mark)

    f.at(20_000)
    f.beat()
    var state = restored(
        whole,
        Optional[RestoredMark](
            RestoredMark(w("a"), mark.made, mark.deadline, Optional[FarmTime](t(400_000)))
        ),
    )
    restore_whole(f.s, state^)
    assert_false(Bool(job(f, secs(350))))
    assert_true(job(f, secs(300)).value() == w("a"))
    assert_true(whole_mark(f.s, whole).value().tail_end.value() == t(400_000))


def _refused(mut f: Farm, var state: RestoredWhole, error: WholeError, text: String) raises:
    var before = snapshot(f)
    var caught = False
    try:
        restore_whole(f.s, state^)
    except e:
        caught = True
        assert_true(e == error)
        assert_equal(String(e), text)
    assert_true(caught)
    assert_equal(snapshot(f), before)


def test_restore_refuses_what_it_cannot_hold() raises:
    var off_scheduler = Scheduler(1)
    with_load_config(off_scheduler, booked())
    var off = Farm(off_scheduler^)
    off.worker("a")
    var op = off.submit_whole(Optional[UInt64]())
    var before = snapshot(off)
    var refused = False
    try:
        restore_whole(off.s, restored(op, Optional[RestoredMark]()))
    except e:
        refused = True
        assert_true(e == WholeError.Off())
    assert_true(refused)
    refused = False
    try:
        bar_whole(off.s, op, w("a"), Bar.ForLife)
    except e:
        refused = True
        assert_true(e == WholeError.Off())
    assert_true(refused)
    assert_equal(snapshot(off), before)
    assert_equal(String(WholeError.Off()), "whole-node settings are off")

    # `b` holds a whole-machine lease, `op1` marks `a`, `op2` is queued with no
    # mark.
    var f = farm(cfg(0, 2))
    f.worker("a")
    var action = f.lease_on("a", secs(MAX_WALL)).operation
    f.worker("c")
    _ = f.lease_on("c", secs(2 * MAX_WALL))
    f.worker("b")
    var leased = f.submit_whole(Optional[UInt64](secs(3 * MAX_WALL)))
    assert_true(placed_is(f.grants(), leased, "b"))
    var op1 = ask(f)
    assert_true(whole_mark(f.s, op1).value().worker == w("a"))
    var op2 = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))

    var unknown = OperationId(999)
    _refused(
        f,
        restored(unknown, Optional[RestoredMark]()),
        WholeError.UnknownOperation(unknown),
        "op-999 is not an operation this scheduler holds",
    )
    _refused(
        f,
        restored(action, Optional[RestoredMark]()),
        WholeError.NotWholeMachine(action),
        String(action) + " is not a whole-machine request",
    )
    _refused(
        f,
        restored(leased, Optional[RestoredMark](mark_on("b"))),
        WholeError.NotQueued(leased),
        String(leased) + " is not queued, so it holds no mark",
    )
    _refused(
        f,
        restored(op2, Optional[RestoredMark](mark_on("z"))),
        WholeError.UnknownWorker(op2, w("z")),
        String(op2) + " cannot mark z: the worker is not registered",
    )
    _refused(
        f,
        restored(op2, Optional[RestoredMark](mark_on("a"))),
        WholeError.Marked(op2, w("a"), op1),
        String(op2) + " cannot mark a: " + String(op1) + " marks it",
    )
    var barred_c = restored(op2, Optional[RestoredMark](mark_on("c")))
    barred_c.bars.insert(w("c"), Bar.ForLife)
    _refused(
        f,
        barred_c^,
        WholeError.Barred(op2, w("c")),
        String(op2) + " cannot mark c: the worker is barred to it",
    )
    before = snapshot(f)
    refused = False
    try:
        bar_whole(f.s, unknown, w("a"), Bar.ForLife)
    except e:
        refused = True
        assert_true(e == WholeError.UnknownOperation(unknown))
    assert_true(refused)
    assert_equal(snapshot(f), before)

    # Taken: its own mark again, a leased operation with no mark, and a mark on a
    # worker whose bar has ended while another operation marks another worker.
    restore_whole(f.s, restored(op1, Optional[RestoredMark](mark_on("a"))))
    assert_true(whole_marked_worker(f.s, op1).value() == w("a"))
    restore_whole(f.s, restored(leased, Optional[RestoredMark]()))
    assert_false(Bool(whole_mark(f.s, leased)))
    var ended = restored(op2, Optional[RestoredMark](mark_on("c")))
    ended.bars.insert(w("c"), Bar.Until(t(0)))
    restore_whole(f.s, ended^)
    assert_true(whole_marked_worker(f.s, op2).value() == w("c"))


def main() raises:
    test_restore_whole_keeps_queued_at_and_the_mark()
    test_a_requeue_keeps_queued_at()
    test_a_hard_bar_is_never_offered()
    test_a_bar_on_the_marked_worker_drops_the_mark()
    test_cancel_whole_ends_a_leased_and_a_running_operation()
    test_whole_marked_worker_holder_and_room_read_the_last_round()
    test_the_mark_keeps_the_tail_it_was_chosen_on()
    test_restore_refuses_what_it_cannot_hold()
    print("test_whole_node_api: PASS")
