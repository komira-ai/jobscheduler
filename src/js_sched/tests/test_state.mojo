# =============================================================================
# test_state.mojo: where an operation is (`OpState`): which states hold a
# lease, and on which worker, and which are finished.
#
# crates/js-sched/src/scheduler/state.rs has no test of its own: the
# scheduler's tests read it through the scheduler, which a later part of this
# port brings. These tests state what the module itself says: `Queued ->
# Leased -> Running -> Completed | Failed`, with `Refused` for work no worker
# could run; a lease is held while the operation is leased (proposed or
# committed) or running; and the equality Rust derives.
#
# Catches: a proposed (uncommitted) grant that holds no lease, so a lease the
# scheduler has granted could be granted again; a finished operation that
# still holds its lease, or a queued one that holds one; a refused operation
# taken for unfinished, so its callers are never answered; two states taken for
# equal when a lease, a worker, the commit flag, a result, a failure or a reason
# differs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import Holding, OpState
from js_types.sched import Failure, LeaseId, LostWhy, ResultRef, WorkerId


def _lease(seq: UInt64) -> LeaseId:
    return LeaseId.new(3, seq)


def _ref(byte: UInt8, size: UInt64) -> ResultRef:
    var id = List[UInt8]()
    for _ in range(32):
        id.append(byte)
    return ResultRef.new(id, size)


def _every_state() -> List[OpState]:
    """One state of each kind, and the two kinds of a lease."""
    var all = List[OpState]()
    all.append(OpState.Queued())
    all.append(OpState.Leased(_lease(1), WorkerId.new("a"), committed=False))
    all.append(OpState.Leased(_lease(1), WorkerId.new("a"), committed=True))
    all.append(OpState.Running(_lease(1), WorkerId.new("a")))
    all.append(OpState.Completed(_lease(1), _ref(7, 10)))
    all.append(OpState.Failed(_lease(1), Failure.Timeout()))
    all.append(OpState.Refused("no live worker could run it"))
    return all^


def test_a_leased_or_running_operation_holds_its_lease_on_its_worker() raises:
    var proposed = OpState.Leased(_lease(4), WorkerId.new("a"), committed=False)
    var held = proposed.holding()
    assert_true(held.value() == Holding(lease=_lease(4), worker=WorkerId.new("a")))
    var committed = OpState.Leased(_lease(5), WorkerId.new("b"), committed=True)
    assert_true(committed.holding().value() == Holding(lease=_lease(5), worker=WorkerId.new("b")))
    var running = OpState.Running(_lease(6), WorkerId.new("c"))
    var h = running.holding().value().copy()
    assert_true(h.lease == _lease(6))
    assert_true(h.worker == WorkerId.new("c"))


def test_a_queued_or_finished_operation_holds_no_lease() raises:
    assert_false(Bool(OpState.Queued().holding()))
    assert_false(Bool(OpState.Completed(_lease(1), _ref(1, 1)).holding()))
    assert_false(Bool(OpState.Failed(_lease(1), Failure.Lost(LostWhy.Fenced)).holding()))
    assert_false(Bool(OpState.Refused("too large").holding()))


def test_only_a_completed_failed_or_refused_operation_is_done() raises:
    var all = _every_state()
    var done = List[Bool]()
    for state in all:
        done.append(state.is_done())
    assert_false(done[0])
    assert_false(done[1])
    assert_false(done[2])
    assert_false(done[3])
    assert_true(done[4])
    assert_true(done[5])
    assert_true(done[6])
    # A state that holds a lease is never done, and every unfinished state but
    # the queue holds one.
    for i in range(len(all)):
        assert_false(all[i].is_done() and Bool(all[i].holding()))
        assert_equal(all[i].is_done() or Bool(all[i].holding()), i != 0)


def test_states_are_equal_only_with_the_same_kind_and_fields() raises:
    var all = _every_state()
    for i in range(len(all)):
        assert_true(all[i] == all[i].copy())
        for j in range(len(all)):
            if i != j:
                assert_false(all[i] == all[j])
                assert_true(all[i] != all[j])
    var a = WorkerId.new("a")
    var leased = OpState.Leased(_lease(1), a.copy(), committed=True)
    assert_false(leased == OpState.Leased(_lease(2), a.copy(), committed=True))
    assert_false(leased == OpState.Leased(_lease(1), WorkerId.new("b"), committed=True))
    var running = OpState.Running(_lease(1), a.copy())
    assert_false(running == OpState.Running(_lease(2), a.copy()))
    assert_false(running == OpState.Running(_lease(1), WorkerId.new("b")))
    var completed = OpState.Completed(_lease(1), _ref(7, 10))
    assert_true(completed == OpState.Completed(_lease(1), _ref(7, 10)))
    assert_false(completed == OpState.Completed(_lease(2), _ref(7, 10)))
    assert_false(completed == OpState.Completed(_lease(1), _ref(8, 10)))
    assert_false(completed == OpState.Completed(_lease(1), _ref(7, 11)))
    var failed = OpState.Failed(_lease(1), Failure.Timeout())
    assert_true(failed == OpState.Failed(_lease(1), Failure.Timeout()))
    assert_false(failed == OpState.Failed(_lease(2), Failure.Timeout()))
    assert_false(failed == OpState.Failed(_lease(1), Failure.Infra()))
    var refused = OpState.Refused("a")
    assert_true(refused == OpState.Refused("a"))
    assert_false(refused == OpState.Refused("b"))


def test_a_holding_equals_its_copy_until_a_field_differs() raises:
    var h = Holding(lease=_lease(1), worker=WorkerId.new("a"))
    assert_true(h == h.copy())
    assert_false(h == Holding(lease=_lease(2), worker=WorkerId.new("a")))
    assert_false(h == Holding(lease=_lease(1), worker=WorkerId.new("b")))
    assert_true(h != Holding(lease=_lease(1), worker=WorkerId.new("b")))


def main() raises:
    test_a_leased_or_running_operation_holds_its_lease_on_its_worker()
    test_a_queued_or_finished_operation_holds_no_lease()
    test_only_a_completed_failed_or_refused_operation_is_done()
    test_states_are_equal_only_with_the_same_kind_and_fields()
    test_a_holding_equals_its_copy_until_a_field_differs()
    print("test_state: PASS")
