# =============================================================================
# test_unplace.mojo: undoing a placement (`unplace`): a scheduler that loses
# the claim on an operation to another scheduler of the same state store puts it
# back in the queue without recording a give-up.
#
# The port of crates/js-sched/tests/unplace.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import DaemonInstance, Event
from js_sched.scheduler.core import Scheduler, recording_requeues, take_requeues
from js_sched.scheduler.ids import unplace
from js_sched.scheduler.view import booked, leases_held, losses, not_held, queued_len, state
from js_sched.testing import (
    GIB,
    apply_at,
    is_lease_commit,
    is_queued,
    is_running,
    lease_grant_of,
    linux_caps,
    request_of,
)
from js_types.sched import (
    ControlRecord,
    Effect,
    Failure,
    LeaseGrant,
    LeaseId,
    OperationId,
    Outcome,
    Resources,
    ResultRecord,
    WaiterId,
    WorkerId,
)

comptime _TERM: UInt64 = 4


def _node() -> WorkerId:
    return WorkerId.new("node-a")


def _with_one_operation() raises -> Scheduler:
    """A scheduler of term `_TERM` that records its give-ups, with one worker and
    one queued operation."""
    var s = Scheduler(_TERM)
    recording_requeues(s)
    var up = Event.WorkerUp(
        _node(),
        DaemonInstance.new("daemon"),
        False,
        Resources.new(4_000, 8 * GIB),
        linux_caps(),
    )
    assert_equal(len(apply_at(s, 0, up^)), 0)
    var submit = Event.Submit(WaiterId(1), request_of(1))
    assert_equal(len(apply_at(s, 0, submit^)), 0)
    return s^


def _placed(mut s: Scheduler) raises -> LeaseGrant:
    """The one grant a tick proposes."""
    var effects = apply_at(s, 0, Event.Tick())
    assert_equal(len(effects), 1)
    assert_true(is_lease_commit(effects[0]))
    return lease_grant_of(effects[0])


def _commit(mut s: Scheduler, grant: LeaseGrant) -> List[Effect]:
    return apply_at(s, 0, Event.Committed(ControlRecord.Lease(grant.copy())))


def test_an_uncommitted_grant_is_undone_without_a_trace() raises:
    var s = _with_one_operation()
    var grant = _placed(s)
    assert_true(booked(s, _node()).value() == Resources.new(1_000, GIB))
    assert_equal(leases_held(s), 1)

    var back = unplace(s, grant.lease)

    assert_true(Bool(back) and back.value() == grant.operation)
    assert_true(is_queued(state(s, grant.operation)))
    assert_true(booked(s, _node()).value() == Resources.default())
    assert_equal(leases_held(s), 0)
    assert_equal(queued_len(s), 1)
    assert_equal(len(take_requeues(s)), 0)
    assert_equal(losses(s, grant.operation).value(), 0)
    # A grant undone before its commit started no run.
    assert_equal(len(_commit(s, grant)), 0)


def test_a_committed_grant_is_undone_and_its_result_is_dropped() raises:
    var s = _with_one_operation()
    var grant = _placed(s)
    var effects = _commit(s, grant)
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_start())

    var back = unplace(s, grant.lease)
    assert_true(Bool(back) and back.value() == grant.operation)

    var listed = List[LeaseId]()
    listed.append(grant.lease)
    var to_cancel = not_held(s, _node(), listed)
    assert_equal(len(to_cancel), 1)
    assert_true(to_cancel[0] == grant.lease)
    # A report of an undone lease proposed no result.
    var report = Event.Report(
        grant.operation, grant.lease, Outcome.Failed(Failure.Invalid())
    )
    assert_equal(len(apply_at(s, 0, report^)), 0)
    var result = ResultRecord(
        lease=grant.lease,
        operation=grant.operation,
        outcome=Outcome.Failed(Failure.Invalid()),
    )
    # A result of an undone lease finished nothing.
    var late = apply_at(s, 0, Event.Committed(ControlRecord.Result(result^)))
    assert_equal(len(late), 0)
    assert_true(is_queued(state(s, grant.operation)))

    var next = _placed(s)
    assert_true(next.operation == grant.operation)
    assert_true(next.lease == LeaseId.new(_TERM, grant.lease.seq + 1))


def test_a_started_run_is_not_undone() raises:
    var s = _with_one_operation()
    var grant = _placed(s)
    _ = _commit(s, grant)
    var started = Event.Started(grant.operation, grant.lease)
    assert_equal(len(apply_at(s, 0, started^)), 0)

    assert_false(Bool(unplace(s, grant.lease)))

    assert_true(is_running(state(s, grant.operation)))
    assert_true(booked(s, _node()).value() == Resources.new(1_000, GIB))
    assert_equal(leases_held(s), 1)


def test_a_lease_the_scheduler_does_not_hold_is_not_undone() raises:
    var s = _with_one_operation()
    assert_false(Bool(unplace(s, LeaseId.new(_TERM, 99))))
    var grant = _placed(s)
    var back = unplace(s, grant.lease)
    assert_true(Bool(back) and back.value() == grant.operation)

    assert_false(Bool(unplace(s, grant.lease)))

    assert_false(Bool(state(s, OperationId(99))))
    assert_equal(queued_len(s), 1)


def main() raises:
    test_an_uncommitted_grant_is_undone_without_a_trace()
    test_a_committed_grant_is_undone_and_its_result_is_dropped()
    test_a_started_run_is_not_undone()
    test_a_lease_the_scheduler_does_not_hold_is_not_undone()
