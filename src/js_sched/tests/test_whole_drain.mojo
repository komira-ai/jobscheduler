# =============================================================================
# test_whole_drain.mojo: the drain state of the whole-node requests: marks,
# bars, waits and whole holders, and the mark a request takes or keeps.
#
# The ported tests of crates/js-sched/src/scheduler/whole.rs that need no
# scheduler, in its order: `a_turn_past_the_deadline_keeps_the_mark_and_bars_
# nothing`, `forget_drops_the_mark_the_backoff_and_the_wait`. Its other two
# tests (the ends of a lease placed this round, and of one taken up after a
# restart) drive the scheduler and come with it, in a later step; so do the
# integration tests of crates/js-sched/tests/ that reach these types through
# the scheduler. Then tests of what those leave unrun: the bars read at a
# time (ended ones dropped, when each ends, hard and soft apart, by worker),
# the workers to avoid, the mark made, moved or kept, its deadline and its
# saturation, the bars put back, and the equality of a wait and a mark.
#
# Catches: a turn past the mark's deadline dropping the mark or barring its
# worker; `forget` leaving a mark, a bar, a wait or a holder behind, or
# forgetting another operation's; an ended bar read as holding; a bar for
# life read as ending; a back-off read as a hard bar; a bar on one operation
# barring another; a mark kept on its worker that takes a new deadline or tail
# end; a mark that moves and resets its age; a deadline that ignores
# `drain_deadline_ms`, reads the wall time as milliseconds, or wraps past the
# end of time; restored bars merged into the old ones rather than replacing
# them; two waits or two marks taken for equal when a field differs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import Bar, WholeMark, WholeWait
from js_sched.whole import Drain, WorkerBars
from js_types.sched import FarmTime, OperationId, WorkerId
from js_whole import WholeNodeConfig
from js_whole.caps import Blocked

# A millisecond, in nanoseconds.
comptime MS: UInt64 = 1_000_000


def _t(ms: UInt64) -> FarmTime:
    return FarmTime.from_millis(ms)


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _op(n: UInt64) -> OperationId:
    return OperationId(n)


def _mark(worker: String, made: UInt64, deadline: UInt64, tail: Optional[FarmTime]) -> WholeMark:
    return WholeMark(worker=_w(worker), made=_t(made), deadline=_t(deadline), tail_end=tail)


