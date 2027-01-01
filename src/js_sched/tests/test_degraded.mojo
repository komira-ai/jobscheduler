# =============================================================================
# test_degraded.mojo: a scheduler whose state store goes away and comes back, and
# one that counts the leases an operation loses.
#
# The port of crates/js-sched/tests/degraded.rs: the tests
# a_lease_unrenewed_after_the_grace_is_requeued_not_before,
# a_worker_that_returns_in_the_grace_keeps_its_lease,
# a_heartbeat_inside_the_grace_still_reconciles,
# nothing_is_placed_while_the_store_is_down,
# an_operation_whose_lease_is_lost_three_times_is_refused_with_a_reason,
# without_a_cap_a_lease_lost_again_is_requeued and
# losses_the_store_holds_count_toward_the_cap.
#
# The store's outage is told to the scheduler by `store_unavailable` and
# `store_available`; the loss cap is `with_loss_requeues`.
#
# Differences from the Rust tests: `LEASE_GRACE` is `LEASE_GRACE_NS`
# nanoseconds; the scheduler's methods are free functions of `js_sched.scheduler.*`.
#
# Catches: an outage that makes every lease look expired the moment the store
# returns, or never lets a silent worker's lease go; a grace that outlives a
# returning worker or holds back what a heartbeat says; placement while the store
# is down or not resumed when it returns; an action whose lease is lost again and
# again that loops for ever; a cap that spends the farm's rerun budget; a count
# off by one; a refusal that names no cause or leaves its caller unanswered; a
# count a restart forgets.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.fence import LEASE_GRACE_NS
from js_sched.input import DaemonInstance, Event, Input, Request
from js_sched.requeue import Requeue, RequeueReason
from js_sched.scheduler.core import (
    Scheduler,
    recording_requeues,
    take_requeues,
    with_loss_requeues,
)
from js_sched.scheduler.loss import LOSS_REQUEUES
from js_sched.scheduler.machine import apply
from js_sched.scheduler.outage import store_available, store_unavailable
from js_sched.scheduler.recover import Recovered, RecoveredLease, recover
from js_sched.scheduler.view import farm_runs, losses, queued_len, state
from js_sched.state import OpState
from js_sched.testing_rig import GIB, at, key_n, linux, secs
from js_types.sched import (
    ControlRecord,
    Effect,
    FarmTime,
    LeaseId,
    LeaseKind,
    OperationId,
    Qos,
    Resources,
    WaiterId,
    WorkerId,
)

comptime TERM: UInt64 = 7
comptime NODE = "node-a"
comptime GRACE_SECS: UInt64 = LEASE_GRACE_NS // 1_000_000_000


def _request(tag: UInt8) -> Request:
    var r = Request.new(key_n(tag), LeaseKind.Action, Resources.new(1_000, GIB))
    r.qos = Qos.Ci()
    return r^


def _feed(mut s: Scheduler, s_at: UInt64, var event: Event) -> List[Effect]:
    return apply(s, Input.new(secs(s_at), event^))


def _up(mut s: Scheduler, s_at: UInt64) raises:
    var event = Event.WorkerUp(
        WorkerId.new(NODE),
        DaemonInstance.new("daemon"),
        False,
        Resources.new(4_000, 8 * GIB),
        linux(),
    )
    assert_equal(len(_feed(s, s_at, event^)), 0)


def _heartbeat(mut s: Scheduler, s_at: UInt64, running: List[LeaseId]) -> List[Effect]:
    return _feed(s, s_at, Event.Heartbeat(WorkerId.new(NODE), running.copy(), None))


def _submit(mut s: Scheduler, s_at: UInt64, tag: UInt8) raises:
    var event = Event.Submit(WaiterId(value=UInt64(tag)), _request(tag))
    assert_equal(len(_feed(s, s_at, event^)), 0)


