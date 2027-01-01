# =============================================================================
# test_whole_node_order.mojo: which worker a blocked whole-machine request holds:
# by drain cost (the least tail, then the fewest leases), with or without
# whole-node settings (`with_whole_node`); without them one request holds a
# worker per pool and the rest wait. Every time here is farm time fed to the
# scheduler; the longest a lease may run is a value handed to it, never waited
# for.
#
# The port of crates/js-sched/tests/whole_node_order.rs: the tests
# `without_settings_the_worker_with_the_least_tail_is_held`,
# `without_settings_unknown_tails_fall_back_to_the_fewest_leases`,
# `without_settings_a_second_request_holds_nothing`,
# `with_settings_the_worker_cheapest_to_drain_is_held`,
# `a_lease_with_no_wall_time_drains_last`,
# `the_held_worker_moves_when_another_becomes_cheaper`,
# `a_second_request_holds_the_next_cheapest_worker`,
# `the_end_bound_is_the_start_plus_the_wall_time`,
# `the_bound_counts_from_the_start_report_not_the_grant`,
# `equal_bounds_hold_the_worker_with_fewer_leases`,
# `an_ended_lease_no_longer_counts`, `a_lease_placed_in_the_round_counts`,
# `recovered_leases_end_a_wall_time_after_the_recovery` and
# `an_unrepresentable_wall_time_saturates_to_the_latest_end`.
#
# Differences from the Rust tests: each `both_rules!` test runs its body once for
# each rule of `js_sched.testing_whole.rules()`; the rig is
# `js_sched.testing_whole`; the longest wall time (`Duration::MAX`) is the
# largest nanosecond count.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.scheduler.core import Scheduler, with_load_config, with_whole_node
from js_sched.scheduler.recover import Fate, Recovered, RecoveredLease, recover
from js_sched.scheduler.view import leases_held, next_operation
from js_sched.scheduler.whole_api import set_max_wall
from js_sched.testing_whole import Farm, request, rules, secs, w
from js_types.sched import LeaseId, LeaseKind, OperationId, WaiterId
from js_types.sched.usage import LeaseCost
from js_whole import WholeNodeConfig


def _whole_node() -> WholeNodeConfig:
    # Room to drain every worker at once: the caps are tested elsewhere.
    var config = WholeNodeConfig.dedicated(Optional[UInt64](UInt64(4)))
    config.max_draining = 4
    return config^


def _plain(rule: LoadConfig) -> Scheduler:
    var s = Scheduler(1)
    with_load_config(s, rule.copy())
    return s^


def _settings(rule: LoadConfig) -> Scheduler:
    var s = _plain(rule)
    with_whole_node(s, _whole_node())
    return s^


def _one_long_two_short(var s: Scheduler) raises -> Farm:
    """`a` holds two leases that may run a minute each, `b` one that may run an
    hour."""
    var f = Farm(s^)
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    _ = f.lease_on("b", secs(3_600))
    assert_equal(leases_held(f.s), 3)
    return f^


def _held(f: Farm, op: OperationId, name: String) -> Bool:
    var held = f.held_for(op)
    return Bool(held) and held.value() == w(name)


def _without_settings_the_worker_with_the_least_tail_is_held(rule: LoadConfig) raises:
    var f = _one_long_two_short(_plain(rule))
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def _without_settings_unknown_tails_fall_back_to_the_fewest_leases(rule: LoadConfig) raises:
    var f = Farm(_plain(rule))
    f.worker("a")
    _ = f.place_on("a", Optional[UInt64]())
    _ = f.place_on("a", Optional[UInt64]())
    f.worker("b")
    _ = f.place_on("b", Optional[UInt64]())
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def _without_settings_a_second_request_holds_nothing(rule: LoadConfig) raises:
    var f = _one_long_two_short(_plain(rule))
    var first = f.whole()
    var second = f.whole()
    assert_true(_held(f, first, "a"))
    assert_false(Bool(f.held_for(second)))


