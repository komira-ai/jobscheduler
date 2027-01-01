# =============================================================================
# test_scheduler_retention.mojo: the scheduler's rules for what it lists as
# unfinished and how long it keeps a finished operation.
#
# The port of crates/js-sched/tests/scheduler/retention.rs.
#
# Differences from the Rust tests:
# - Rust's `both_rules!` makes a `booked_rule` and a `load_rule` test of each
#   body; here each test calls its `_body(config)` under the booked rule and
#   then under the default load rule.
# - The retention is `UInt64` nanoseconds: `FINISHED_RETENTION_NS` is divided by
#   1,000,000,000 for seconds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.scheduler.core import (
    FINISHED_RETENTION_NS,
    Scheduler,
    operations,
    with_finished_retention,
    with_load_config,
    with_unservable_wait,
)
from js_sched.scheduler.view import not_held, state, unfinished, waiters
from js_sched.state import OpState
from js_sched.testing import (
    GIB,
    booked_config,
    is_done,
    ok,
    request_of,
)
from js_sched.testing_harness import Harness
from js_types.sched import (
    ControlRecord,
    LeaseGrant,
    LeaseId,
    OperationId,
    Resources,
    ResultRecord,
    WaiterId,
    WorkerId,
)


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _run_one(mut h: Harness, waiter: UInt64, n: UInt8) raises -> LeaseGrant:
    """Runs one operation on `a` from submit to answer at the harness's time,
    with a heartbeat first so `a` stays live. Answers its grant."""
    h.heartbeat("a")
    h.submit(waiter, request_of(n))
    var grant = h.one_grant()
    _ = h.commit_and_start(grant)
    _ = h.finish(grant, ok(n))
    return grant^


def _harness_with_retention(config: LoadConfig, retention_ns: UInt64) -> Harness:
    var s = Scheduler(1)
    with_load_config(s, config)
    with_finished_retention(s, retention_ns)
    return Harness(s^)