def _names(items: List[WorkerId]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += " "
        out += items[i].as_str()
    return out^


def _ops(items: List[OperationId]) -> String:
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += " "
        out += String(items[i])
    return out^


def test_a_turn_past_the_deadline_keeps_the_mark_and_bars_nothing() raises:
    """(ported) The mark comes back whole, and the request is barred from
    nothing."""
    var op = _op(1)
    var mark = _mark("a", 0, 10, Optional[FarmTime](_t(50)))
    var drain = Drain()
    drain.marks.insert(op, mark.copy())
    var turn = drain.turn(op, _t(1_000))
    assert_true(turn.kept.value() == mark)
    assert_equal(len(turn.barred), 0)
    assert_equal(len(drain.bars_at(op, _t(0))), 0)
    # The turn reads the bars and adds no entry for them.
    assert_equal(len(drain._bars), 0)
    assert_false(drain.marks.contains(op))


def test_forget_drops_the_mark_the_backoff_and_the_wait() raises:
    """(ported) Each map holds an entry for the operation (a mark, a back-off
    and a wait), and none does after it, while another operation's mark
    stays. A holder named for it goes too, and another's stays."""
    var op = _op(1)
    var other = _op(2)
    var mark = _mark("a", 0, 10, Optional[FarmTime]())
    var drain = Drain()
    drain.marks.insert(op, mark.copy())
    drain.marks.insert(other, mark.copy())
    drain.bar(op, _w("b"), Bar.Backoff(_t(100)), _t(0))
    drain.waits.insert(op, WholeWait.LastCapable())
    drain.holders.append(op)
    drain.holders.append(other)
    assert_equal(len(drain.bars_at(op, _t(0))), 1)
    drain.forget(op)
    assert_false(drain.marks.contains(op))
    assert_equal(len(drain.bars_at(op, _t(0))), 0)
    assert_false(drain._bars.contains(op))
    assert_equal(len(drain.barred_operations(_w("b"), _t(0))), 0)
    assert_false(drain.waits.contains(op))
    assert_true(drain.marks.contains(other))
    assert_equal(_ops(drain.holders), "op-2")


def test_the_bars_read_at_a_time_are_those_that_hold() raises:
    """Of a request's bars, those that have ended are not read; each that
    holds reads with its end (the end of time for a bar for life), the hard
    ones apart from the back-offs, by worker in order; a worker reads the
    operations it is barred to now; an operation with no bar reads none."""
    var op = _op(1)
    var other = _op(2)
    var drain = Drain()
    drain.bar(op, _w("c"), Bar.Until(_t(20)), _t(0))
    drain.bar(op, _w("a"), Bar.Backoff(_t(30)), _t(0))
    drain.bar(op, _w("b"), Bar.ForLife, _t(0))
    drain.bar(op, _w("d"), Bar.Until(_t(5)), _t(0))
    drain.bar(other, _w("a"), Bar.Until(_t(50)), _t(0))
    assert_equal(_names(drain.barred(op, _t(10))), "a b c")
    assert_equal(_names(drain.barred(op, _t(4))), "a b c d")
    var until = drain.barred_until(op, _t(10))
    assert_equal(len(until), 3)
    assert_true(until.get(_w("a")).value() == _t(30))
    assert_true(until.get(_w("b")).value() == _t(UInt64.MAX))
    assert_true(until.get(_w("c")).value() == _t(20))
    var off = drain.kept_off(op, _t(10))
    assert_equal(_names(off.hard), "b c")
    assert_equal(_names(off.soft), "a")
    var later = drain.kept_off(op, _t(30))
    assert_equal(_names(later.hard), "b")
    assert_equal(len(later.soft), 0)
    assert_equal(_ops(drain.barred_operations(_w("a"), _t(10))), "op-1 op-2")
    assert_equal(_ops(drain.barred_operations(_w("a"), _t(30))), "op-2")
    assert_equal(_ops(drain.barred_operations(_w("z"), _t(0))), "")
    assert_equal(len(drain.barred(_op(9), _t(0))), 0)
    assert_equal(len(drain.barred_until(_op(9), _t(0))), 0)
    # A second bar on a worker keeps the stronger, for that operation alone.
    drain.bar(op, _w("a"), Bar.Until(_t(40)), _t(10))
    assert_true(drain.bars_at(op, _t(10)).get(_w("a")).value() == Bar.Until(_t(40)))
    drain.bar(op, _w("a"), Bar.Backoff(_t(90)), _t(10))
    assert_true(drain.bars_at(op, _t(10)).get(_w("a")).value() == Bar.Until(_t(40)))
    assert_true(drain.bars_at(other, _t(10)).get(_w("a")).value() == Bar.Until(_t(50)))


def test_restored_bars_replace_the_operations_own() raises:
    """Bars put back for an operation replace those it had, whatever their
    strength; another operation's stay."""
    var op = _op(1)
    var drain = Drain()
    drain.bar(op, _w("a"), Bar.ForLife, _t(0))
    drain.bar(_op(2), _w("a"), Bar.ForLife, _t(0))
    var bars = WorkerBars()
    bars.insert(_w("b"), Bar.Backoff(_t(10)))
    drain.restore(op, bars^)
    assert_equal(_names(drain.barred(op, _t(0))), "b")
    assert_equal(_names(drain.barred(_op(2), _t(0))), "a")


def test_the_workers_to_avoid_are_the_avoided_and_the_barred() raises:
    var avoid = List[WorkerId]()
    avoid.append(_w("a"))
    avoid.append(_w("c"))
    var barred = List[WorkerId]()
    barred.append(_w("b"))
    barred.append(_w("c"))
    assert_equal(_names(Drain.avoiding(avoid, barred)), "a b c")
    assert_equal(_names(Drain.avoiding(avoid, List[WorkerId]())), "a c")


def test_a_mark_is_kept_on_its_worker_and_moves_keeping_its_age() raises:
    """The mark kept on the same worker comes back as it was, whatever the
    tail now; one that moves keeps when it was made and takes the new
    worker's tail end and a deadline counted from now; a new mark is made
    now. The deadline is `drain_deadline_ms` when set, else the wall time."""
    var cfg = WholeNodeConfig.dedicated(Optional[UInt64]())
    var wall = Optional[UInt64](100_000 * MS + 999_999)
    var kept = _mark("a", 5, 70, Optional[FarmTime](_t(60)))
    var same = Drain.mark(
        _w("a"), Optional[UInt64](40), Optional[WholeMark](kept.copy()), _t(50), cfg, wall
    )
    assert_true(same == kept)
    var moved = Drain.mark(
        _w("b"), Optional[UInt64](80), Optional[WholeMark](kept.copy()), _t(50), cfg, wall
    )
    assert_true(moved == _mark("b", 5, 100_050, Optional[FarmTime](_t(80))))
    var new = Drain.mark(_w("b"), Optional[UInt64](), Optional[WholeMark](), _t(50), cfg, wall)
    assert_true(new == _mark("b", 50, 100_050, Optional[FarmTime]()))
    cfg.drain_deadline_ms = Optional[UInt64](7)
    var short = Drain.mark(_w("b"), Optional[UInt64](), Optional[WholeMark](), _t(50), cfg, wall)
    assert_true(short.deadline == _t(57))


def test_a_deadline_with_no_wall_time_is_the_end_of_time() raises:
    """With no wall time and no `drain_deadline_ms` the worker is expected to
    be drained at the end of time; a deadline past it saturates there."""
    var cfg = WholeNodeConfig.mixed(1)
    var none = Optional[UInt64]()
    var mark = Drain.mark(_w("a"), none, Optional[WholeMark](), _t(50), cfg, none)
    assert_true(mark.deadline == _t(UInt64.MAX))
    var late = Drain.mark(
        _w("a"), none, Optional[WholeMark](), _t(UInt64.MAX - 10), cfg, Optional[UInt64](11 * MS)
    )
    assert_true(late.deadline == _t(UInt64.MAX))
    var edge = Drain.mark(
        _w("a"), none, Optional[WholeMark](), _t(UInt64.MAX - 10), cfg, Optional[UInt64](10 * MS)
    )
    assert_true(edge.deadline == _t(UInt64.MAX))
    var short = Drain.mark(
        _w("a"), none, Optional[WholeMark](), _t(UInt64.MAX - 10), cfg, Optional[UInt64](9 * MS)
    )
    assert_true(short.deadline == _t(UInt64.MAX - 1))


def test_waits_and_marks_are_equal_only_field_for_field() raises:
    var cap = WholeWait.Cap(Blocked.MaxDraining())
    assert_true(cap.blocked().value() == Blocked.MaxDraining())
    assert_false(Bool(WholeWait.LastCapable().blocked()))
    assert_true(cap == WholeWait.Cap(Blocked.MaxDraining()))
    assert_false(cap == WholeWait.Cap(Blocked.Ceiling()))
    assert_false(cap == WholeWait.LastCapable())
    assert_true(cap != WholeWait.LastCapable())
    assert_true(WholeWait.LastCapable() == WholeWait.LastCapable())
    var tail = Optional[FarmTime](_t(9))
    var mark = _mark("a", 1, 2, tail)
    assert_true(mark == _mark("a", 1, 2, tail))
    assert_false(mark == _mark("b", 1, 2, tail))
    assert_false(mark == _mark("a", 0, 2, tail))
    assert_false(mark == _mark("a", 1, 3, tail))
    assert_false(mark == _mark("a", 1, 2, Optional[FarmTime]()))
    assert_true(mark != _mark("a", 1, 2, Optional[FarmTime](_t(8))))


def main() raises:
    test_a_turn_past_the_deadline_keeps_the_mark_and_bars_nothing()
    test_forget_drops_the_mark_the_backoff_and_the_wait()
    test_the_bars_read_at_a_time_are_those_that_hold()
    test_restored_bars_replace_the_operations_own()
    test_the_workers_to_avoid_are_the_avoided_and_the_barred()
    test_a_mark_is_kept_on_its_worker_and_moves_keeping_its_age()
    test_a_deadline_with_no_wall_time_is_the_end_of_time()
    test_waits_and_marks_are_equal_only_field_for_field()
    print("test_whole_drain: PASS")
