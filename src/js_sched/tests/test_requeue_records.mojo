# =============================================================================
# test_requeue_records.mojo: the requeues the scheduler records for the log: one
# per lease it gives up, naming the operation, the lease, the worker and the
# reason, and none unless the caller asked for them.
#
# The port of crates/js-sched/tests/requeue.rs.
#
# Differences from the Rust tests:
# - Durations are `UInt64` milliseconds in the test, the scheduler's clock
#   unit here; `LEASE_GRACE_NS` and `HANDOVER_GRACE_NS` are divided by 1,000,000.
# - A scheduler is built in place (`Scheduler(1)` then `recording_requeues`),
#   and `_running` answers the grant.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.fence import HANDOVER_GRACE_NS, LEASE_GRACE_NS
from js_sched.input import DaemonInstance, Event
from js_sched.requeue import Requeue, RequeueReason
from js_sched.scheduler.core import (
    Scheduler,
    operations,
    recording_requeues,
    take_requeues,
    with_finished_retention,
)
from js_sched.scheduler.snapshot import queue_snapshot
from js_sched.scheduler.view import queued, state, waiters
from js_sched.testing import (
    GIB,
    apply_at,
    is_done,
    is_queued,
    linux_caps,
    lease_grant_of,
    is_lease_commit,
    request_of,
    result_ref_of,
)
from js_types.sched.usage import NodeLoad
from js_types.sched import (
    ControlRecord,
    LeaseGrant,
    LeaseId,
    Outcome,
    Resources,
    WaiterId,
    WorkerId,
)

comptime _LEASE_GRACE_MS: UInt64 = LEASE_GRACE_NS // 1_000_000
comptime _HANDOVER_GRACE_MS: UInt64 = HANDOVER_GRACE_NS // 1_000_000


def _node() -> WorkerId:
    return WorkerId.new("node-a")


def _up(mut s: Scheduler, now: UInt64, instance: String) raises:
    var event = Event.WorkerUp(
        _node(),
        DaemonInstance.new(instance),
        False,
        Resources.new(1_000, GIB),
        linux_caps(),
    )
    assert_equal(len(apply_at(s, now, event^)), 0)


def _heartbeat(mut s: Scheduler, now: UInt64) raises:
    var event = Event.Heartbeat(_node(), List[LeaseId](), Optional[NodeLoad]())
    assert_equal(len(apply_at(s, now, event^)), 0)


def _running(mut s: Scheduler) raises -> LeaseGrant:
    """Registers `node-a` (process `one`) on `s` and runs one operation, whose
    `Start` went out at 0; answers its grant."""
    _up(s, 0, "one")
    var submit = Event.Submit(WaiterId(1), request_of(7))
    assert_equal(len(apply_at(s, 0, submit^)), 0)
    var effects = apply_at(s, 0, Event.Tick())
    assert_equal(len(effects), 1)
    assert_true(is_lease_commit(effects[0]))
    var grant = lease_grant_of(effects[0])
    var committed = Event.Committed(ControlRecord.Lease(grant.copy()))
    var started = apply_at(s, 0, committed^)
    assert_equal(len(started), 1)
    assert_true(started[0].is_start())
    return grant^


def _expect_one(mut s: Scheduler, grant: LeaseGrant, reason: RequeueReason) raises:
    assert_true(is_queued(state(s, grant.operation)))
    var taken = take_requeues(s)
    assert_equal(len(taken), 1)
    assert_true(
        taken[0]
        == Requeue(
            operation=grant.operation,
            lease=grant.lease,
            worker=_node(),
            reason=reason,
        )
    )
    assert_equal(len(take_requeues(s)), 0)


def test_a_silent_node_s_lease_is_recorded_as_silent() raises:
    var s = Scheduler(1)
    recording_requeues(s)
    var grant = _running(s)
    assert_equal(len(take_requeues(s)), 0)
    _ = apply_at(s, _LEASE_GRACE_MS, Event.Tick())
    _expect_one(s, grant, RequeueReason.Silent)


def test_a_lease_never_listed_is_recorded_as_not_started() raises:
    var s = Scheduler(1)
    recording_requeues(s)
    var grant = _running(s)
    _heartbeat(s, _LEASE_GRACE_MS)
    _expect_one(s, grant, RequeueReason.NotStarted)


def test_a_lease_lost_across_a_reconnect_is_recorded_as_reconnected() raises:
    var s = Scheduler(1)
    recording_requeues(s)
    var grant = _running(s)
    _up(s, 10_000, "one")
    _heartbeat(s, 11_000)
    _expect_one(s, grant, RequeueReason.Reconnected)


def test_a_lease_of_a_replaced_process_is_recorded_as_replaced() raises:
    var s = Scheduler(1)
    recording_requeues(s)
    var grant = _running(s)
    var later = UInt64(1_000)
    _up(s, later, "two")
    _heartbeat(s, _HANDOVER_GRACE_MS + later)
    _expect_one(s, grant, RequeueReason.Replaced)


def test_requeues_are_not_recorded_unless_asked_for() raises:
    var s = Scheduler(1)
    var grant = _running(s)
    _ = apply_at(s, _LEASE_GRACE_MS, Event.Tick())
    assert_true(is_queued(state(s, grant.operation)))
    assert_equal(len(take_requeues(s)), 0)


def _report(grant: LeaseGrant) -> Event:
    """A successful report under `grant`'s lease."""
    return Event.Report(
        grant.operation, grant.lease, Outcome.Completed(result_ref_of(9, 9))
    )


