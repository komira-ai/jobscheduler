# =============================================================================
# test_admission_rule_a.mojo: the flat load predicate through the scheduler's
# public inputs, the first half: how a worker is charged with and without a
# reading, the floor, the memory term, and what a reading must be to be
# believed.
#
# The port of the first eighteen tests of crates/js-sched/tests/admission_rule.rs
# under their Rust names: a_worker_without_a_window_is_admitted_by_the_sum_of_
# predicted_costs, a_worker_never_measured_charges_each_lease_at_least_a_core,
# a_worker_that_has_measured_keeps_the_sub_core_charge_when_stale,
# a_lease_landing_exactly_on_the_cpu_limit_is_admitted_and_one_milli_over_is_not,
# the_fallback_memory_sum_leaves_the_working_set_out,
# a_reading_replaces_the_sum_but_not_below_the_floor, the_floor_is_rounded_up,
# a_rise_is_believed_at_once_and_a_fall_after_two_windows,
# leases_a_reading_does_not_cover_carry_their_full_cost,
# predicted_memory_is_held_to_the_end,
# a_working_set_above_the_predictions_raises_memory_with_its_file_pages_capped,
# an_uncovered_lease_adds_to_the_working_set,
# retained_page_cache_does_not_stop_an_idle_node_from_admitting,
# file_pages_beside_a_small_lease_count_for_a_bounded_share,
# the_memory_slack_is_the_configured_one, a_reading_is_stale_after_three_windows,
# a_cpu_limited_cgroup_is_the_fallback and
# a_cpu_limited_worker_is_counted_apart_from_the_other_fallbacks. The rest are in
# test_admission_rule_b.mojo.
#
# Differences from the Rust tests: the rig is `js_sched.testing_load` and the
# helpers `js_sched.testing_rule`; a loop over cases and a closure of a test are
# a loop and a private `def`; the scheduler's methods are free functions of
# `js_sched.scheduler.*`; a figure read from an `Optional` is compared with
# `holds`.
#
# Catches: a worker with no window admitted by the booked rule or by no rule; the
# floor kept after a worker has measured, rounded down, or applied to the
# measured term; the CPU limit read as exclusive; the working set added to the
# fallback's memory sum; a rise not believed at once or a fall believed at once;
# leases a reading does not cover not carrying their full cost; predicted memory
# decaying with the measurement; file pages not capped; a reading used past its
# age; the CPU-limited fallback not told apart from the others.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.scheduler.view import (
    fallback_workers,
    lease_cost,
    load_counters,
)
from js_sched.testing_load import GIB, W_MS, Rig, leases, w, warm
from js_sched.testing_rule import fill, holds, measured, node, view
from js_types.sched import LeaseId


def test_a_worker_without_a_window_is_admitted_by_the_sum_of_predicted_costs() raises:
    var r = Rig.on()
    r.up("a", node())
    r.baseline("a")
    var placed = fill(r, 20, warm(500, 0))
    assert_equal(len(placed), 17)
    var v = view(r, "a")
    assert_true(v.fallback)
    assert_equal(v.predicted_cpu_millis, UInt64(8_500))
    assert_equal(v.left_cpu_millis, UInt64(8_500))  # each lease is charged once
    assert_false(Bool(v.measured_cpu_millis))
    assert_equal(fallback_workers(r.s), 1)
    var c = load_counters(r.s)
    assert_equal(c.admitted, UInt64(17))
    assert_equal(c.admitted_fallback, UInt64(17))
    assert_equal(c.admitted_cold, UInt64(0))
    # The 18th is blocked and holds the worker: the two behind it are not tried
    # there.
    assert_equal(c.blocked, UInt64(1))
    assert_equal(c.cold_deferred, UInt64(0))


def test_a_worker_never_measured_charges_each_lease_at_least_a_core() raises:
    var r = Rig.on()
    r.up("a", node())
    var placed = fill(r, 20, warm(500, 0))
    assert_equal(len(placed), 8)
    var v = view(r, "a")
    assert_true(v.fallback)
    assert_equal(v.left_cpu_millis, UInt64(8_000))
    assert_equal(v.predicted_cpu_millis, UInt64(4_000))  # the sums hold the estimates
    var cost = lease_cost(r.s, placed[0])
    assert_true(Bool(cost))
    assert_equal(cost.value().cpu_millis, UInt64(500))
    # A lease above the floor is charged what it is.
    var big = Rig.on()
    big.up("a", node())
    _ = big.action(2_500, 8 * GIB, Optional(warm(2_500, 0)))
    assert_equal(len(leases(big.tick())), 1)
    assert_equal(view(big, "a").left_cpu_millis, UInt64(2_500))