def _start(mut s: Scheduler, s_at: UInt64) raises -> LeaseId:
    """Places the one queued operation at `s_at` and commits the grant: its
    lease, with its `Start` sent."""
    var effects = _feed(s, s_at, Event.Tick())
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_commit() and Bool(effects[0].record.value().lease))
    var record = effects[0].record.value().copy()
    var lease = record.lease.value().lease
    var sent = _feed(s, s_at, Event.Committed(record^))
    assert_equal(len(sent), 1)
    assert_true(sent[0].is_start())
    return lease


def _silent_holder(mut s: Scheduler) raises -> LeaseId:
    """Makes `s` a scheduler whose worker registered at 0 and holds the lease of
    operation 0, with its `Start` sent, then falls silent."""
    recording_requeues(s)
    _up(s, 0)
    _submit(s, 0, 1)
    return _start(s, 0)


def test_a_lease_unrenewed_after_the_grace_is_requeued_not_before() raises:
    var s = Scheduler(TERM)
    var lease = _silent_holder(s)
    var long_after = UInt64(1_000)
    store_unavailable(s)
    assert_equal(len(_feed(s, long_after, Event.Tick())), 0)
    # Not given up while the store is down.
    assert_equal(len(take_requeues(s)), 0)

    store_available(s, secs(long_after))
    assert_equal(len(_feed(s, long_after, Event.Tick())), 0)
    var almost = long_after + GRACE_SECS - 1
    assert_equal(len(_feed(s, almost, Event.Tick())), 0)
    # Not given up inside the grace.
    assert_equal(len(take_requeues(s)), 0)
    assert_true(
        state(s, OperationId(value=0)).value()
        == OpState.Leased(lease, WorkerId.new(NODE), committed=True)
    )

    _ = _feed(s, long_after + GRACE_SECS + 1, Event.Tick())
    var given_up = take_requeues(s)
    assert_equal(len(given_up), 1)
    assert_true(given_up[0].lease == lease)
    assert_true(given_up[0].reason == RequeueReason.Silent)


def test_a_worker_that_returns_in_the_grace_keeps_its_lease() raises:
    var s = Scheduler(TERM)
    var lease = _silent_holder(s)
    var back = UInt64(1_000)
    store_unavailable(s)
    store_available(s, secs(back))
    var running = List[LeaseId]()
    running.append(lease)
    assert_equal(len(_heartbeat(s, back + 5, running)), 0)
    var after_grace = back + GRACE_SECS + 1
    assert_equal(len(_feed(s, after_grace, Event.Tick())), 0)
    assert_equal(len(take_requeues(s)), 0)
    assert_equal(len(_heartbeat(s, after_grace + 1, running)), 0)


def test_a_heartbeat_inside_the_grace_still_reconciles() raises:
    var s = Scheduler(TERM)
    var lease = _silent_holder(s)
    store_unavailable(s)
    store_available(s, secs(100))
    # A new session of the daemon process: the lease's `Start` went to the one
    # before.
    _up(s, 101)
    assert_equal(len(_heartbeat(s, 102, List[LeaseId]())), 0)
    var given_up = take_requeues(s)
    assert_equal(len(given_up), 1)
    assert_true(given_up[0].lease == lease)
    assert_true(given_up[0].reason == RequeueReason.Reconnected)


def test_nothing_is_placed_while_the_store_is_down() raises:
    var s = Scheduler(TERM)
    recording_requeues(s)
    _up(s, 0)
    _submit(s, 0, 1)
    store_unavailable(s)
    assert_equal(len(_feed(s, 1, Event.Tick())), 0)
    assert_equal(queued_len(s), 1)
    store_available(s, secs(2))
    var effects = _feed(s, 2, Event.Tick())
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_commit() and Bool(effects[0].record.value().lease))


def _lose(mut s: Scheduler, lease: LeaseId, s_at: UInt64) raises:
    """Loses `lease` as a daemon that reconnected without it does: a new session
    of the daemon process, and a heartbeat that does not list it."""
    _up(s, s_at)
    assert_equal(len(_heartbeat(s, s_at + 1, List[LeaseId]())), 0)
    var given_up = take_requeues(s)
    assert_equal(len(given_up), 1)
    assert_true(given_up[0].lease == lease)
    assert_true(given_up[0].reason == RequeueReason.Reconnected)


