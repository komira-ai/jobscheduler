# =============================================================================
# test_scheduler_a.mojo: the scheduler's rules, one scenario each, driven
# through its public inputs: commit before start, supersession, late and
# duplicate reports, the log order, failures and placement by booked resources.
#
# The port of the first seven tests of crates/js-sched/tests/scheduler.rs. The
# next are in `test_scheduler_b`, the retention tests of
# crates/js-sched/tests/scheduler/retention.rs in `test_scheduler_retention` and
# the accessor tests of scheduler/views.rs in `test_scheduler_views`.
#
# Differences from the Rust tests:
# - Rust's `both_rules!` makes a `booked_rule` and a `load_rule` test of each
#   body; here each test calls its `_body(config)` under the booked rule and
#   then under the default load rule. The harness is
#   `js_sched.testing_harness.Harness`, built with the rule's settings.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.scheduler.view import booked, queued, state
from js_sched.testing import (
    GIB,
    booked_config,
    is_booked,
    is_done,
    is_leased,
    is_queued,
    is_running,
    ok,
    request_of,
    work_key,
)
from js_sched.state import OpState
from js_sched.testing_harness import Harness
from js_types.sched import (
    ControlRecord,
    Failure,
    FencePolicy,
    LeaseId,
    OperationId,
    Outcome,
    Resources,
    ResultRecord,
    WaiterId,
    WorkerId,
)


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _start_is_emitted_only_once_the_grant_is_committed(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 8_000, 8 * GIB)
    h.submit(1, request_of(1))
    var grant = h.one_grant()
    assert_true(grant.lease == LeaseId.new(1, 0))
    assert_true(grant.worker == _w("a"))
    assert_true(is_leased(state(h.s, grant.operation), False))

    var start = h.commit_and_start(grant)
    assert_true(start.key == work_key("main", 1))
    assert_true(start.fence == FencePolicy.RunOn)
    assert_equal(len(h.commit(ControlRecord.Lease(grant.copy()))), 0)

    # A grant that expires before its commit arrives never starts.
    h.submit(2, request_of(2))
    var late = h.one_grant()
    h.at_secs(60)
    _ = h.tick()
    assert_true(is_queued(state(h.s, late.operation)))
    assert_equal(len(h.commit(ControlRecord.Lease(late.copy()))), 0)


def test_start_is_emitted_only_once_the_grant_is_committed() raises:
    _start_is_emitted_only_once_the_grant_is_committed(booked_config())
    _start_is_emitted_only_once_the_grant_is_committed(LoadConfig())