def test_a_worker_that_has_measured_keeps_the_sub_core_charge_when_stale() raises:
    var m = measured(1_000, GIB)
    m.r.ms += 3 * W_MS + 1
    _ = m.r.tick()
    var v = view(m.r, "a")
    assert_true(v.fallback)
    assert_equal(v.left_cpu_millis, UInt64(4_000))
    # 4000 + 9 * 500 of 8800.
    assert_equal(len(fill(m.r, 20, warm(500, 0))), 9)

    var light = Rig.on()
    light.up("a", node())
    light.baseline("a")
    assert_equal(len(fill(light, 40, warm(250, 0))), 35)
    assert_equal(view(light, "a").left_cpu_millis, UInt64(8_750))


def _lands_on_the_cpu_limit(last: UInt64, admitted: Bool) raises:
    var r = Rig.on()
    r.up("a", node())
    r.baseline("a")
    assert_equal(len(fill(r, 17, warm(500, 0))), 17)
    _ = r.action(1_000, GIB, Optional(warm(last, 0)))
    var expected = 0
    if admitted:
        expected = 1
    assert_equal(len(leases(r.tick())), expected)


def test_a_lease_landing_exactly_on_the_cpu_limit_is_admitted_and_one_milli_over_is_not() raises:
    _lands_on_the_cpu_limit(300, True)
    _lands_on_the_cpu_limit(301, False)


def test_the_fallback_memory_sum_leaves_the_working_set_out() raises:
    var m = measured(1_000, 30 * GIB)
    # Fresh, the working set counts.
    assert_true(view(m.r, "a").left_memory_bytes >= 30 * GIB)
    m.r.ms += 3 * W_MS + 1
    _ = m.r.tick()
    var v = view(m.r, "a")
    assert_true(v.fallback)
    assert_equal(v.left_memory_bytes, UInt64(0))
    _ = m.r.action(500, 4 * GIB, Optional(warm(500, 4 * GIB)))
    assert_equal(len(leases(m.r.tick())), 1)


def test_a_reading_replaces_the_sum_but_not_below_the_floor() raises:
    var m = measured(1_000, GIB)
    var v = view(m.r, "a")
    assert_false(v.fallback)
    assert_true(holds(v.measured_cpu_millis, UInt32(1_000)))
    assert_equal(v.left_cpu_millis, UInt64(4_000))
    assert_equal(v.predicted_cpu_millis, UInt64(4_000))
    assert_equal(v.uncovered_cpu_millis, UInt64(0))
    assert_equal(fallback_workers(m.r.s), 0)
    assert_equal(len(fill(m.r, 20, warm(500, 0))), 9)
    var c = load_counters(m.r.s)
    assert_equal(c.readings_accepted, UInt64(2))
    assert_equal(c.readings_dropped, UInt64(0))
    # The baseline gives no window; the second reading's window is under the
    # floor.
    assert_equal(c.floor_windows, UInt64(1))
    assert_equal(c.floor_binds, UInt64(1))


def test_the_floor_is_rounded_up() raises:
    var config = LoadConfig()
    config.cpu_floor_permille = 750
    var r = Rig(config)
    r.up("a", node())
    var held = fill(r, 3, warm(250, 0))
    r.window("a", 0, 0, held)
    r.window("a", 0, 0, held)
    assert_equal(view(r, "a").left_cpu_millis, UInt64(563))


def test_a_rise_is_believed_at_once_and_a_fall_after_two_windows() raises:
    var m = measured(6_000, GIB)
    assert_equal(view(m.r, "a").left_cpu_millis, UInt64(6_000))
    m.r.window("a", 1_000, GIB, m.held)
    var v = view(m.r, "a")
    assert_true(holds(v.measured_cpu_millis, UInt32(6_000)))
    assert_equal(v.left_cpu_millis, UInt64(6_000))
    m.r.window("a", 1_000, GIB, m.held)
    v = view(m.r, "a")
    assert_true(holds(v.measured_cpu_millis, UInt32(1_000)))
    assert_equal(v.left_cpu_millis, UInt64(4_000))


def test_leases_a_reading_does_not_cover_carry_their_full_cost() raises:
    var m = measured(6_000, GIB)
    var fresh = fill(m.r, 4, warm(500, 0))
    assert_equal(len(fresh), 4)
    var v = view(m.r, "a")
    assert_equal(v.uncovered_cpu_millis, UInt64(2_000))
    assert_equal(v.left_cpu_millis, UInt64(8_000))
    for lease in fresh:
        m.held.append(lease)
    m.r.window("a", 6_000, GIB, m.held)
    v = view(m.r, "a")
    assert_equal(v.uncovered_cpu_millis, UInt64(0))
    assert_equal(v.left_cpu_millis, UInt64(6_000))


