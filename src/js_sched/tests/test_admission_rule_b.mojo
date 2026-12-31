# =============================================================================
# test_admission_rule_b.mojo: the flat load predicate through the scheduler's
# public inputs, the second half: readings dropped, a new session, the cold cap,
# the cost a lease is charged, VMs, the lease cap and the leases a reading covers.
#
# The port of the last nineteen tests of crates/js-sched/tests/admission_rule.rs
# under their Rust names: a_reading_out_of_order_is_dropped_and_two_in_a_row_are_
# needed_again, implausible_readings_are_dropped,
# a_new_session_forgets_the_readings_and_keeps_the_leases,
# cold_leases_are_capped_per_worker_per_window,
# a_cold_lease_refused_for_cpu_is_blocked_not_deferred,
# a_cost_above_the_node_is_clamped_to_it,
# a_retry_up_the_ladder_is_charged_at_the_rung,
# a_retry_is_scored_with_the_cold_miss_factor,
# a_first_run_that_would_pack_a_host_past_the_limit_goes_to_the_empty_one,
# a_vm_is_added_to_every_sum, the_lease_cap_still_holds,
# a_request_larger_than_the_worker_still_waits,
# an_action_at_the_whole_hosts_memory_still_runs_alone,
# a_request_without_a_prediction_is_charged_its_cores_and_no_memory,
# a_reading_never_covers_a_vm,
# a_worker_without_capacity_has_nothing_to_be_implausible_against,
# with_no_slack_a_worker_at_exactly_its_cores_admits_and_one_milli_over_does_not,
# covered_leases_are_charged_all_of_their_predicted_cores_by_default and
# covered_leases_are_those_the_newest_reading_lists_and_not_those_placed_inside_
# its_window. The first eighteen are in test_admission_rule_a.mojo.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load` and the
# helpers `js_sched.testing_rule`; a loop over cases is a private `def` called for
# each case; the scheduler's methods are free functions of `js_sched.scheduler.*`;
# the leases a worker covers are a sorted list.
#
# Catches: a reading out of order accepted; figures no worker could produce
# believed; the readings of an earlier session carried into a new one; no cap on
# cold leases, or a cap that counts warm ones or never rolls over; a cost not
# clamped to the worker; the three memory figures overloaded; a rerun up the
# ladder scored with the warm miss factor; a VM left out of the sums or covered by
# a reading; the lease cap dropped; a covered lease charged below its prediction.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import NodeCaps
from js_sched.admission.config import LoadConfig
from js_sched.input import Event
from js_sched.admission.counters import LoadCounters
from js_sched.ordered import set_of
from js_sched.scheduler.view import (
    covered_leases,
    lease_cost,
    load_counters,
    queued_len,
)
from js_sched.testing_load import (
    GIB,
    W_MS,
    Rig,
    caps,
    cold,
    leases,
    w,
    warm,
)
from js_sched.testing_rule import (
    cost_of,
    fill,
    holds,
    measured,
    node,
    view,
)
from js_types.sched import (
    Failure,
    LeaseId,
    LeaseKind,
    Outcome,
    Resources,
    StartLease,
)
from js_types.sched.usage import LeaseCost


def _vm_caps() raises -> NodeCaps:
    var drivers = List[String]()
    drivers.append("container")
    drivers.append("vm")
    return caps("container").with_drivers(drivers)


def _submit_vm(mut r: Rig, cpu_millis: UInt64, memory: UInt64) raises:
    """Submits a VM of `cpu_millis` and `memory` that takes one VM slot."""
    var vm = r.request(LeaseKind.Vm, cpu_millis, memory)
    vm.resources = vm.resources.with_vms(1)
    _ = r.submit(vm^)


