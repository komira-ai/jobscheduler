# =============================================================================
# test_recover_held.mojo: leases a recovered scheduler holds for another daemon
# process (`hold_recovered_leases`), leases taken in while it runs, and the
# results and disk of recovered leases. The second part of
# crates/js-sched/tests/recover.rs; the first is test_recover.mojo.
#
# The port of the tests `a_lease_held_for_another_process_is_given_up_only_after_the_wait`,
# `a_lease_held_for_another_process_stays_while_the_daemon_lists_it`,
# `the_wait_of_a_held_lease_counts_from_the_time_of_the_hold`,
# `a_hold_for_a_worker_nothing_waits_for_is_not_remembered`,
# `a_hold_applies_to_its_own_worker_only`,
# `a_lease_taken_in_for_a_registered_worker_is_booked_and_released`,
# `a_lease_taken_in_for_a_registered_worker_is_held_for_another_process`,
# `a_result_of_a_grant_with_a_lower_sequence_than_the_taken_in_lease_ends_the_operation`,
# `a_late_commit_of_a_superseded_grant_leaves_the_current_lease_to_end_the_operation`
# and `a_recovered_lease_books_its_disk_again`.
#
# Differences from the Rust tests: the helpers are `js_sched.testing_recover`;
# the wait is 50 seconds in nanoseconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.input import Event
from js_sched.requeue import Requeue, RequeueReason
from js_sched.scheduler.core import Scheduler, take_requeues
from js_sched.scheduler.recover import Recovered, hold_recovered_leases, take_in
from js_sched.scheduler.view import booked, farm_runs, leases_held
from js_sched.scheduler.view import state as op_state
from js_sched.state import OpState
from js_sched.testing_recover import (
    TERM,
    at,
    committed_lease,
    feed,
    heartbeat,
    leased,
    node,
    queued,
    recovered,
    request,
    up,
    up_with_disk,
    with_disk,
)
from js_sched.testing_whole import GIB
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
)

# The wait the held leases of these tests are kept for: 50 seconds.
comptime WAIT: UInt64 = 50 * 1_000_000_000


def _queued_state(s: Scheduler, op: UInt64) -> Bool:
    var st = op_state(s, OperationId(op))
    return Bool(st) and st.value() == OpState.Queued()


def _list(var a: Recovered) -> List[Recovered]:
    var out = List[Recovered]()
    out.append(a^)
    return out^


def _lease_list(lease: LeaseId) -> List[LeaseId]:
    var out = List[LeaseId]()
    out.append(lease)
    return out^


def test_a_lease_held_for_another_process_is_given_up_only_after_the_wait() raises:
    var s = recovered(_list(leased(3, request(3), 5, "node-a")))
    var lease = LeaseId.new(TERM, 5)
    hold_recovered_leases(s, at(0), node("node-a"), WAIT)
    up(s, 5, "node-a")
    heartbeat(s, 6, "node-a", List[LeaseId]())
    heartbeat(s, 49, "node-a", List[LeaseId]())
    assert_true(committed_lease(op_state(s, OperationId(3))).value() == lease)
    assert_equal(len(take_requeues(s)), 0)
    assert_true(booked(s, node("node-a")).value() == Resources.new(1_000, GIB))

    heartbeat(s, 51, "node-a", List[LeaseId]())
    assert_true(_queued_state(s, 3))
    var requeues = take_requeues(s)
    assert_equal(len(requeues), 1)
    assert_true(
        requeues[0] == Requeue(OperationId(3), lease, node("node-a"), RequeueReason.Replaced)
    )
    assert_equal(len(farm_runs(s, OperationId(3)).value()), 1)


def test_a_lease_held_for_another_process_stays_while_the_daemon_lists_it() raises:
    var s = recovered(_list(leased(3, request(3), 5, "node-a")))
    var lease = LeaseId.new(TERM, 5)
    hold_recovered_leases(s, at(0), node("node-a"), WAIT)
    up(s, 5, "node-a")
    var times = List[UInt64]()
    times.append(6)
    times.append(49)
    times.append(51)
    times.append(90)
    for secs in times:
        heartbeat(s, secs, "node-a", _lease_list(lease))
    assert_true(committed_lease(op_state(s, OperationId(3))).value() == lease)
    assert_equal(len(take_requeues(s)), 0)