def _a_superseded_grant_commit_does_not_start_the_newer_uncommitted_lease(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.worker("b", 1_000, GIB)
    h.submit(1, request_of(1))
    var old = h.one_grant()
    assert_true(old.worker == _w("a"))

    # `a` goes silent before the grant commits; at G the operation moves to `b`.
    h.at_secs(60)
    h.heartbeat("b")
    var new = h.one_grant()
    assert_true(new.worker == _w("b"))
    assert_true(new.lease == LeaseId.new(1, 1))

    var effects = h.commit(ControlRecord.Lease(old.copy()))
    # Started before its grant committed, if any effect is called for.
    assert_equal(len(effects), 0)
    assert_true(is_leased(state(h.s, new.operation), False))
    # Its own commit starts it, once.
    var start = h.commit_and_start(new)
    assert_true(start.worker == _w("b"))
    assert_true(start.lease == new.lease)


def test_a_superseded_grant_commit_does_not_start_the_newer_uncommitted_lease() raises:
    _a_superseded_grant_commit_does_not_start_the_newer_uncommitted_lease(
        booked_config()
    )
    _a_superseded_grant_commit_does_not_start_the_newer_uncommitted_lease(
        LoadConfig()
    )


def _an_operation_finished_while_queued_is_not_placed_again(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.submit(1, request_of(1))
    var grant = h.one_grant()
    _ = h.commit_and_start(grant)
    var result = h.propose(grant, ok(1))

    # `a` goes silent; at G the lease expires and there is nowhere else to go.
    h.at_secs(60)
    assert_equal(len(h.tick()), 0)
    assert_true(is_queued(state(h.s, grant.operation)))
    var answered = h.commit(result^)
    assert_equal(len(answered), 1)
    assert_true(answered[0].is_answer())
    assert_true(answered[0].answer.value().lease == grant.lease)
    # A finished operation still queued.
    assert_equal(len(queued(h.s)), 0)

    # `a` comes back with room: the finished operation is not granted again.
    h.at_secs(61)
    h.heartbeat("a")
    assert_equal(len(h.tick()), 0)
    assert_true(is_done(state(h.s, grant.operation)))


def test_an_operation_finished_while_queued_is_not_placed_again() raises:
    _an_operation_finished_while_queued_is_not_placed_again(booked_config())
    _an_operation_finished_while_queued_is_not_placed_again(LoadConfig())


def _late_and_duplicate_reports_are_not_proposed(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.worker("b", 1_000, GIB)
    h.submit(1, request_of(1))
    var first = h.one_grant()
    assert_true(first.worker == _w("a"))
    _ = h.commit_and_start(first)

    # `a` goes silent; at G it expires and the operation moves to `b`.
    h.at_secs(59)
    h.heartbeat("b")
    # Re-dispatched before G.
    assert_equal(len(h.tick()), 0)
    h.at_secs(60)
    var second = h.one_grant()
    assert_true(second.worker == _w("b"))
    assert_true(second.lease > first.lease)
    assert_true(booked(h.s, _w("a")).value() == Resources.default())
    _ = h.commit_and_start(second)

    # A late result proposed.
    assert_equal(len(h.report(first, ok(1))), 0)
    assert_equal(len(h.report(second, ok(2))), 1)
    # A duplicate proposed.
    assert_equal(len(h.report(second, ok(2))), 0)


def test_late_and_duplicate_reports_are_not_proposed() raises:
    _late_and_duplicate_reports_are_not_proposed(booked_config())
    _late_and_duplicate_reports_are_not_proposed(LoadConfig())


def _the_log_order_decides_which_result_wins(config: LoadConfig) raises:
    # Order 1: the result of lease 1 is proposed, then lease 2 is granted and
    # committed before the result commits. Lease 1's result loses.
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.worker("b", 1_000, GIB)
    h.submit(1, request_of(1))
    var first = h.one_grant()
    _ = h.commit_and_start(first)
    var late = h.propose(first, ok(1))
    h.at_secs(60)
    h.heartbeat("b")
    var second = h.one_grant()
    _ = h.commit_and_start(second)
    # A superseded result accepted.
    assert_equal(len(h.commit(late^)), 0)
    var answer = h.finish(second, ok(2))
    assert_true(answer.lease == second.lease)
    assert_true(answer.outcome == ok(2))
    assert_equal(len(answer.waiters), 1)
    assert_true(answer.waiters[0] == WaiterId(1))
    var again = ControlRecord.Result(
        ResultRecord(lease=second.lease, operation=second.operation, outcome=ok(2))
    )
    # Answered twice.
    assert_equal(len(h.commit(again^)), 0)

    # Order 2: the result of lease 1 commits before lease 2's grant. Lease 1
    # wins, the grant of lease 2 never starts, and `b`'s booking is released.
    var h2 = Harness.with_config(config)
    h2.worker("a", 1_000, GIB)
    h2.worker("b", 1_000, GIB)
    h2.submit(1, request_of(1))
    var first2 = h2.one_grant()
    _ = h2.commit_and_start(first2)
    var early = h2.propose(first2, ok(1))
    h2.at_secs(60)
    h2.heartbeat("b")
    var second2 = h2.one_grant()
    var effects = h2.commit(early^)
    assert_equal(len(effects), 1)
    assert_true(effects[0].is_answer())
    assert_true(effects[0].answer.value().lease == first2.lease)
    assert_equal(len(h2.commit(ControlRecord.Lease(second2.copy()))), 0)
    assert_true(booked(h2.s, _w("b")).value() == Resources.default())


def test_the_log_order_decides_which_result_wins() raises:
    _the_log_order_decides_which_result_wins(booked_config())
    _the_log_order_decides_which_result_wins(LoadConfig())


def _a_reported_failure_fails_the_operation(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 1_000, GIB)
    h.submit(1, request_of(1))
    var grant = h.one_grant()
    _ = h.commit_and_start(grant)
    assert_true(
        state(h.s, grant.operation).value() == OpState.Running(grant.lease, _w("a"))
    )
    var answer = h.finish(grant, Outcome.Failed(Failure.Timeout()))
    assert_true(answer.outcome == Outcome.Failed(Failure.Timeout()))
    assert_true(
        state(h.s, grant.operation).value()
        == OpState.Failed(grant.lease, Failure.Timeout())
    )
    # A failed operation was placed again.
    assert_equal(len(h.tick()), 0)


def test_a_reported_failure_fails_the_operation() raises:
    _a_reported_failure_fails_the_operation(booked_config())
    _a_reported_failure_fails_the_operation(LoadConfig())


def _placement_books_cpu_and_memory_on_live_workers(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    # `a` has CPU to spare but too little memory; `b` has both.
    h.worker("a", 16_000, GIB // 2)
    h.worker("b", 2_000, 4 * GIB)
    h.submit(1, request_of(1))
    var g1 = h.one_grant()
    # Placed where memory is short, if not `b`.
    assert_true(g1.worker == _w("b"))
    # The second fills `b`'s CPU; the third fits nowhere and waits.
    h.submit(2, request_of(2))
    h.submit(3, request_of(3))
    var g2 = h.one_grant()
    assert_true(g2.worker == _w("b"))
    assert_true(booked(h.s, _w("b")).value() == Resources.new(2_000, 2 * GIB))
    var waiting = queued(h.s)
    assert_equal(len(waiting), 1)
    assert_true(waiting[0] == OperationId(2))

    # A worker not heard from for G gets nothing, however empty.
    h.worker("c", 64_000, 64 * GIB)
    h.at_secs(60)
    h.heartbeat("b")
    # Placed on a silent worker, if any grant is proposed.
    assert_equal(len(h.tick()), 0)
    h.heartbeat("c")
    var g3 = h.one_grant()
    assert_true(g3.worker == _w("c"))


def test_placement_books_cpu_and_memory_on_live_workers() raises:
    _placement_books_cpu_and_memory_on_live_workers(booked_config())
    _placement_books_cpu_and_memory_on_live_workers(LoadConfig())


def main() raises:
    test_start_is_emitted_only_once_the_grant_is_committed()
    test_a_superseded_grant_commit_does_not_start_the_newer_uncommitted_lease()
    test_an_operation_finished_while_queued_is_not_placed_again()
    test_late_and_duplicate_reports_are_not_proposed()
    test_the_log_order_decides_which_result_wins()
    test_a_reported_failure_fails_the_operation()
    test_placement_books_cpu_and_memory_on_live_workers()