def _charged(
    r: Rig,
    start: StartLease,
    cpu: UInt64,
    memory: UInt64,
    limit: UInt64,
    retry: Bool,
) raises:
    """Asserts that `start`'s lease is charged exactly these figures, not cold."""
    var got = cost_of(r, start)
    assert_true(Bool(got))
    assert_true(
        got.value()
        == LeaseCost(
            cpu_millis=cpu,
            memory_bytes=memory,
            limit_bytes=limit,
            cold=False,
            retry=retry,
            key_hash=0,
        )
    )


def test_a_reading_out_of_order_is_dropped_and_two_in_a_row_are_needed_again() raises:
    var m = measured(1_000, GIB)
    var again = m.r.reading("a", 1_000, GIB, m.held.copy())
    var old = again.copy()
    old.seq = 1
    _ = m.r.beat("a", Optional(old^))
    assert_true(view(m.r, "a").fallback)
    assert_equal(load_counters(m.r.s).readings_dropped, UInt64(1))
    # The next is a baseline: no window yet.
    m.r.ms += W_MS
    _ = m.r.beat("a", Optional(again^))
    var v = view(m.r, "a")
    assert_true(v.fallback)
    assert_false(Bool(v.measured_cpu_millis))
    m.r.window("a", 1_000, GIB, m.held)
    assert_false(view(m.r, "a").fallback)


def test_implausible_readings_are_dropped() raises:
    var m = measured(32_000, GIB)
    # Exactly four times the cores.
    assert_false(view(m.r, "a").fallback)
    m.r.window("a", 32_001, GIB, m.held)
    assert_true(view(m.r, "a").fallback)
    assert_equal(load_counters(m.r.s).readings_dropped, UInt64(1))

    var n = measured(1_000, 128 * GIB)
    # Exactly four times the memory.
    assert_false(view(n.r, "a").fallback)
    n.r.window("a", 1_000, 128 * GIB + 1, n.held)
    assert_true(view(n.r, "a").fallback)

    var r = Rig.on()
    r.up("a", node())
    r.window("a", 0, 128 * GIB + 1, List[LeaseId]())
    var expected = LoadCounters()
    expected.readings_dropped = 1
    assert_true(load_counters(r.s) == expected)


def test_a_new_session_forgets_the_readings_and_keeps_the_leases() raises:
    var m = measured(1_000, GIB)
    m.r.up("a", node())
    var v = view(m.r, "a")
    assert_true(v.fallback)
    assert_equal(v.predicted_cpu_millis, UInt64(4_000))
    m.r.window("a", 1_000, GIB, List[LeaseId]())
    m.r.window("a", 1_000, GIB, List[LeaseId]())
    assert_false(view(m.r, "a").fallback)


def test_cold_leases_are_capped_per_worker_per_window() raises:
    var r = Rig.on()
    r.up("big", Resources.new(88_000, 512 * GIB))
    for _ in range(10):
        _ = r.action(2_000, 4 * GIB, Optional(cold(2_000, 4 * GIB)))
    assert_equal(len(r.tick()), 3)
    assert_equal(view(r, "big").cold_this_window, UInt32(3))
    var c = load_counters(r.s)
    assert_equal(c.admitted_cold, UInt64(3))
    assert_equal(c.cold_deferred, UInt64(7))
    assert_equal(c.blocked, UInt64(7))
    r.ms = W_MS - 1
    assert_equal(len(r.tick()), 0)  # still the first window
    _ = r.action(500, 4 * GIB, Optional(warm(500, GIB)))
    assert_equal(len(r.tick()), 1)  # a warm lease is not capped
    r.ms = W_MS
    assert_equal(len(r.tick()), 3)  # the next window
    assert_equal(view(r, "big").cold_this_window, UInt32(3))
    assert_equal(load_counters(r.s).admitted_cold, UInt64(6))