def _with_settings_the_worker_cheapest_to_drain_is_held(rule: LoadConfig) raises:
    var f = _one_long_two_short(_settings(rule))
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def _a_lease_with_no_wall_time_drains_last(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    _ = f.place_on("b", Optional[UInt64]())
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def _the_held_worker_moves_when_another_becomes_cheaper(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    var long = f.lease_on("b", secs(3_600))
    var short = f.lease_on("b", secs(30))
    assert_true(short.worker == w("b"))
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))
    f.finish(long)
    assert_equal(len(f.grants()), 0)
    assert_true(_held(f, whole, "b"))


def _a_second_request_holds_the_next_cheapest_worker(rule: LoadConfig) raises:
    var f = _one_long_two_short(_settings(rule))
    var first = f.whole()
    var second = f.whole()
    assert_true(_held(f, first, "a"))
    assert_true(_held(f, second, "b"))


def _the_end_bound_is_the_start_plus_the_wall_time(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.worker("b")
    _ = f.lease_on("b", secs(100))
    f.at(4_000)
    f.worker("a")
    _ = f.lease_on("a", secs(98))
    f.at(5_000)
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def _the_bound_counts_from_the_start_report_not_the_grant(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.worker("b")
    _ = f.lease_after(secs(100), 3_000)
    f.at(4_000)
    f.worker("a")
    _ = f.lease_on("a", secs(98))
    f.at(5_000)
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def _equal_bounds_hold_the_worker_with_fewer_leases(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    _ = f.lease_on("a", secs(60))
    f.worker("b")
    _ = f.lease_on("b", secs(60))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def _an_ended_lease_no_longer_counts(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.worker("a")
    _ = f.lease_on("a", secs(60))
    var long = f.lease_on("a", secs(3_600))
    f.worker("b")
    _ = f.lease_on("b", secs(120))
    _ = f.lease_on("b", secs(120))
    f.finish(long)
    f.at(1_000)
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def _a_lease_placed_in_the_round_counts(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.worker("a")
    _ = f.lease_on("a", secs(90))
    _ = f.lease_on("a", secs(90))
    f.worker("b")
    _ = f.lease_on("b", secs(60))
    f.next_n += 1
    var action = next_operation(f.s)
    set_max_wall(f.s, action, secs(3_600))
    f.submit(request(f.next_n, LeaseKind.Action))
    f.next_n += 1
    var whole = next_operation(f.s)
    f.submit(request(f.next_n, LeaseKind.WholeMachine))
    var grants = f.grants()
    assert_equal(len(grants), 1)
    assert_true(grants[0].operation == action)
    # The worker the action lands on is the dearer to drain; the other is held.
    var other = String("b") if grants[0].worker == w("a") else String("a")
    assert_true(_held(f, whole, other))


def _recovered(operation: UInt64, worker: String, seq: UInt64) -> Recovered:
    return Recovered(
        OperationId(operation),
        request(UInt8(Int(operation)), LeaseKind.Action),
        WaiterId(operation),
        Optional[RecoveredLease](RecoveredLease(LeaseId.new(7, seq), w(worker), Optional[LeaseCost]())),
        0,
        Optional[Fate](),
    )


def _recovered_leases_end_a_wall_time_after_the_recovery(rule: LoadConfig) raises:
    var s = _settings(rule)
    var ops = List[Recovered]()
    ops.append(_recovered(3, "a", 5))
    ops.append(_recovered(4, "a", 6))
    ops.append(_recovered(5, "b", 7))
    recover(s, 7, OperationId(10), 20, ops^)
    set_max_wall(s, OperationId(3), secs(60))
    set_max_wall(s, OperationId(4), secs(60))
    set_max_wall(s, OperationId(5), secs(3_600))
    var f = Farm(s^)
    f.now = 1_000
    f.worker("a")
    f.worker("b")
    f.next_n = 50
    var whole = f.whole()
    assert_true(_held(f, whole, "a"))


def _an_unrepresentable_wall_time_saturates_to_the_latest_end(rule: LoadConfig) raises:
    var f = Farm(_settings(rule))
    f.at(5_000)
    f.worker("a")
    _ = f.lease_on("a", UInt64.MAX)
    f.worker("b")
    _ = f.lease_on("b", secs(86_400))
    _ = f.lease_on("b", secs(86_400))
    var whole = f.whole()
    assert_true(_held(f, whole, "b"))


def test_without_settings_the_worker_with_the_least_tail_is_held() raises:
    for rule in rules():
        _without_settings_the_worker_with_the_least_tail_is_held(rule)


def test_without_settings_unknown_tails_fall_back_to_the_fewest_leases() raises:
    for rule in rules():
        _without_settings_unknown_tails_fall_back_to_the_fewest_leases(rule)


def test_without_settings_a_second_request_holds_nothing() raises:
    for rule in rules():
        _without_settings_a_second_request_holds_nothing(rule)


def test_with_settings_the_worker_cheapest_to_drain_is_held() raises:
    for rule in rules():
        _with_settings_the_worker_cheapest_to_drain_is_held(rule)


def test_a_lease_with_no_wall_time_drains_last() raises:
    for rule in rules():
        _a_lease_with_no_wall_time_drains_last(rule)


def test_the_held_worker_moves_when_another_becomes_cheaper() raises:
    for rule in rules():
        _the_held_worker_moves_when_another_becomes_cheaper(rule)


def test_a_second_request_holds_the_next_cheapest_worker() raises:
    for rule in rules():
        _a_second_request_holds_the_next_cheapest_worker(rule)


def test_the_end_bound_is_the_start_plus_the_wall_time() raises:
    for rule in rules():
        _the_end_bound_is_the_start_plus_the_wall_time(rule)


def test_the_bound_counts_from_the_start_report_not_the_grant() raises:
    for rule in rules():
        _the_bound_counts_from_the_start_report_not_the_grant(rule)


def test_equal_bounds_hold_the_worker_with_fewer_leases() raises:
    for rule in rules():
        _equal_bounds_hold_the_worker_with_fewer_leases(rule)


def test_an_ended_lease_no_longer_counts() raises:
    for rule in rules():
        _an_ended_lease_no_longer_counts(rule)


def test_a_lease_placed_in_the_round_counts() raises:
    for rule in rules():
        _a_lease_placed_in_the_round_counts(rule)


def test_recovered_leases_end_a_wall_time_after_the_recovery() raises:
    for rule in rules():
        _recovered_leases_end_a_wall_time_after_the_recovery(rule)


def test_an_unrepresentable_wall_time_saturates_to_the_latest_end() raises:
    for rule in rules():
        _an_unrepresentable_wall_time_saturates_to_the_latest_end(rule)


def main() raises:
    test_without_settings_the_worker_with_the_least_tail_is_held()
    test_without_settings_unknown_tails_fall_back_to_the_fewest_leases()
    test_without_settings_a_second_request_holds_nothing()
    test_with_settings_the_worker_cheapest_to_drain_is_held()
    test_a_lease_with_no_wall_time_drains_last()
    test_the_held_worker_moves_when_another_becomes_cheaper()
    test_a_second_request_holds_the_next_cheapest_worker()
    test_the_end_bound_is_the_start_plus_the_wall_time()
    test_the_bound_counts_from_the_start_report_not_the_grant()
    test_equal_bounds_hold_the_worker_with_fewer_leases()
    test_an_ended_lease_no_longer_counts()
    test_a_lease_placed_in_the_round_counts()
    test_recovered_leases_end_a_wall_time_after_the_recovery()
    test_an_unrepresentable_wall_time_saturates_to_the_latest_end()
    print("test_whole_node_order: PASS")