def _capped() -> Scheduler:
    var s = Scheduler(TERM)
    recording_requeues(s)
    with_loss_requeues(s, LOSS_REQUEUES)
    return s^


def test_an_operation_whose_lease_is_lost_three_times_is_refused_with_a_reason() raises:
    assert_equal(LOSS_REQUEUES, UInt32(3))
    var s = _capped()
    _up(s, 0)
    _submit(s, 0, 1)
    var at_secs = UInt64(1)
    for lost in range(1, Int(LOSS_REQUEUES) + 1):
        var lease = _start(s, at_secs)
        _lose(s, lease, at_secs + 1)
        assert_equal(losses(s, OperationId(value=0)).value(), UInt32(lost))
        if UInt32(lost) < LOSS_REQUEUES:
            assert_true(state(s, OperationId(value=0)).value() == OpState.Queued())
        at_secs += 5
    var effects = _feed(s, at_secs, Event.Tick())
    # The third loss refuses.
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_commit() and Bool(effects[0].record.value().refusal))
    var record = effects[0].record.value().copy()
    var refusal = record.refusal.value().copy()
    assert_true(refusal.operation == OperationId(value=0))
    assert_true("lost" in refusal.reason)
    assert_true("3" in refusal.reason)
    var done = _feed(s, at_secs, Event.Committed(record^))
    assert_equal(len(done), 1)
    assert_true(done[0].is_refuse())
    var waiters = done[0].refusal.value().waiters.copy()
    assert_equal(len(waiters), 1)
    assert_true(waiters[0] == WaiterId(value=1))
    assert_true(state(s, OperationId(value=0)).value() == OpState.Refused(refusal.reason))
    assert_equal(len(farm_runs(s, OperationId(value=0)).value()), 0)
    assert_equal(queued_len(s), 0)


def test_without_a_cap_a_lease_lost_again_is_requeued() raises:
    var s = Scheduler(TERM)
    recording_requeues(s)
    _up(s, 0)
    _submit(s, 0, 1)
    var at_secs = UInt64(1)
    for _ in range(Int(LOSS_REQUEUES) + 2):
        var lease = _start(s, at_secs)
        _lose(s, lease, at_secs + 1)
        at_secs += 5
    assert_true(state(s, OperationId(value=0)).value() == OpState.Queued())


def test_losses_the_store_holds_count_toward_the_cap() raises:
    for pass_ in range(2):
        var before = UInt32(1 + pass_)
        var refused = pass_ == 1
        var s = _capped()
        var held = Recovered(
            OperationId(value=3),
            _request(3),
            WaiterId(value=3),
            Optional[RecoveredLease](
                RecoveredLease(LeaseId.new(TERM, 5), WorkerId.new(NODE), None)
            ),
            before,
            None,
        )
        var operations = List[Recovered]()
        operations.append(held^)
        recover(s, TERM, OperationId(value=10), 20, operations^)
        assert_equal(losses(s, OperationId(value=3)).value(), before)
        _up(s, 5)
        assert_equal(len(_heartbeat(s, 6, List[LeaseId]())), 0)
        assert_equal(losses(s, OperationId(value=3)).value(), before + 1)
        var effects = _feed(s, 7, Event.Tick())
        var record = (
            len(effects) == 1
            and effects[0].is_commit()
            and Bool(effects[0].record.value().refusal)
        )
        assert_equal(record, refused)


def main() raises:
    test_a_lease_unrenewed_after_the_grace_is_requeued_not_before()
    test_a_worker_that_returns_in_the_grace_keeps_its_lease()
    test_a_heartbeat_inside_the_grace_still_reconciles()
    test_nothing_is_placed_while_the_store_is_down()
    test_an_operation_whose_lease_is_lost_three_times_is_refused_with_a_reason()
    test_without_a_cap_a_lease_lost_again_is_requeued()
    test_losses_the_store_holds_count_toward_the_cap()
    print("test_degraded: PASS")