def test_a_cold_lease_refused_for_cpu_is_blocked_not_deferred() raises:
    var config = LoadConfig()
    config.cold_per_window = Optional[UInt32](100)
    var r = Rig(config)
    r.up("a", node())
    for _ in range(6):
        _ = r.action(2_000, 4 * GIB, Optional(cold(2_000, 0)))
    assert_equal(len(r.tick()), 4)  # 8800 of 2000
    var c = load_counters(r.s)
    assert_equal(c.blocked, UInt64(1))
    assert_equal(c.cold_deferred, UInt64(0))


def test_a_cost_above_the_node_is_clamped_to_it() raises:
    var r = Rig.on()
    r.up("a", node())
    _ = r.action(8_000, 8 * GIB, Optional(warm(128_000, 100 * GIB)))
    var starts = r.tick()
    assert_equal(len(starts), 1)
    _charged(r, starts[0], 8_000, 32 * GIB, 8 * GIB, False)
    _ = r.action(250, 8 * GIB, Optional(warm(250, GIB)))
    assert_equal(len(r.tick()), 0)  # no memory left beside it


def test_a_retry_up_the_ladder_is_charged_at_the_rung() raises:
    var r = Rig.on()
    r.up("a", Resources.new(8_000, 64 * GIB))
    _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 2 * GIB)))
    var round_one = r.tick()
    var first = round_one[0].copy()
    _charged(r, first, 1_000, 2 * GIB, 4 * GIB, False)
    r.end(first, Outcome.Failed(Failure.OutOfMemory()))
    r.ms += 1_000
    var round_two = r.tick()
    var second = round_two[0].copy()
    _charged(r, second, 1_000, 16 * GIB, 16 * GIB, True)
    # The first lease is gone.
    assert_false(Bool(lease_cost(r.s, first.lease)))


def _where_16_gib_goes(retry: Bool, config: LoadConfig) raises -> String:
    """Where a lease charged 16 GiB goes: `a` (64 GiB) already holds 40 GiB, `b`
    (128 GiB) is empty. With `retry` the lease is the rerun of one that ran out of
    memory; without, it is a first run predicted at 16 GiB."""
    var r = Rig(config)
    r.up("a", Resources.new(8_000, 64 * GIB))
    r.up("b", Resources.new(8_000, 128 * GIB))
    _ = r.feed(Event.Cordon(w("b")))
    _ = r.action(1_000, 40 * GIB, Optional(warm(1_000, 40 * GIB)))
    assert_equal(len(r.tick()), 1)
    _ = r.feed(Event.Uncordon(w("b")))
    var lease: StartLease
    if retry:
        _ = r.action(1_000, 4 * GIB, Optional(warm(1_000, 2 * GIB)))
        var round_one = r.tick()
        var first = round_one[0].copy()
        r.end(first, Outcome.Failed(Failure.OutOfMemory()))
        r.ms += 1_000
        var round_two = r.tick()
        lease = round_two[0].copy()
    else:
        _ = r.action(1_000, 16 * GIB, Optional(warm(1_000, 16 * GIB)))
        var round_one = r.tick()
        lease = round_one[0].copy()
    var cost = cost_of(r, lease)
    assert_true(Bool(cost))
    assert_equal(cost.value().memory_bytes, 16 * GIB)
    assert_equal(cost.value().retry, retry)
    return lease.worker.as_str()


def test_a_retry_is_scored_with_the_cold_miss_factor() raises:
    # The pack limit is lifted to 1.0x: this test is about key 2 (the miss
    # factor), and `a` with the lease booked is at 0.875 of its memory, past the
    # default 0.5.
    var config = LoadConfig()
    config.pack_limit_permille = 1_000
    assert_equal(_where_16_gib_goes(False, config), "a")
    assert_equal(_where_16_gib_goes(True, config), "b")


def test_a_first_run_that_would_pack_a_host_past_the_limit_goes_to_the_empty_one() raises:
    assert_equal(_where_16_gib_goes(False, LoadConfig()), "b")
    assert_equal(_where_16_gib_goes(True, LoadConfig()), "b")


