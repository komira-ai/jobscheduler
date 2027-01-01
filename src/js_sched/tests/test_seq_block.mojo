# =============================================================================
# test_seq_block.mojo: the block of lease sequences a scheduler of a shared
# state store is given (`use_seq_block`): leases are numbered inside it and not
# past its end.
#
# The port of crates/js-sched/tests/seq_block.rs.
#
# Differences from the Rust tests:
# - `use_seq_block` takes the block's start and end, not a `Range`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.input import DaemonInstance, Event
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.ids import use_seq_block
from js_sched.scheduler.view import next_seq, queued_len, seqs_left
from js_sched.testing import GIB, apply_at, linux_caps, request_of
from js_types.sched import LeaseGrant, Resources, WaiterId, WorkerId

comptime _TERM: UInt64 = 3


def _with_queue(queued: UInt8) raises -> Scheduler:
    """A scheduler of term `_TERM` with a worker that has room for every request
    and `queued` operations waiting."""
    var s = Scheduler(_TERM)
    var up = Event.WorkerUp(
        WorkerId.new("node-a"),
        DaemonInstance.new("daemon"),
        False,
        Resources.new(64_000, 64 * GIB),
        linux_caps(),
    )
    assert_equal(len(apply_at(s, 0, up^)), 0)
    for tag in range(Int(queued)):
        var submit = Event.Submit(WaiterId(UInt64(tag)), request_of(UInt8(tag)))
        assert_equal(len(apply_at(s, 0, submit^)), 0)
    return s^


def _granted(mut s: Scheduler) -> List[LeaseGrant]:
    """The grants one tick proposes, in the order they are numbered."""
    var out = List[LeaseGrant]()
    for effect in apply_at(s, 0, Event.Tick()):
        if effect.is_commit() and effect.record.value().is_lease():
            out.append(effect.record.value().lease.value().copy())
    return out^


def _grants(mut s: Scheduler) -> List[UInt64]:
    """The sequences of the grants one tick proposes, in the order they are
    numbered."""
    var out = List[UInt64]()
    for grant in _granted(s):
        out.append(grant.lease.seq)
    return out^


def _is(seqs: List[UInt64], want: List[UInt64]) -> Bool:
    if len(seqs) != len(want):
        return False
    for i in range(len(seqs)):
        if seqs[i] != want[i]:
            return False
    return True


def test_a_scheduler_given_no_block_places_without_a_limit() raises:
    var s = _with_queue(3)
    assert_equal(next_seq(s), 0)
    assert_equal(seqs_left(s), UInt64.MAX)

    var placed = _grants(s)

    assert_true(_is(placed, [0, 1, 2]))
    assert_equal(next_seq(s), 3)


def test_a_round_places_no_more_leases_than_the_block_has_left() raises:
    var s = _with_queue(5)
    use_seq_block(s, 10, 12)
    assert_equal(next_seq(s), 10)
    assert_equal(seqs_left(s), 2)

    var first = _grants(s)

    assert_true(_is(first, [10, 11]))
    assert_equal(seqs_left(s), 0)
    # The operations past the block wait.
    assert_equal(queued_len(s), 3)
    # A spent block places nothing.
    assert_equal(len(_grants(s)), 0)

    use_seq_block(s, 20, 30)
    assert_equal(next_seq(s), 20)
    var second = _granted(s)

    assert_equal(len(second), 3)
    assert_equal(second[0].lease.seq, 20)
    assert_equal(second[1].lease.seq, 21)
    assert_equal(second[2].lease.seq, 22)
    assert_equal(seqs_left(s), 7)
    assert_equal(queued_len(s), 0)
    for grant in second:
        assert_equal(grant.lease.term, _TERM)


def test_a_block_behind_the_next_sequence_does_not_move_it_back() raises:
    var s = _with_queue(4)
    use_seq_block(s, 0, 3)
    assert_true(_is(_grants(s), [0, 1, 2]))

    use_seq_block(s, 1, 9)

    assert_equal(next_seq(s), 3)
    assert_equal(seqs_left(s), 6)
    assert_true(_is(_grants(s), [3]))


def test_a_block_that_ends_behind_the_next_sequence_has_no_room() raises:
    var s = _with_queue(3)
    use_seq_block(s, 5, 7)
    assert_true(_is(_grants(s), [5, 6]))

    use_seq_block(s, 0, 4)

    assert_equal(next_seq(s), 7)
    assert_equal(seqs_left(s), 0)
    assert_equal(len(_grants(s)), 0)
    assert_equal(queued_len(s), 1)


def main() raises:
    test_a_scheduler_given_no_block_places_without_a_limit()
    test_a_round_places_no_more_leases_than_the_block_has_left()
    test_a_block_behind_the_next_sequence_does_not_move_it_back()
    test_a_block_that_ends_behind_the_next_sequence_has_no_room()