def test_predicted_memory_is_held_to_the_end() raises:
    var r = Rig.on()
    r.up("a", node())
    var held = fill(r, 12, warm(250, 4 * GIB))
    assert_equal(len(held), 8)  # 32 GiB of 4 GiB
    r.window("a", 0, GIB, held)
    r.window("a", 0, GIB, held)
    var v = view(r, "a")
    assert_equal(v.left_memory_bytes, 32 * GIB)
    assert_true(holds(v.working_set_bytes, GIB))
    assert_equal(len(fill(r, 1, warm(250, 4 * GIB))), 0)
    assert_true(load_counters(r.s).blocked >= 1)


def _left_with_file_pages(working_set: UInt64, file: UInt64) raises -> UInt64:
    var r = Rig.on()
    r.up("a", node())
    var held = fill(r, 4, warm(250, 2 * GIB))
    r.window_file("a", 0, working_set, file, held)
    r.window_file("a", 0, working_set, file, held)
    return view(r, "a").left_memory_bytes


def test_a_working_set_above_the_predictions_raises_memory_with_its_file_pages_capped() raises:
    assert_equal(_left_with_file_pages(12 * GIB, 0), 12 * GIB)
    assert_equal(_left_with_file_pages(30 * GIB, 20 * GIB), 18 * GIB)
    assert_equal(_left_with_file_pages(30 * GIB, 6 * GIB), 30 * GIB)
    # Exactly the share.
    assert_equal(_left_with_file_pages(30 * GIB, 8 * GIB), 30 * GIB)
    assert_equal(_left_with_file_pages(30 * GIB, 8 * GIB + 1), 30 * GIB - 1)


def test_an_uncovered_lease_adds_to_the_working_set() raises:
    var r = Rig.on()
    r.up("a", node())
    var held = fill(r, 4, warm(250, 2 * GIB))
    r.window("a", 0, 12 * GIB, held)
    r.window("a", 0, 12 * GIB, held)
    assert_equal(len(fill(r, 1, warm(250, 4 * GIB))), 1)
    var v = view(r, "a")
    assert_equal(v.uncovered_memory_bytes, 4 * GIB)
    assert_equal(v.left_memory_bytes, 16 * GIB)


def test_retained_page_cache_does_not_stop_an_idle_node_from_admitting() raises:
    var r = Rig.on()
    r.up("a", node())
    r.window_file("a", 0, 35 * GIB, 35 * GIB, List[LeaseId]())
    r.window_file("a", 0, 35 * GIB, 35 * GIB, List[LeaseId]())
    var v = view(r, "a")
    assert_false(v.fallback)
    assert_true(holds(v.working_set_bytes, 35 * GIB))
    assert_equal(v.left_memory_bytes, UInt64(0))
    # As large as the node.
    assert_equal(len(fill(r, 1, warm(250, 32 * GIB))), 1)


def _beside_file_pages(memory: UInt64) raises -> Int:
    var r = Rig.on()
    r.up("a", node())
    var held = fill(r, 1, warm(250, GIB))
    r.window_file("a", 0, 35 * GIB, 35 * GIB, held)
    r.window_file("a", 0, 35 * GIB, 35 * GIB, held)
    assert_equal(view(r, "a").left_memory_bytes, 8 * GIB)
    _ = r.action(1_000, 8 * GIB, Optional(warm(250, memory)))
    return len(r.tick())


def test_file_pages_beside_a_small_lease_count_for_a_bounded_share() raises:
    assert_equal(_beside_file_pages(24 * GIB), 1)
    assert_equal(_beside_file_pages(25 * GIB), 0)


def test_the_memory_slack_is_the_configured_one() raises:
    var config = LoadConfig()
    config.s_mem_permille = 250
    config.flat_memory_slack_permille = Optional[UInt32](250)
    var r = Rig(config)
    r.up("a", node())
    r.baseline("a")
    assert_equal(len(fill(r, 12, warm(250, 4 * GIB))), 10)


