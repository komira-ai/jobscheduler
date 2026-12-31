# =============================================================================
# test_scheduler_b.mojo: the scheduler's rules, one scenario each, driven
# through its public inputs: memory is not booked against the node, the whole
# node's memory runs alone, in-flight dedup, the id a submission gets, and the
# order of the queue.
#
# The port of the tests of crates/js-sched/tests/scheduler.rs from
# `memory_limits_summing_past_the_node_do_not_keep_actions_out` to
# `qos_orders_the_queue_and_a_join_promotes`. The ones before are in
# `test_scheduler_a`, the ones after in `test_scheduler_c`.
#
# Differences from the Rust tests:
# - Rust's `both_rules!` makes a `booked_rule` and a `load_rule` test of each
#   body; here each test calls its `_body(config)` under the booked rule and
#   then under the default load rule.
# - `Request` has no struct update syntax: variants are built by setting a field
#   of a copy.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.input import Event, Request
from js_sched.scheduler.view import booked, next_operation, qos, queued, twin, waiters
from js_sched.testing import (
    GIB,
    booked_config,
    is_booked,
    ok,
    request_of,
    sized,
    work_key,
)
from js_sched.testing_harness import Harness
from js_types.sched import (
    FencePolicy,
    OperationId,
    Qos,
    Resources,
    WaiterId,
    WorkerId,
)


def _w(name: String) -> WorkerId:
    return WorkerId.new(name)


def _memory_limits_summing_past_the_node_do_not_keep_actions_out(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 80_000, 175 * GIB)
    for n in range(100):
        h.submit(UInt64(n), sized(UInt8(n), 4 * GIB))
    var grants = h.tick()
    # The booked rule takes one per core; placement by load plans the cores to a
    # tenth over them (88 of 80), and memory not at all.
    var placed = UInt64(80) if is_booked(config) else UInt64(88)
    # One per core (and the slack under load), not one per 4 GiB of 175.
    assert_equal(UInt64(len(grants)), placed)
    # The limits sum to more than the node's memory.
    assert_true(
        booked(h.s, _w("a")).value() == Resources.new(placed * 1_000, placed * 4 * GIB)
    )
    assert_equal(UInt64(len(queued(h.s))), 100 - placed)
    # A lease that ends opens its core, and only its core.
    _ = h.commit_and_start(grants[0])
    _ = h.finish(grants[0], ok(0))
    assert_equal(len(h.tick()), 1)


def test_memory_limits_summing_past_the_node_do_not_keep_actions_out() raises:
    _memory_limits_summing_past_the_node_do_not_keep_actions_out(booked_config())
    _memory_limits_summing_past_the_node_do_not_keep_actions_out(LoadConfig())


def _an_action_goes_only_to_a_node_with_the_memory_of_its_limit(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 8_000, 8 * GIB)
    h.worker("b", 8_000, 64 * GIB)
    h.submit(1, sized(1, 16 * GIB))
    var g1 = h.one_grant()
    # `a` has 8 GiB, the limit is 16.
    assert_true(g1.worker == _w("b"))
    # The whole of `a`'s memory: `a` takes it while it is the one that can, and
    # `b` does not hold it back by being cordoned.
    _ = h.feed(Event.Cordon(_w("b")))
    h.submit(2, sized(2, 8 * GIB))
    var g2 = h.one_grant()
    # 8 GiB is the whole of a, and a is empty.
    assert_true(g2.worker == _w("a"))
    _ = h.commit_and_start(g2)
    _ = h.finish(g2, ok(2))
    _ = h.feed(Event.Uncordon(_w("b")))
    # With both open the booked rule takes `a` (the first it fits); placement by
    # load scores only the workers the request would share, so it goes to `b`.
    h.submit(3, sized(3, 8 * GIB))
    var g3 = h.one_grant()
    var want = "a" if is_booked(config) else "b"
    assert_true(g3.worker == _w(want))


def test_an_action_goes_only_to_a_node_with_the_memory_of_its_limit() raises:
    _an_action_goes_only_to_a_node_with_the_memory_of_its_limit(booked_config())
    _an_action_goes_only_to_a_node_with_the_memory_of_its_limit(LoadConfig())


def _an_action_at_the_whole_node_memory_runs_alone(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 8_000, 16 * GIB)
    h.submit(1, sized(1, GIB))
    var small = h.one_grant()
    _ = h.commit_and_start(small)
    h.submit(2, sized(2, 16 * GIB))
    # Placed beside a running lease, if any grant is proposed.
    assert_equal(len(h.tick()), 0)
    _ = h.finish(small, ok(1))
    var whole = h.one_grant()
    assert_true(whole.operation == OperationId(1))
    _ = h.commit_and_start(whole)
    h.submit(3, sized(3, GIB))
    # Placed beside the whole node's lease, if any grant is proposed.
    assert_equal(len(h.tick()), 0)
    _ = h.finish(whole, ok(2))
    var after = h.one_grant()
    assert_true(after.operation == OperationId(2))


def test_an_action_at_the_whole_node_memory_runs_alone() raises:
    _an_action_at_the_whole_node_memory_runs_alone(booked_config())
    _an_action_at_the_whole_node_memory_runs_alone(LoadConfig())


