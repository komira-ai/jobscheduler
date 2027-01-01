# =============================================================================
# test_whole_node_cancel.mojo: cancel and the whole-node reads at their edges
# (`cancel_whole`, `whole_holder`, `whole_marked_worker`, `whole_room`): a cancel
# before the grant is committed and the records that come after it, a recovered
# lease cancelled before its worker registers, joined callers and an action's
# booking, an unmarked request and finished operations; and the reads across the
# lease grace, a bar's end, a phase change, a hold set outside, and with and
# without whole-node settings. Every time is farm time fed to the scheduler;
# nothing waits.
#
# The port of crates/js-sched/tests/whole_node_cancel.rs: the tests
# `a_cancel_before_the_grant_is_committed_survives_the_late_records`,
# `a_recovered_lease_cancelled_before_its_worker_registers_is_not_booked`,
# `a_cancel_returns_every_caller_and_clears_what_the_operation_held`,
# `an_unmarked_request_is_cancelled_and_a_failed_or_refused_one_is_left`,
# `the_reads_follow_the_clock_and_the_phase_between_rounds`,
# `the_holder_and_the_worker_reads_agree_in_every_state` and
# `the_room_does_not_read_a_hold_set_outside`.
#
# Differences from the Rust tests: the rigs are `js_sched.testing_whole`;
# `snapshot` is the text of the fields a whole-node call could change; a
# `Cancelled` compares with `==`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import Event, Request
from js_sched.ordered import OrderedMap
from js_sched.scheduler.cancel import Cancelled, cancel_whole
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.gate_ops import reserve_outside
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.scheduler.view import booked, leases_on, next_operation
from js_sched.scheduler.view import state as op_state
from js_sched.scheduler.whole_api import whole_mark
from js_sched.scheduler.whole_restore import RestoredMark, bar_whole, restore_whole, whole_barred
from js_sched.scheduler.whole_room import Room, whole_holder, whole_marked_worker, whole_room
from js_sched.testing_whole import (
    Farm,
    MAX_WALL,
    Running,
    ask,
    booked as booked_rule,
    busy,
    cfg,
    done_ref,
    farm,
    placed,
    restored,
    request,
    secs,
    snapshot,
    t,
    w,
    waiter,
)
from js_sched.whole.bar import Bar
from js_types.sched.usage import LeaseCost, NodeLoad
from js_types.sched import (
    ControlRecord,
    FarmTime,
    Failure,
    LeaseId,
    LeaseKind,
    NodePhase,
    OperationId,
    Outcome,
    WaiterId,
    WorkerId,
)


def _completed() -> Outcome:
    """A completed outcome, as a worker reports it."""
    return Outcome.Completed(done_ref())


def _waiters(a: WaiterId) -> List[WaiterId]:
    var out = List[WaiterId]()
    out.append(a)
    return out^


def _empty_room() -> Room:
    return Room()


def test_a_cancel_before_the_grant_is_committed_survives_the_late_records() raises:
    var f = farm(cfg(0, 2))
    f.worker("b")
    var empty = booked(f.s, w("b"))
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var by = waiter(f)
    var grants = f.grants()
    assert_equal(len(placed(grants)), 1)
    assert_true(placed(grants)[0].operation == op and placed(grants)[0].worker == w("b"))
    var lease = grants[0].lease
    assert_true(cancel_whole(f.s, op) == Cancelled.Held(lease, w("b"), _waiters(by)))
    var commit = f.feed(Event.Committed(ControlRecord.Lease(grants[0].copy())))
    assert_equal(len(commit), 0)
    var started = f.feed(Event.Started(op, lease))
    assert_equal(len(started), 0)
    var report = f.feed(Event.Report(op, lease, _completed()))
    assert_equal(len(report), 0)
    assert_false(Bool(op_state(f.s, op)))
    assert_true(booked(f.s, w("b")).value() == empty.value())
    var next = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var again = placed(f.grants())
    assert_equal(len(again), 1)
    assert_true(again[0].operation == next and again[0].worker == w("b"))


def _recovered_on_x(n: UInt8, kind: LeaseKind, seq: UInt64) -> Recovered:
    return Recovered(
        OperationId(UInt64(Int(n))),
        request(n, kind),
        WaiterId(UInt64(Int(n))),
        Optional[RecoveredLease](RecoveredLease(LeaseId.new(1, seq), w("x"), Optional[LeaseCost]())),
        0,
        Optional[Fate](),
    )


def test_a_recovered_lease_cancelled_before_its_worker_registers_is_not_booked() raises:
    var s = Scheduler(2)
    with_load_config(s, booked_rule())
    with_whole_node(s, cfg(0, 2))
    var ops = List[Recovered]()
    ops.append(_recovered_on_x(3, LeaseKind.WholeMachine, 5))
    ops.append(_recovered_on_x(4, LeaseKind.Action, 6))
    recover(s, 2, OperationId(10), 0, ops^)
    var f = Farm(s^)
    assert_true(
        cancel_whole(f.s, OperationId(3))
        == Cancelled.Held(LeaseId.new(1, 5), w("x"), _waiters(WaiterId(3)))
    )
    f.worker("x")
    f.running.append(Running(w("x"), LeaseId.new(1, 6)))
    f.beat()
    var on = leases_on(f.s, w("x"))
    assert_equal(len(on), 1)
    assert_true(on[0] == LeaseId.new(1, 6))
    assert_false(Bool(whole_holder(f.s, w("x"))))
    assert_false(Bool(op_state(f.s, OperationId(3))))
    assert_true(Bool(op_state(f.s, OperationId(4))))