def test_the_wait_of_a_held_lease_counts_from_the_time_of_the_hold() raises:
    var s = recovered(_list(leased(3, request(3), 5, "node-a")))
    var lease = LeaseId.new(TERM, 5)
    hold_recovered_leases(s, at(30), node("node-a"), WAIT)
    up(s, 31, "node-a")
    heartbeat(s, 79, "node-a", List[LeaseId]())
    assert_true(committed_lease(op_state(s, OperationId(3))).value() == lease)
    heartbeat(s, 81, "node-a", List[LeaseId]())
    assert_true(_queued_state(s, 3))


def test_a_hold_for_a_worker_nothing_waits_for_is_not_remembered() raises:
    var s = recovered(List[Recovered]())
    hold_recovered_leases(s, at(0), node("node-a"), WAIT)
    assert_true(take_in(s, leased(3, request(3), 5, "node-a")))
    up(s, 5, "node-a")
    heartbeat(s, 6, "node-a", List[LeaseId]())
    assert_true(_queued_state(s, 3))
    var given_up = take_requeues(s)
    assert_equal(len(given_up), 1)
    assert_true(given_up[0].reason == RequeueReason.Reconnected)


def test_a_hold_applies_to_its_own_worker_only() raises:
    var ops = List[Recovered]()
    ops.append(leased(3, request(3), 5, "node-a"))
    ops.append(leased(4, request(4), 6, "node-b"))
    var s = recovered(ops^)
    hold_recovered_leases(s, at(0), node("node-a"), WAIT)
    up(s, 5, "node-b")
    heartbeat(s, 6, "node-b", List[LeaseId]())
    assert_true(_queued_state(s, 4))
    assert_true(Bool(committed_lease(op_state(s, OperationId(3)))))


def test_a_lease_taken_in_for_a_registered_worker_is_booked_and_released() raises:
    var s = recovered(List[Recovered]())
    up(s, 0, "node-a")
    assert_true(take_in(s, leased(3, request(3), 5, "node-a")))
    assert_true(booked(s, node("node-a")).value() == Resources.new(1_000, GIB))

    var lease = LeaseId.new(TERM, 5)
    heartbeat(s, 1, "node-a", _lease_list(lease))
    var done = Event.Committed(
        ControlRecord.Result(
            ResultRecord(lease, OperationId(3), Outcome.Failed(Failure.Invalid()))
        )
    )
    var effects = feed(s, 2, done^)
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_answer())
    assert_true(booked(s, node("node-a")).value() == Resources.default())


def test_a_lease_taken_in_for_a_registered_worker_is_held_for_another_process() raises:
    var s = recovered(List[Recovered]())
    up(s, 0, "node-a")
    up(s, 0, "node-b")
    assert_true(take_in(s, leased(3, request(3), 5, "node-a")))
    assert_true(take_in(s, leased(4, request(4), 6, "node-b")))
    hold_recovered_leases(s, at(10), node("node-a"), WAIT)

    heartbeat(s, 11, "node-a", List[LeaseId]())
    heartbeat(s, 11, "node-b", List[LeaseId]())
    assert_true(_queued_state(s, 4))
    var other = take_requeues(s)
    assert_equal(len(other), 1)
    assert_true(other[0].reason == RequeueReason.Reconnected)

    heartbeat(s, 40, "node-a", List[LeaseId]())
    heartbeat(s, 59, "node-a", List[LeaseId]())
    assert_true(Bool(committed_lease(op_state(s, OperationId(3)))))
    assert_equal(len(take_requeues(s)), 0)

    heartbeat(s, 61, "node-a", List[LeaseId]())
    assert_true(_queued_state(s, 3))
    var held = take_requeues(s)
    assert_equal(len(held), 1)
    assert_true(held[0].reason == RequeueReason.Replaced)


def _only_grant(effects: List[Effect]) raises -> LeaseGrant:
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_commit() and effects[0].record.value().is_lease())
    return effects[0].record.value().lease.value().copy()


def _only_result(effects: List[Effect]) raises -> ControlRecord:
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_commit() and effects[0].record.value().is_result())
    return effects[0].record.value().copy()


