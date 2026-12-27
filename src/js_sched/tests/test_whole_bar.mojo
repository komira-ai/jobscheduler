# =============================================================================
# test_whole_bar.mojo: what keeps a whole-machine request off a worker: the
# back-offs and hard bars, until when each holds, and which one a worker keeps
# when a second is set.
#
# The ported tests of crates/js-sched/src/scheduler/whole/bar.rs, in its
# order: `a_bar_holds_until_its_end_exclusive_and_only_a_backoff_is_soft`,
# `a_worker_keeps_the_stronger_bar_until_it_ends`,
# `an_ended_bar_never_replaces_one_that_holds`,
# `a_bar_for_life_outranks_one_to_the_end_of_time`. Then a test of what
# those leave unrun: the equality Rust derives, and the bars of two workers
# kept apart.
#
# Catches: an end counted inclusive, a bar for life that ends, a back-off
# taken for a hard bar; a weaker bar replacing a stronger one that still
# holds (a back-off over a hard bar, an earlier end over a later one); an
# ended bar kept over a new one; a bar that has already ended replacing one
# that holds (an ended hard bar erasing a live back-off would let the worker
# be marked before the back-off ends); a bar for life kept from replacing a
# bar that ends at the end of time; two bars taken for equal when their kind
# or end differs; a bar set on one worker landing on another.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import Bar
from js_sched.whole import WorkerBars, set_bar
from js_types.sched import FarmTime, WorkerId


def _t(ms: UInt64) -> FarmTime:
    return FarmTime.from_millis(ms)


def _set(mut bars: WorkerBars, bar: Bar, now: UInt64) -> Bar:
    """Sets `bar` on `a` at `now`, and answers the bar `a` keeps."""
    set_bar(bars, WorkerId.new("a"), bar, _t(now))
    return bars.get(WorkerId.new("a")).value()


def test_a_bar_holds_until_its_end_exclusive_and_only_a_backoff_is_soft() raises:
    """(ported)"""
    assert_true(Bar.Backoff(_t(10)).holds_at(_t(9)))
    assert_false(Bar.Backoff(_t(10)).holds_at(_t(10)))
    assert_true(Bar.Until(_t(10)).holds_at(_t(9)))
    assert_false(Bar.Until(_t(10)).holds_at(_t(10)))
    assert_true(Bar.ForLife.holds_at(_t(UInt64.MAX)))
    assert_false(Bar.Backoff(_t(10)).is_hard())
    assert_true(Bar.Until(_t(10)).is_hard())
    assert_true(Bar.ForLife.is_hard())
    assert_true(Bar.ForLife.end() == _t(UInt64.MAX))
    assert_true(Bar.Backoff(_t(10)).end() == _t(10))
    assert_true(Bar.Until(_t(20)).end() == _t(20))


def test_a_worker_keeps_the_stronger_bar_until_it_ends() raises:
    """(ported)"""
    var bars = WorkerBars()
    assert_true(_set(bars, Bar.Backoff(_t(50)), 0) == Bar.Backoff(_t(50)))
    assert_true(_set(bars, Bar.Until(_t(20)), 0) == Bar.Until(_t(20)))
    assert_true(_set(bars, Bar.Backoff(_t(90)), 10) == Bar.Until(_t(20)))
    assert_true(_set(bars, Bar.Until(_t(15)), 10) == Bar.Until(_t(20)))
    assert_true(_set(bars, Bar.Until(_t(30)), 10) == Bar.Until(_t(30)))
    assert_true(_set(bars, Bar.Backoff(_t(90)), 30) == Bar.Backoff(_t(90)))
    assert_true(_set(bars, Bar.ForLife, 40) == Bar.ForLife)
    assert_true(_set(bars, Bar.Until(_t(UInt64.MAX)), 40) == Bar.ForLife)


def test_an_ended_bar_never_replaces_one_that_holds() raises:
    """(ported)"""
    var a = WorkerId.new("a")
    var bars = WorkerBars()
    bars.insert(a.copy(), Bar.Backoff(_t(90)))
    set_bar(bars, a.copy(), Bar.Until(_t(5)), _t(10))
    assert_true(bars.get(a).value() == Bar.Backoff(_t(90)))
    assert_true(bars.get(a).value().holds_at(_t(89)))
    set_bar(bars, a.copy(), Bar.Until(_t(5)), _t(90))
    assert_true(bars.get(a).value() == Bar.Until(_t(5)))


def test_a_bar_for_life_outranks_one_to_the_end_of_time() raises:
    """(ported)"""
    var a = WorkerId.new("a")
    var last = _t(UInt64.MAX)
    var bars = WorkerBars()
    bars.insert(a.copy(), Bar.Until(last))
    set_bar(bars, a.copy(), Bar.ForLife, _t(0))
    assert_true(bars.get(a).value() == Bar.ForLife)
    set_bar(bars, a.copy(), Bar.Until(last), _t(0))
    assert_true(bars.get(a).value() == Bar.ForLife)
    assert_true(bars.get(a).value().holds_at(last))
    assert_false(Bar.Until(last).holds_at(last))


def test_bars_are_equal_by_kind_and_end_and_each_worker_keeps_its_own() raises:
    """Two bars are equal when they are of one kind with one end; a bar for
    life equals only a bar for life. A bar set on one worker leaves another's
    as it was."""
    var all = List[Bar]()
    all.append(Bar.Backoff(_t(10)))
    all.append(Bar.Until(_t(10)))
    all.append(Bar.ForLife)
    for i in range(len(all)):
        assert_true(all[i] == all[i])
        for j in range(len(all)):
            if i != j:
                assert_false(all[i] == all[j])
                assert_true(all[i] != all[j])
    assert_false(Bar.Backoff(_t(10)) == Bar.Backoff(_t(11)))
    assert_false(Bar.Until(_t(10)) == Bar.Until(_t(11)))
    assert_false(Bar.Until(_t(UInt64.MAX)) == Bar.ForLife)
    var bars = WorkerBars()
    set_bar(bars, WorkerId.new("a"), Bar.Backoff(_t(10)), _t(0))
    set_bar(bars, WorkerId.new("b"), Bar.ForLife, _t(0))
    assert_equal(len(bars), 2)
    assert_true(bars.get(WorkerId.new("a")).value() == Bar.Backoff(_t(10)))
    assert_true(bars.get(WorkerId.new("b")).value() == Bar.ForLife)


def main() raises:
    test_a_bar_holds_until_its_end_exclusive_and_only_a_backoff_is_soft()
    test_a_worker_keeps_the_stronger_bar_until_it_ends()
    test_an_ended_bar_never_replaces_one_that_holds()
    test_a_bar_for_life_outranks_one_to_the_end_of_time()
    test_bars_are_equal_by_kind_and_end_and_each_worker_keeps_its_own()
    print("test_whole_bar: PASS")