def _unfinished_lists_the_operations_not_done_and_no_other(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    var done = _run_one(h, 0, 0)
    h.submit(1, request_of(1))
    var running = h.one_grant()
    _ = h.commit_and_start(running)
    h.submit(2, request_of(2))
    assert_true(is_done(state(h.s, done.operation)))
    var listed = unfinished(h.s)
    assert_equal(len(listed), 2)
    assert_true(listed[0] == running.operation)
    assert_true(listed[1] == OperationId(2))


def test_unfinished_lists_the_operations_not_done_and_no_other() raises:
    _unfinished_lists_the_operations_not_done_and_no_other(booked_config())
    _unfinished_lists_the_operations_not_done_and_no_other(LoadConfig())


def _a_finished_operation_is_dropped_once_the_retention_is_up(
    config: LoadConfig,
) raises:
    var retention = FINISHED_RETENTION_NS // 1_000_000_000
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    var grants = List[LeaseGrant]()
    for i in range(100):
        h.at_secs(UInt64(i))
        grants.append(_run_one(h, UInt64(i), UInt8(i)))
        var kept = min(UInt64(i + 1), retention)
        assert_equal(UInt64(operations(h.s)), kept)
        # The newest finished operations are still there, the older ones gone.
        var oldest_kept = UInt64(i + 1) - kept
        for j in range(len(grants)):
            var held = Bool(state(h.s, grants[j].operation))
            assert_equal(held, UInt64(j) >= oldest_kept)
    var last = grants[len(grants) - 1].copy()

    # Within the retention the last one is still there, finished, with its
    # waiter.
    h.at_millis((99 + retention) * 1_000 - 1)
    h.heartbeat("a")
    assert_true(is_done(state(h.s, last.operation)))
    var last_waiters = waiters(h.s, last.operation).value().copy()
    assert_equal(len(last_waiters), 1)
    assert_true(last_waiters[0] == WaiterId(99))

    # One input at the end of the retention drops every one left.
    h.at_secs(99 + retention)
    h.heartbeat("a")
    assert_equal(operations(h.s), 0)
    assert_false(Bool(state(h.s, last.operation)))
    assert_false(Bool(waiters(h.s, last.operation)))


def test_a_finished_operation_is_dropped_once_the_retention_is_up() raises:
    _a_finished_operation_is_dropped_once_the_retention_is_up(booked_config())
    _a_finished_operation_is_dropped_once_the_retention_is_up(LoadConfig())


def _late_inputs_for_a_dropped_operation_are_dropped(config: LoadConfig) raises:
    var h = _harness_with_retention(config, 5_000_000_000)
    h.worker("a", 1_000, GIB)
    var grant = _run_one(h, 1, 1)
    var record = ControlRecord.Result(
        ResultRecord(lease=grant.lease, operation=grant.operation, outcome=ok(1))
    )
    h.at_secs(5)
    h.heartbeat("a")
    assert_false(Bool(state(h.s, grant.operation)))

    # A dropped operation answered, if any effect is called for.
    assert_equal(len(h.commit(record^)), 0)
    assert_equal(len(h.commit(ControlRecord.Lease(grant.copy()))), 0)
    assert_equal(len(h.report(grant, ok(1))), 0)
    var started = Event.Started(grant.operation, grant.lease)
    assert_equal(len(h.feed(started^)), 0)
    # Brought back, if the operation is held again.
    assert_false(Bool(state(h.s, grant.operation)))
    var listed = List[LeaseId]()
    listed.append(grant.lease)
    var unheld = not_held(h.s, _w("a"), listed)
    assert_equal(len(unheld), 1)
    assert_true(unheld[0] == grant.lease)

    h.submit(2, request_of(1))
    var again = h.one_grant()
    assert_true(again.operation != grant.operation)
    assert_equal(operations(h.s), 1)


def test_late_inputs_for_a_dropped_operation_are_dropped() raises:
    _late_inputs_for_a_dropped_operation_are_dropped(booked_config())
    _late_inputs_for_a_dropped_operation_are_dropped(LoadConfig())


def _the_retention_is_configurable_and_holds_for_refusals_too(
    config: LoadConfig,
) raises:
    var h = _harness_with_retention(config, 0)
    h.worker("a", 1_000, GIB)
    h.submit(1, request_of(1))
    var grant = h.one_grant()
    _ = h.commit_and_start(grant)
    var answer = h.finish(grant, ok(1))
    assert_equal(len(answer.waiters), 1)
    assert_true(answer.waiters[0] == WaiterId(1))
    # Kept with a zero retention, if an operation is held.
    assert_equal(operations(h.s), 0)

    var s = Scheduler(1)
    with_load_config(s, config)
    with_unservable_wait(s, 1_000_000_000)
    with_finished_retention(s, 10_000_000_000)
    var h2 = Harness(s^)
    h2.worker("a", 1_000, GIB)
    var big = request_of(1)
    big.resources = Resources.new(2_000, GIB)
    h2.submit(1, big^)
    _ = h2.feed(Event.Tick())
    h2.at_secs(1)
    var proposed = h2.feed(Event.Tick())
    var found = False
    var refusal = ControlRecord.Lease(grant.copy())
    for effect in proposed:
        if effect.is_commit() and effect.record.value().is_refusal():
            found = True
            refusal = effect.record.value().copy()
    # A refusal proposed.
    assert_true(found)
    _ = h2.commit(refusal^)
    var id = OperationId(0)
    var refused = state(h2.s, id)
    assert_true(Bool(refused) and refused.value() == OpState.Refused(refused.value()._reason))
    h2.at_millis(10_999)
    h2.heartbeat("a")
    # Dropped within the retention, if the operation is gone.
    assert_true(Bool(state(h2.s, id)))
    h2.at_secs(11)
    h2.heartbeat("a")
    # A refused operation kept, if it is held.
    assert_false(Bool(state(h2.s, id)))
    assert_equal(operations(h2.s), 0)


def test_the_retention_is_configurable_and_holds_for_refusals_too() raises:
    _the_retention_is_configurable_and_holds_for_refusals_too(booked_config())
    _the_retention_is_configurable_and_holds_for_refusals_too(LoadConfig())


def main() raises:
    test_unfinished_lists_the_operations_not_done_and_no_other()
    test_a_finished_operation_is_dropped_once_the_retention_is_up()
    test_late_inputs_for_a_dropped_operation_are_dropped()
    test_the_retention_is_configurable_and_holds_for_refusals_too()