def test_a_cancel_returns_every_caller_and_clears_what_the_operation_held() raises:
    var s = Scheduler(1)
    with_load_config(s, booked_rule())
    var f = Farm(s^)
    f.worker("a")
    var empty = booked(f.s, w("a"))
    var op = next_operation(f.s)
    f.next_n = 1
    f.submit(request(1, LeaseKind.Action))
    f.next_n = 2
    f.submit(request(1, LeaseKind.Action))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == op and grants[0].worker == w("a"))
    f.start(grants[0])
    var both = List[WaiterId]()
    both.append(WaiterId(1))
    both.append(WaiterId(2))
    assert_true(cancel_whole(f.s, op) == Cancelled.Held(grants[0].lease, w("a"), both^))
    assert_true(booked(f.s, w("a")).value() == empty.value())
    assert_equal(len(leases_on(f.s, w("a"))), 0)
    var again = next_operation(f.s)
    assert_false(again == op)
    f.next_n = 3
    f.submit(request(1, LeaseKind.Action))
    var next = placed(f.grants())
    assert_equal(len(next), 1)
    assert_true(next[0].operation == again and next[0].worker == w("a"))

    var g = busy(cfg(0, 2))
    var held = ask(g)
    var state = restored(held, Optional[RestoredMark]())
    state.bars.insert(w("c"), Bar.ForLife)
    restore_whole(g.s, state^)
    var cancelled = cancel_whole(g.s, held)
    assert_true(cancelled.is_queued())
    assert_equal(len(whole_barred(g.s, held, t(0))), 0)


def test_an_unmarked_request_is_cancelled_and_a_failed_or_refused_one_is_left() raises:
    var f = busy(cfg(0, 2))
    var unmarked = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    bar_whole(f.s, unmarked, w("a"), Bar.ForLife)
    assert_equal(len(f.grants()), 0)
    assert_false(Bool(whole_mark(f.s, unmarked)))
    var by = waiter(f)
    assert_true(
        cancel_whole(f.s, unmarked) == Cancelled.Queued(_waiters(by), Optional[WorkerId]())
    )
    assert_true(cancel_whole(f.s, unmarked) == Cancelled.Nothing())

    f.worker("b")
    f.next_n += 1
    var failing = next_operation(f.s)
    f.submit(request(f.next_n, LeaseKind.Action))
    var grants = f.grants()
    assert_true(placed(grants)[0].operation == failing)
    f.start(grants[0])
    var proposed = f.feed(Event.Report(failing, grants[0].lease, Outcome.Failed(Failure.Invalid())))
    assert_equal(len(proposed), 1)
    assert_true(proposed[0].is_commit())
    _ = f.feed(Event.Committed(proposed[0].record.value().copy()))
    assert_true(op_state(f.s, failing).value().is_done())
    var before = snapshot(f)
    assert_true(cancel_whole(f.s, failing) == Cancelled.Nothing())
    assert_equal(snapshot(f), before)

    f.next_n += 1
    var refused = next_operation(f.s)
    var probe = request(f.next_n, LeaseKind.Action)
    probe.pin = Optional[WorkerId](w("z"))
    f.submit(probe^)
    var refusal = Optional[ControlRecord]()
    for e in f.feed(Event.Tick()):
        if e.is_commit() and e.record.value().is_refusal() and not refusal:
            refusal = Optional[ControlRecord](e.record.value().copy())
    assert_true(Bool(refusal))
    _ = f.feed(Event.Committed(refusal.value().copy()))
    assert_true(op_state(f.s, refused).value().is_done())
    before = snapshot(f)
    assert_true(cancel_whole(f.s, refused) == Cancelled.Nothing())
    assert_equal(snapshot(f), before)


def _heard(mut f: Farm, worker: String, ms: UInt64):
    """Feeds a heartbeat of `worker` at `ms`: the scheduler's time moves on, and
    no round runs."""
    f.at(ms)
    _ = f.feed(Event.Heartbeat(w(worker), List[LeaseId](), Optional[NodeLoad]()))


def test_the_reads_follow_the_clock_and_the_phase_between_rounds() raises:
    var f = farm(cfg(0, 2))
    f.worker("q")
    f.worker("r")
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    bar_whole(f.s, op, w("q"), Bar.Until(t(30_000)))
    _heard(f, "r", 29_999)
    var before = snapshot(f)
    var barred = Room()
    barred.quiet = True
    barred.barred_for.append(op)
    assert_true(whole_room(f.s, w("q")) == barred)
    assert_equal(snapshot(f), before)
    _heard(f, "r", 30_000)
    assert_equal(len(whole_barred(f.s, op, t(30_000))), 0)
    var quiet = Room()
    quiet.quiet = True
    assert_true(whole_room(f.s, w("q")) == quiet)
    _heard(f, "r", 59_999)
    assert_true(whole_room(f.s, w("q")) == quiet)
    _heard(f, "r", 60_000)
    assert_true(whole_room(f.s, w("q")) == Room())
    assert_true(whole_room(f.s, w("r")) == quiet)
    _ = f.feed(Event.Phase(w("r"), NodePhase.Draining()))
    before = snapshot(f)
    assert_true(whole_room(f.s, w("r")) == Room())
    assert_equal(snapshot(f), before)