def test_a_reading_is_stale_after_three_windows() raises:
    var m = measured(1_000, GIB)
    m.r.ms += 3 * W_MS
    _ = m.r.tick()
    assert_false(view(m.r, "a").fallback)
    m.r.ms += 1
    _ = m.r.tick()
    var v = view(m.r, "a")
    assert_true(v.fallback)
    assert_equal(v.left_cpu_millis, UInt64(4_000))  # the sum of predicted costs
    assert_equal(fallback_workers(m.r.s), 1)


def test_a_cpu_limited_cgroup_is_the_fallback() raises:
    var m = measured(1_000, GIB)
    var limited = m.r.reading("a", 1_000, GIB, m.held.copy())
    limited.actions_cpu_limited = True
    m.r.ms += W_MS
    _ = m.r.beat("a", Optional(limited^))
    assert_true(view(m.r, "a").fallback)
    m.r.window("a", 1_000, GIB, m.held)
    assert_false(view(m.r, "a").fallback)


def test_a_cpu_limited_worker_is_counted_apart_from_the_other_fallbacks() raises:
    var m = measured(1_000, GIB)
    assert_equal(load_counters(m.r.s).fallback_cpu_limited, UInt64(0))
    var limited = m.r.reading("a", 1_000, GIB, m.held.copy())
    limited.actions_cpu_limited = True
    m.r.ms += W_MS
    _ = m.r.beat("a", Optional(limited^))
    assert_equal(fallback_workers(m.r.s), 1)
    assert_equal(load_counters(m.r.s).fallback_cpu_limited, UInt64(1))
    m.r.window("a", 1_000, GIB, m.held)
    assert_equal(load_counters(m.r.s).fallback_cpu_limited, UInt64(0))

    # A second node, never measured, and a third gone silent: fallbacks, not
    # counted.
    m.r.up("new", node())
    m.r.up("stale", node())
    m.r.baseline("stale")
    m.r.window("stale", 0, 0, List[LeaseId]())
    m.r.ms += 4 * W_MS
    m.r.window("a", 1_000, GIB, m.held)
    _ = m.r.tick()
    assert_equal(fallback_workers(m.r.s), 2)
    assert_equal(load_counters(m.r.s).fallback_cpu_limited, UInt64(0))

    # A limited node that is lost is not counted.
    m.r.up("gone", node())
    m.r.baseline("gone")
    var gone = m.r.reading("gone", 0, 0, List[LeaseId]())
    gone.actions_cpu_limited = True
    _ = m.r.beat("gone", Optional(gone^))
    assert_equal(load_counters(m.r.s).fallback_cpu_limited, UInt64(1))
    m.r.ms += 10 * 60 * 1_000
    m.r.window("a", 1_000, GIB, m.held)
    assert_equal(load_counters(m.r.s).fallback_cpu_limited, UInt64(0))

    # The booked rule charges nobody by measurement, so there is no fallback to
    # count.
    var config = LoadConfig()
    config.mode = PlacementLoad.Off
    var shadow = Rig(config)
    shadow.up("a", node())
    shadow.baseline("a")
    var shadowed = shadow.reading("a", 0, 0, List[LeaseId]())
    shadowed.actions_cpu_limited = True
    shadow.ms += W_MS
    _ = shadow.beat("a", Optional(shadowed^))
    assert_equal(load_counters(shadow.s).fallback_cpu_limited, UInt64(0))


def main() raises:
    test_a_worker_without_a_window_is_admitted_by_the_sum_of_predicted_costs()
    test_a_worker_never_measured_charges_each_lease_at_least_a_core()
    test_a_worker_that_has_measured_keeps_the_sub_core_charge_when_stale()
    test_a_lease_landing_exactly_on_the_cpu_limit_is_admitted_and_one_milli_over_is_not()
    test_the_fallback_memory_sum_leaves_the_working_set_out()
    test_a_reading_replaces_the_sum_but_not_below_the_floor()
    test_the_floor_is_rounded_up()
    test_a_rise_is_believed_at_once_and_a_fall_after_two_windows()
    test_leases_a_reading_does_not_cover_carry_their_full_cost()
    test_predicted_memory_is_held_to_the_end()
    test_a_working_set_above_the_predictions_raises_memory_with_its_file_pages_capped()
    test_an_uncovered_lease_adds_to_the_working_set()
    test_retained_page_cache_does_not_stop_an_idle_node_from_admitting()
    test_file_pages_beside_a_small_lease_count_for_a_bounded_share()
    test_the_memory_slack_is_the_configured_one()
    test_a_reading_is_stale_after_three_windows()
    test_a_cpu_limited_cgroup_is_the_fallback()
    test_a_cpu_limited_worker_is_counted_apart_from_the_other_fallbacks()
    print("test_admission_rule_a: PASS")