def _a_request_for_no_memory_is_not_the_whole_node(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.worker("a", 2_000, 0)
    h.submit(1, sized(1, 0))
    h.submit(2, sized(2, 0))
    assert_equal(len(h.tick()), 2)


def test_a_request_for_no_memory_is_not_the_whole_node() raises:
    _a_request_for_no_memory_is_not_the_whole_node(booked_config())
    _a_request_for_no_memory_is_not_the_whole_node(LoadConfig())


def _in_flight_dedup_joins_only_the_same_instance_and_digest(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 64_000, 64 * GIB)
    h.submit(1, request_of(1))
    h.submit(2, request_of(1))
    var other = request_of(1)
    other.key = work_key("other", 1)
    h.submit(3, other^)
    var networked = request_of(1)
    networked.hermetic = False
    h.submit(4, networked^)
    var uncached = request_of(1)
    uncached.do_not_cache = True
    h.submit(5, uncached^)
    var grants = h.tick()
    assert_equal(len(grants), 4)
    var first_waiters = waiters(h.s, OperationId(0)).value().copy()
    assert_equal(len(first_waiters), 2)
    assert_true(first_waiters[0] == WaiterId(1))
    assert_true(first_waiters[1] == WaiterId(2))
    var start = h.commit_and_start(grants[2])
    assert_true(start.fence == FencePolicy.SelfFence)

    _ = h.commit_and_start(grants[0])
    var answer = h.finish(grants[0], ok(1))
    assert_equal(len(answer.waiters), 2)
    assert_true(answer.waiters[0] == WaiterId(1))
    assert_true(answer.waiters[1] == WaiterId(2))
    # Finished: the next caller gets a fresh operation.
    h.submit(6, request_of(1))
    var waiting = queued(h.s)
    assert_equal(len(waiting), 1)
    assert_true(waiting[0] == OperationId(4))


def test_in_flight_dedup_joins_only_the_same_instance_and_digest() raises:
    _in_flight_dedup_joins_only_the_same_instance_and_digest(booked_config())
    _in_flight_dedup_joins_only_the_same_instance_and_digest(LoadConfig())


def _expect(mut h: Harness, waiter: UInt64, var request: Request, joins: Bool) raises:
    var found = twin(h.s, request)
    assert_equal(Bool(found), joins)
    var operation = next_operation(h.s)
    if found:
        operation = found.value()
    h.submit(waiter, request^)
    var attached = waiters(h.s, operation)
    assert_true(Bool(attached))
    var contains = False
    for w in attached.value():
        if w == WaiterId(waiter):
            contains = True
    assert_true(contains)


def _twin_and_next_operation_name_the_operation_a_submission_gets(
    config: LoadConfig,
) raises:
    var h = Harness.with_config(config)
    h.worker("a", 64_000, 64 * GIB)
    _expect(h, 1, request_of(1), False)
    _expect(h, 2, request_of(1), True)
    var other = request_of(1)
    other.key = work_key("other", 1)
    _expect(h, 3, other^, False)
    var networked = request_of(1)
    networked.hermetic = False
    _expect(h, 4, networked^, False)
    var uncached = request_of(1)
    uncached.do_not_cache = True
    _expect(h, 5, uncached^, False)
    var grants = h.tick()
    _ = h.commit_and_start(grants[0])
    _ = h.finish(grants[0], ok(1))
    _expect(h, 6, request_of(1), False)


def test_twin_and_next_operation_name_the_operation_a_submission_gets() raises:
    _twin_and_next_operation_name_the_operation_a_submission_gets(booked_config())
    _twin_and_next_operation_name_the_operation_a_submission_gets(LoadConfig())


def _at(n: UInt8, var level: Qos) -> Request:
    var request = request_of(n)
    request.qos = level^
    return request^


def _order_is(h: Harness, want: List[UInt64]) -> Bool:
    var got = queued(h.s)
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i].value != want[i]:
            return False
    return True


def _qos_orders_the_queue_and_a_join_promotes(config: LoadConfig) raises:
    var h = Harness.with_config(config)
    h.submit(1, _at(1, Qos.Batch()))
    h.submit(2, _at(2, Qos.Ci()))
    h.submit(3, _at(3, Qos.Batch()))
    h.submit(4, _at(4, Qos.Interactive()))
    assert_true(_order_is(h, [3, 1, 0, 2]))

    h.submit(5, _at(3, Qos.Interactive()))
    assert_true(qos(h.s, OperationId(2)).value() == Qos.Interactive())
    assert_true(_order_is(h, [2, 3, 1, 0]))

    # Room for one: the most urgent, oldest operation goes first.
    h.worker("a", 1_000, GIB)
    var g = h.one_grant()
    assert_true(g.operation == OperationId(2))


def test_qos_orders_the_queue_and_a_join_promotes() raises:
    _qos_orders_the_queue_and_a_join_promotes(booked_config())
    _qos_orders_the_queue_and_a_join_promotes(LoadConfig())


def main() raises:
    test_memory_limits_summing_past_the_node_do_not_keep_actions_out()
    test_an_action_goes_only_to_a_node_with_the_memory_of_its_limit()
    test_an_action_at_the_whole_node_memory_runs_alone()
    test_a_request_for_no_memory_is_not_the_whole_node()
    test_in_flight_dedup_joins_only_the_same_instance_and_digest()
    test_twin_and_next_operation_name_the_operation_a_submission_gets()
    test_qos_orders_the_queue_and_a_join_promotes()