def test_the_holder_and_the_worker_reads_agree_in_every_state() raises:
    var f = farm(cfg(0, 2))
    f.worker("a")
    var lease = f.lease(secs(MAX_WALL))
    f.worker("b")
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var grants = f.grants()
    assert_true(placed(grants)[0].operation == op and placed(grants)[0].worker == w("b"))
    assert_equal(len(grants), 1)
    assert_true(whole_holder(f.s, w("b")).value() == op)
    assert_true(whole_marked_worker(f.s, op).value() == w("b"))
    # `a` and `b` have the same tail (600 s) and one lease each: `a` is first by name.
    var marked = ask(f)
    assert_true(whole_marked_worker(f.s, marked).value() == w("a"))
    f.start(grants[0])
    assert_true(whole_holder(f.s, w("b")).value() == op)
    assert_true(whole_marked_worker(f.s, op).value() == w("b"))
    f.finish(lease)
    var emptied = Room()
    emptied.quiet = True
    emptied.marked_for = Optional[OperationId](marked)
    assert_true(whole_room(f.s, w("a")) == emptied)
    assert_true(whole_marked_worker(f.s, marked).value() == w("a"))
    assert_false(Bool(whole_holder(f.s, w("a"))))

    var s = Scheduler(1)
    with_load_config(s, booked_rule())
    var g = Farm(s^)
    g.worker("a")
    var whole = g.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    var only = placed(g.grants())
    assert_equal(len(only), 1)
    assert_true(only[0].operation == whole and only[0].worker == w("a"))
    assert_true(whole_holder(g.s, w("a")).value() == whole)
    assert_true(whole_marked_worker(g.s, whole).value() == w("a"))
    assert_true(whole_room(g.s, w("a")) == Room())
    g.worker("o")
    g.next_n += 1
    var owner = next_operation(g.s)
    var owning = request(g.next_n, LeaseKind.Action)
    owning.whole_worker = True
    g.submit(owning^)
    var owned = placed(g.grants())
    assert_equal(len(owned), 1)
    assert_true(owned[0].operation == owner and owned[0].worker == w("o"))
    assert_false(Bool(whole_holder(g.s, w("o"))))
    assert_false(Bool(whole_marked_worker(g.s, owner)))


def test_the_room_does_not_read_a_hold_set_outside() raises:
    var f = farm(cfg(0, 2))
    f.worker("q")
    reserve_outside(f.s, w("q"), Optional[FarmTime]())
    var quiet = Room()
    quiet.quiet = True
    assert_true(whole_room(f.s, w("q")) == quiet)
    var op = f.submit_whole(Optional[UInt64](secs(MAX_WALL)))
    assert_equal(len(f.grants()), 0)
    assert_true(whole_room(f.s, w("q")) == quiet)
    assert_false(Bool(whole_mark(f.s, op)))


def test_cancelled_values_differ_by_kind_callers_and_lease() raises:
    var one = _waiters(WaiterId(1))
    var two = _waiters(WaiterId(2))
    var both = _waiters(WaiterId(1))
    both.append(WaiterId(2))
    var lease = LeaseId.new(1, 5)
    assert_true(Cancelled.Nothing() == Cancelled.Nothing())
    assert_true(Cancelled.Nothing() != Cancelled.Queued(one.copy(), Optional[WorkerId]()))
    assert_true(Cancelled.Held(lease, w("x"), one.copy()) == Cancelled.Held(lease, w("x"), one.copy()))
    assert_true(Cancelled.Held(lease, w("x"), one.copy()) != Cancelled.Held(lease, w("x"), two.copy()))
    assert_true(Cancelled.Held(lease, w("x"), one.copy()) != Cancelled.Held(lease, w("x"), both.copy()))
    assert_true(Cancelled.Held(lease, w("x"), one.copy()) != Cancelled.Held(lease, w("y"), one.copy()))


def main() raises:
    test_cancelled_values_differ_by_kind_callers_and_lease()
    test_a_cancel_before_the_grant_is_committed_survives_the_late_records()
    test_a_recovered_lease_cancelled_before_its_worker_registers_is_not_booked()
    test_a_cancel_returns_every_caller_and_clears_what_the_operation_held()
    test_an_unmarked_request_is_cancelled_and_a_failed_or_refused_one_is_left()
    test_the_reads_follow_the_clock_and_the_phase_between_rounds()
    test_the_holder_and_the_worker_reads_agree_in_every_state()
    test_the_room_does_not_read_a_hold_set_outside()
    print("test_whole_node_cancel: PASS")
