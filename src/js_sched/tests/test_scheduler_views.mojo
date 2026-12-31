# =============================================================================
# test_scheduler_views.mojo: the scheduler's read-only accessors on one
# operation and one worker, and a `Started` report that does not match the lease
# the operation holds.
#
# The port of crates/js-sched/tests/scheduler/views.rs.
#
# Differences from the Rust tests:
# - Rust's `both_rules!` makes a `booked_rule` and a `load_rule` test of each
#   body; here each test calls its `_body(config)` under the booked rule and
#   then under the default load rule.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.scheduler.memory import set_size_key
from js_sched.scheduler.view import phase, qos, request, size_key, state, term, twin
from js_sched.testing import GIB, booked_config, is_leased, request_of
from js_sched.testing_harness import Harness
from js_types.sched import ControlRecord, LeaseId, NodePhase, OperationId, Qos, WorkerId


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _the_accessors_answer_for_the_operation_or_worker_they_are_asked_about(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 8_000, 8 * GIB)
    h.submit(1, request_of(1))
    h.submit(2, request_of(2))
    var first = twin(h.s, request_of(1)).value()
    var second = twin(h.s, request_of(2)).value()
    assert_true(first != second)

    assert_equal(term(h.s), 1)
    assert_true(request(h.s, first).value() == request_of(1))
    assert_true(request(h.s, second).value() == request_of(2))
    assert_false(Bool(request(h.s, OperationId(99))))
    assert_true(qos(h.s, first).value() == Qos.Ci())
    assert_false(Bool(qos(h.s, OperationId(99))))

    assert_false(Bool(size_key(h.s, first)))
    set_size_key(h.s, first, 42)
    assert_equal(size_key(h.s, first).value(), 42)
    assert_false(Bool(size_key(h.s, second)))

    assert_true(phase(h.s, _w("a")).value() == NodePhase.Serving())
    assert_false(Bool(phase(h.s, _w("b"))))


def test_the_accessors_answer_for_the_operation_or_worker_they_are_asked_about() raises:
    _the_accessors_answer_for_the_operation_or_worker_they_are_asked_about(
        booked_config()
    )
    _the_accessors_answer_for_the_operation_or_worker_they_are_asked_about(
        LoadConfig()
    )


def _a_started_report_for_another_lease_leaves_the_operation_leased(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 8_000, 8 * GIB)
    h.submit(1, request_of(1))
    var grant = h.one_grant()
    _ = h.commit(ControlRecord.Lease(grant.copy()))

    _ = h.feed(Event.Started(grant.operation, LeaseId.new(grant.lease.term, grant.lease.seq + 1)))
    assert_true(is_leased(state(h.s, grant.operation), True))

    _ = h.feed(Event.Started(grant.operation, grant.lease))
    assert_true(h.running(grant))


def test_a_started_report_for_another_lease_leaves_the_operation_leased() raises:
    _a_started_report_for_another_lease_leaves_the_operation_leased(booked_config())
    _a_started_report_for_another_lease_leaves_the_operation_leased(LoadConfig())


def main() raises:
    test_the_accessors_answer_for_the_operation_or_worker_they_are_asked_about()
    test_a_started_report_for_another_lease_leaves_the_operation_leased()