def test_a_vm_is_added_to_every_sum() raises:
    var r = Rig.on()
    r.up_with("a", node().with_vms(2), _vm_caps())
    r.baseline("a")
    _submit_vm(r, 4_000, 16 * GIB)
    assert_equal(len(r.tick()), 1)
    var v = view(r, "a")
    assert_equal(v.vm_cpu_millis, UInt64(4_000))
    assert_equal(v.vm_memory_bytes, 16 * GIB)
    assert_equal(v.left_cpu_millis, UInt64(4_000))
    assert_equal(v.left_memory_bytes, 16 * GIB)
    assert_equal(len(fill(r, 20, warm(250, GIB))), 16)


def test_the_lease_cap_still_holds() raises:
    var r = Rig.on()
    r.up("a", node().with_lease_cap(2))
    assert_equal(len(fill(r, 5, warm(250, 0))), 2)


def test_a_request_larger_than_the_worker_still_waits() raises:
    var r = Rig.on()
    r.up("a", node())
    _ = r.action(64_000, GIB, Optional(warm(250, 0)))
    assert_equal(len(r.tick()), 0)
    assert_equal(queued_len(r.s), 1)


def test_an_action_at_the_whole_hosts_memory_still_runs_alone() raises:
    var r = Rig.on()
    r.up("a", node())
    _ = fill(r, 1, warm(250, 0))
    _ = r.action(1_000, 32 * GIB, Optional(warm(250, 0)))
    assert_equal(len(r.tick()), 0)  # a lease is on the worker


def test_a_request_without_a_prediction_is_charged_its_cores_and_no_memory() raises:
    var r = Rig.on()
    r.up("a", node())
    for _ in range(4):
        _ = r.action(2_000, 16 * GIB)
    var starts = r.tick()
    assert_equal(len(starts), 4)  # 16 GiB limits four times over 32 GiB
    _charged(r, starts[0], 2_000, 0, 16 * GIB, False)
    _ = r.action(2_000, GIB)
    assert_equal(len(r.tick()), 0)  # 8000 and 2000 of 8800


def test_a_reading_never_covers_a_vm() raises:
    var r = Rig.on()
    r.up_with("a", node().with_vms(2), _vm_caps())
    _submit_vm(r, 4_000, 16 * GIB)
    var held = leases(r.tick())
    assert_equal(len(held), 1)
    r.window("a", 0, 0, held)
    r.window("a", 0, 0, held)
    var v = view(r, "a")
    assert_false(v.fallback)
    assert_equal(v.vm_cpu_millis, UInt64(4_000))
    assert_equal(v.vm_memory_bytes, 16 * GIB)
    assert_equal(v.predicted_cpu_millis, UInt64(0))
    assert_equal(v.uncovered_cpu_millis, UInt64(0))
    assert_equal(v.left_cpu_millis, UInt64(4_000))


def test_a_worker_without_capacity_has_nothing_to_be_implausible_against() raises:
    var r = Rig.on()
    r.up("z", Resources.new(0, 0))
    r.window("z", 50_000, UInt64.MAX >> 1, List[LeaseId]())
    r.window("z", 50_000, UInt64.MAX >> 1, List[LeaseId]())
    var v = view(r, "z")
    assert_false(v.fallback)
    assert_true(holds(v.measured_cpu_millis, UInt32(50_000)))
    var c = load_counters(r.s)
    assert_equal(c.readings_accepted, UInt64(2))
    assert_equal(c.readings_dropped, UInt64(0))


def _at_exactly_its_cores(last: UInt64, admitted: Bool) raises:
    var config = LoadConfig()
    config.s_cpu_permille = 0
    var r = Rig(config)
    r.up("a", node())
    r.baseline("a")
    assert_equal(len(fill(r, 7, warm(1_000, 0))), 7)
    _ = r.action(1_000, GIB, Optional(warm(last, 0)))
    var expected = 0
    if admitted:
        expected = 1
    assert_equal(len(leases(r.tick())), expected)