def test_a_result_of_a_grant_with_a_lower_sequence_than_the_taken_in_lease_ends_the_operation() raises:
    var s = recovered(List[Recovered]())
    assert_true(take_in(s, leased(3, request(3), 500, "node-a")))
    hold_recovered_leases(s, at(0), node("node-a"), WAIT)
    up(s, 5, "node-a")
    heartbeat(s, 6, "node-a", List[LeaseId]())
    # The handover ends: the taken-in lease is given up and the operation waits again.
    heartbeat(s, 51, "node-a", List[LeaseId]())
    assert_true(_queued_state(s, 3))
    assert_equal(leases_held(s), 0)

    var grant = _only_grant(feed(s, 52, Event.Tick()))
    assert_true(grant.lease == LeaseId.new(TERM, 20))
    assert_true(grant.lease < LeaseId.new(TERM, 500))
    var committed = feed(s, 52, Event.Committed(ControlRecord.Lease(grant.copy())))
    assert_equal(len(committed), 1)
    assert_true(committed[0].is_start())

    var reported = feed(
        s, 53, Event.Report(OperationId(3), grant.lease, Outcome.Failed(Failure.Invalid()))
    )
    var result = _only_result(reported)
    var answered = feed(s, 54, Event.Committed(result^))
    assert_equal(len(answered), 1)
    assert_true(answered[0].is_answer())
    assert_true(answered[0].answer.value().lease == grant.lease)
    assert_equal(leases_held(s), 0)
    assert_true(booked(s, node("node-a")).value() == Resources.default())


def test_a_late_commit_of_a_superseded_grant_leaves_the_current_lease_to_end_the_operation() raises:
    var s = recovered(List[Recovered]())
    assert_true(take_in(s, leased(3, request(3), 500, "node-a")))
    hold_recovered_leases(s, at(0), node("node-a"), WAIT)
    up(s, 5, "node-a")
    heartbeat(s, 6, "node-a", List[LeaseId]())
    heartbeat(s, 51, "node-a", List[LeaseId]())
    assert_true(_queued_state(s, 3))

    var grant = _only_grant(feed(s, 52, Event.Tick()))
    var committed = feed(s, 52, Event.Committed(ControlRecord.Lease(grant.copy())))
    assert_equal(len(committed), 1)
    assert_true(committed[0].is_start())
    # The taken-in lease's grant commits late, after the operation was granted again.
    var superseded = grant.copy()
    superseded.lease = LeaseId.new(TERM, 500)
    _ = feed(s, 53, Event.Committed(ControlRecord.Lease(superseded^)))

    var reported = feed(
        s, 54, Event.Report(OperationId(3), grant.lease, Outcome.Failed(Failure.Invalid()))
    )
    var result = _only_result(reported)
    var answered = feed(s, 55, Event.Committed(result^))
    assert_equal(len(answered), 1)
    assert_true(answered[0].is_answer())
    assert_true(answered[0].answer.value().lease == grant.lease)
    assert_equal(leases_held(s), 0)


def test_a_recovered_lease_books_its_disk_again() raises:
    var ops = List[Recovered]()
    ops.append(leased(3, with_disk(request(3), 60 * GIB), 5, "node-a"))
    ops.append(queued(4, with_disk(request(4), 60 * GIB)))
    ops.append(queued(5, with_disk(request(5), 40 * GIB)))
    var s = recovered(ops^)
    var lease = LeaseId.new(TERM, 5)
    up_with_disk(s, 5, "node-a")
    heartbeat(s, 6, "node-a", _lease_list(lease))
    assert_true(
        booked(s, node("node-a")).value()
        == Resources.new(1_000, GIB).with_disk_bytes(60 * GIB)
    )
    var effects = feed(s, 7, Event.Tick())
    var granted = List[UInt64]()
    for e in effects:
        if e.is_commit() and e.record.value().is_lease():
            granted.append(e.record.value().lease.value().operation.value)
    assert_equal(len(granted), 1)
    assert_equal(granted[0], UInt64(5))
    assert_true(_queued_state(s, 4))


def main() raises:
    test_a_lease_held_for_another_process_is_given_up_only_after_the_wait()
    test_a_lease_held_for_another_process_stays_while_the_daemon_lists_it()
    test_the_wait_of_a_held_lease_counts_from_the_time_of_the_hold()
    test_a_hold_for_a_worker_nothing_waits_for_is_not_remembered()
    test_a_hold_applies_to_its_own_worker_only()
    test_a_lease_taken_in_for_a_registered_worker_is_booked_and_released()
    test_a_lease_taken_in_for_a_registered_worker_is_held_for_another_process()
    test_a_result_of_a_grant_with_a_lower_sequence_than_the_taken_in_lease_ends_the_operation()
    test_a_late_commit_of_a_superseded_grant_leaves_the_current_lease_to_end_the_operation()
    test_a_recovered_lease_books_its_disk_again()
    print("test_recover_held: PASS")