def _finish(mut s: Scheduler, now: UInt64, grant: LeaseGrant) raises:
    """Runs `grant` to a committed result at `now`: Start, report, commit,
    answer."""
    var started_effects = apply_at(
        s, now, Event.Committed(ControlRecord.Lease(grant.copy()))
    )
    assert_equal(len(started_effects), 1)
    assert_true(started_effects[0].is_start())
    assert_equal(len(apply_at(s, now, Event.Started(grant.operation, grant.lease))), 0)
    var effects = apply_at(s, now, _report(grant))
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_commit())
    var answered = apply_at(s, now, Event.Committed(effects[0].record.value().copy()))
    assert_equal(len(answered), 1)
    assert_true(answered[0].is_answer())


def test_a_requeued_operation_is_dropped_after_the_retention_and_its_record_kept() raises:
    var retention = UInt64(5_000)
    var s = Scheduler(1)
    recording_requeues(s)
    with_finished_retention(s, retention * 1_000_000)
    var given_up = _running(s)
    _up(s, 10_000, "one")
    _heartbeat(s, 11_000)
    assert_true(is_queued(state(s, given_up.operation)))

    var done_at = UInt64(12_000)
    var effects = apply_at(s, done_at, Event.Tick())
    assert_equal(len(effects), 1)
    assert_true(is_lease_commit(effects[0]))
    var again = lease_grant_of(effects[0])
    assert_true(again.operation == given_up.operation)
    assert_true(again.lease != given_up.lease)
    _finish(s, done_at, again)
    assert_true(is_done(state(s, given_up.operation)))
    assert_equal(operations(s), 1)

    # Just before the retention ends it is still there; at its end it is
    # dropped, though the requeue record naming it has not been taken.
    _heartbeat(s, done_at + retention - 1)
    assert_equal(operations(s), 1)
    _heartbeat(s, done_at + retention)
    assert_equal(operations(s), 0)
    assert_false(Bool(state(s, given_up.operation)))
    assert_false(Bool(waiters(s, given_up.operation)))

    # The record is intact, handed out once, and names an operation now gone.
    var taken = take_requeues(s)
    assert_equal(len(taken), 1)
    assert_true(
        taken[0]
        == Requeue(
            operation=given_up.operation,
            lease=given_up.lease,
            worker=_node(),
            reason=RequeueReason.Reconnected,
        )
    )
    assert_equal(len(take_requeues(s)), 0)

    # Late reports under either lease are dropped, as for any unknown operation.
    var later = done_at + retention + 1_000
    assert_equal(len(apply_at(s, later, _report(given_up))), 0)
    assert_equal(len(apply_at(s, later, _report(again))), 0)
    assert_equal(operations(s), 0)
    assert_equal(len(take_requeues(s)), 0)


def _give_up_reconnected(mut s: Scheduler) raises -> UInt64:
    _up(s, 10_000, "one")
    _heartbeat(s, 11_000)
    return 11_000


def _give_up_replaced(mut s: Scheduler) raises -> UInt64:
    _up(s, 6_000, "two")
    _heartbeat(s, 6_000 + _HANDOVER_GRACE_MS)
    return 6_000 + _HANDOVER_GRACE_MS


def _give_up_not_started(mut s: Scheduler) raises -> UInt64:
    _heartbeat(s, _LEASE_GRACE_MS)
    return _LEASE_GRACE_MS


def _keeps_place_and_age(reason: RequeueReason, which: Int) raises:
    var s = Scheduler(1)
    recording_requeues(s)
    var first = _running(s)
    var younger_event = Event.Submit(WaiterId(2), request_of(8))
    assert_equal(len(apply_at(s, 5_000, younger_event^)), 0)
    var waiting_ops = queued(s)
    assert_equal(len(waiting_ops), 1)
    var younger = waiting_ops[0]
    var given_up_at = UInt64(0)
    if which == 0:
        given_up_at = _give_up_reconnected(s)
    elif which == 1:
        given_up_at = _give_up_replaced(s)
    else:
        given_up_at = _give_up_not_started(s)
    _expect_one(s, first, reason)
    var order = queued(s)
    assert_equal(len(order), 2)
    assert_true(order[0] == first.operation)
    assert_true(order[1] == younger)
    var oldest = queue_snapshot(s).oldest_age
    assert_true(Bool(oldest))
    assert_equal(oldest.value(), given_up_at * 1_000_000)
    var effects = apply_at(s, given_up_at, Event.Tick())
    assert_equal(len(effects), 1)
    assert_true(is_lease_commit(effects[0]))
    assert_true(lease_grant_of(effects[0]).operation == first.operation)


def test_a_lease_given_up_for_the_farm_s_fault_keeps_its_place_and_its_age() raises:
    _keeps_place_and_age(RequeueReason.Reconnected, 0)
    _keeps_place_and_age(RequeueReason.Replaced, 1)
    _keeps_place_and_age(RequeueReason.NotStarted, 2)


def main() raises:
    test_a_silent_node_s_lease_is_recorded_as_silent()
    test_a_lease_never_listed_is_recorded_as_not_started()
    test_a_lease_lost_across_a_reconnect_is_recorded_as_reconnected()
    test_a_lease_of_a_replaced_process_is_recorded_as_replaced()
    test_requeues_are_not_recorded_unless_asked_for()
    test_a_requeued_operation_is_dropped_after_the_retention_and_its_record_kept()
    test_a_lease_given_up_for_the_farm_s_fault_keeps_its_place_and_its_age()