def test_with_no_slack_a_worker_at_exactly_its_cores_admits_and_one_milli_over_does_not() raises:
    _at_exactly_its_cores(1_000, True)
    _at_exactly_its_cores(1_001, False)


def _covered_charge(last: UInt64, admitted: Bool) raises:
    var r = Rig.on()
    r.up("a", node())
    var held = fill(r, 8, warm(1_000, 0))
    assert_equal(len(held), 8)
    r.window("a", 0, 0, held)
    r.window("a", 2_000, GIB, held)
    assert_equal(view(r, "a").left_cpu_millis, UInt64(8_000))
    _ = r.action(1_000, GIB, Optional(warm(last, 0)))
    var expected = 0
    if admitted:
        expected = 1
    assert_equal(len(leases(r.tick())), expected)


def test_covered_leases_are_charged_all_of_their_predicted_cores_by_default() raises:
    _covered_charge(800, True)
    _covered_charge(801, False)


def test_covered_leases_are_those_the_newest_reading_lists_and_not_those_placed_inside_its_window() raises:
    var r = Rig.on()
    var none = List[LeaseId]()
    # Unknown.
    assert_true(covered_leases(r.s, w("a")) == none)
    r.up("a", node())
    # No lease.
    assert_true(covered_leases(r.s, w("a")) == none)
    r.baseline("a")
    var first = fill(r, 2, warm(500, 0))
    assert_equal(len(first), 2)
    # Not listed.
    assert_true(covered_leases(r.s, w("a")) == none)
    r.window("a", 1_000, 0, first)
    # Listed.
    assert_true(covered_leases(r.s, w("a")) == set_of(first))
    var second = fill(r, 2, warm(500, 0))
    assert_equal(len(second), 2)
    # Placed after it.
    assert_true(covered_leases(r.s, w("a")) == set_of(first))
    r.window("a", 1_000, 0, first)
    # Not listed again.
    assert_true(covered_leases(r.s, w("a")) == set_of(first))
    var all = first.copy()
    for lease in second:
        all.append(lease)
    r.window("a", 1_000, 0, all)
    # All four listed.
    assert_true(covered_leases(r.s, w("a")) == set_of(all))
    r.window("a", 1_000, 0, List[LeaseId]())
    # None listed.
    assert_true(covered_leases(r.s, w("a")) == none)


def main() raises:
    test_a_reading_out_of_order_is_dropped_and_two_in_a_row_are_needed_again()
    test_implausible_readings_are_dropped()
    test_a_new_session_forgets_the_readings_and_keeps_the_leases()
    test_cold_leases_are_capped_per_worker_per_window()
    test_a_cold_lease_refused_for_cpu_is_blocked_not_deferred()
    test_a_cost_above_the_node_is_clamped_to_it()
    test_a_retry_up_the_ladder_is_charged_at_the_rung()
    test_a_retry_is_scored_with_the_cold_miss_factor()
    test_a_first_run_that_would_pack_a_host_past_the_limit_goes_to_the_empty_one()
    test_a_vm_is_added_to_every_sum()
    test_the_lease_cap_still_holds()
    test_a_request_larger_than_the_worker_still_waits()
    test_an_action_at_the_whole_hosts_memory_still_runs_alone()
    test_a_request_without_a_prediction_is_charged_its_cores_and_no_memory()
    test_a_reading_never_covers_a_vm()
    test_a_worker_without_capacity_has_nothing_to_be_implausible_against()
    test_with_no_slack_a_worker_at_exactly_its_cores_admits_and_one_milli_over_does_not()
    test_covered_leases_are_charged_all_of_their_predicted_cores_by_default()
    test_covered_leases_are_those_the_newest_reading_lists_and_not_those_placed_inside_its_window()
    print("test_admission_rule_b: PASS")
