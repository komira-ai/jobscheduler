# =============================================================================
# test_whole_tie.mojo: the tie rule of a whole-machine mark picked again
# every round by the least tail: on the same tail the mark stays where it is.
#
# The ported tests of crates/js-sched/src/scheduler/whole/tie.rs, in its
# order: `the_kept_worker_leads_its_tie_and_stays_behind_a_shorter_tail`,
# `unknown_tails_tie_and_no_kept_worker_changes_nothing`. Then a test of what
# those leave unrun: a kept worker already at the head of the order, and an
# empty order.
#
# Catches: the kept worker moved ahead of one whose tail is shorter, left
# behind one whose tail is the same (by fewer leases or a lower name), or
# moved ahead of the rest of its own tie only partly; unknown tails not read
# as a tie with each other; an order changed with no kept worker or with one
# the order does not list (a worker gone).
# =============================================================================

from std.testing import assert_equal

from js_sched.whole import kept_first
from js_types.sched import WorkerId
from js_whole.cost import DrainCost


def _cost(id: String, tail_end: Optional[UInt64], leases: UInt64) -> DrainCost:
    var wait = UInt64.MAX
    if tail_end:
        wait = tail_end.value()
    return DrainCost(
        id=id, wait_ms=wait, leases=leases, tail_end=tail_end, provider_rank=0
    )


def _known(ms: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](ms)


def _unknown() -> Optional[UInt64]:
    return Optional[UInt64]()


def _ids(drain: List[DrainCost]) -> String:
    var out = String()
    for i in range(len(drain)):
        if i > 0:
            out += " "
        out += drain[i].id
    return out^


def _kept(name: String) -> Optional[WorkerId]:
    return Optional[WorkerId](WorkerId.new(name))


def test_the_kept_worker_leads_its_tie_and_stays_behind_a_shorter_tail() raises:
    """(ported) `a` (10, one lease) is shorter than `c` and `b` (20, which
    sort `b` before `c` by leases), and `d` is unknown: kept `c` goes to the
    head of its tie, behind `a`."""
    var drain = List[DrainCost]()
    drain.append(_cost("a", _known(10), 1))
    drain.append(_cost("b", _known(20), 1))
    drain.append(_cost("c", _known(20), 2))
    drain.append(_cost("d", _unknown(), 0))
    assert_equal(_ids(kept_first(drain.copy(), _kept("c"))), "a c b d")
    assert_equal(_ids(kept_first(drain.copy(), _kept("a"))), "a b c d")


def test_unknown_tails_tie_and_no_kept_worker_changes_nothing() raises:
    """(ported)"""
    var drain = List[DrainCost]()
    drain.append(_cost("a", _known(10), 1))
    drain.append(_cost("b", _unknown(), 0))
    drain.append(_cost("c", _unknown(), 1))
    assert_equal(_ids(kept_first(drain.copy(), _kept("c"))), "a c b")
    assert_equal(_ids(kept_first(drain.copy(), Optional[WorkerId]())), "a b c")
    assert_equal(_ids(kept_first(drain.copy(), _kept("z"))), "a b c")


def test_a_kept_worker_at_the_head_and_an_empty_order_change_nothing() raises:
    """A kept worker whose tail ties with the head's moves to the head, one
    that is the head stays, and an empty order stays empty. Catches a move
    that skips the head of the order, and one that reads past an empty
    order."""
    var drain = List[DrainCost]()
    drain.append(_cost("a", _known(20), 0))
    drain.append(_cost("b", _known(20), 1))
    drain.append(_cost("c", _known(30), 0))
    assert_equal(_ids(kept_first(drain.copy(), _kept("b"))), "b a c")
    assert_equal(_ids(kept_first(drain.copy(), _kept("c"))), "a b c")
    assert_equal(_ids(kept_first(List[DrainCost](), _kept("a"))), "")


def main() raises:
    test_the_kept_worker_leads_its_tie_and_stays_behind_a_shorter_tail()
    test_unknown_tails_tie_and_no_kept_worker_changes_nothing()
    test_a_kept_worker_at_the_head_and_an_empty_order_change_nothing()
    print("test_whole_tie: PASS")
