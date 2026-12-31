# =============================================================================
# test_sim_y_complementary_profiles.mojo: sim y, complementary profiles, scored
# minute by minute. Two 88-thread hosts, cap 96.8 cores. A runs 60 cores in
# minutes 0 to 4 (a busy phase of 0 to 2 dilated by 2) and 10 after; B runs a flat
# 30. The new lease has `p_bar` 32 cores: quiet charge 24 cores, 60 cores in the
# slots 5 to 15 (raw minutes 7 to 13, dilated). Exercises: the minute-by-minute
# residual; key 1.
#
# The port of crates/js-sched/tests/sim_y_complementary_profiles.rs: the tests
# the_lease_lands_on_the_host_with_the_idle_gap_not_the_one_idle_now,
# busy_minutes_moved_to_the_start_fail_the_predicate_on_a_and_land_on_b,
# the_same_area_charged_flat_lands_on_b_because_a_would_run_over_88_cores,
# with_key_1_constant_the_flat_lease_goes_to_the_fuller_host_that_does_not_fit,
# the_leftover_at_every_minute_of_the_life_counts_not_only_minute_0,
# the_leftover_is_squared_so_one_large_gap_costs_more_than_two_small_ones and
# a_gap_in_the_near_minutes_outweighs_a_slightly_larger_gap_in_the_far_ones.
#
# Differences from the Rust tests: the fake is `js_sched.testing_score_fake`,
# whose curves are lists of one value per slot where Rust gives a closure of the
# slot.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.load import SLOTS
from js_sched.scorer import Scorer
from js_sched.testing_score_fake import (
    CORES_88,
    Fake,
    Host,
    flat_slots,
    key_1_constant,
    pick,
    pick_with,
    slots_of,
    slots_until,
)

comptime MEMORY: UInt64 = 1 << 40
# Both hosts carry the same memory (87.5% of capacity) and the lease asks for
# none, so the memory leftover is the same everywhere and the CPU shape alone
# decides.
comptime MEMORY_LOAD: UInt64 = MEMORY // 8 * 7


def _a_load() -> List[UInt64]:
    return slots_until(60_000, 4, 10_000)


def _b_load() -> List[UInt64]:
    return flat_slots(30_000)


def _hosts(new: List[UInt64], life: UInt8) -> Fake:
    var a = Host.empty(CORES_88, MEMORY)
    a.set_mem_load(flat_slots(MEMORY_LOAD))
    a.set_cpu_load(_a_load())
    a.set_cpu_new(new)
    a.set_life(life)
    var b = Host.empty(CORES_88, MEMORY)
    b.set_mem_load(flat_slots(MEMORY_LOAD))
    b.set_cpu_load(_b_load())
    b.set_cpu_new(new)
    b.set_life(life)
    var fake = Fake(False)
    fake.add("a", a^)
    fake.add("b", b^)
    return fake^


def _curve() -> List[UInt64]:
    """The lease with its learned curve: quiet 24 cores, 60 cores in the slots
    5 to 15."""
    var out = List[UInt64]()
    for slot in range(SLOTS):
        if slot >= 5 and slot <= 15:
            out.append(60_000)
        else:
            out.append(24_000)
    return out^


def _shuffled_curve() -> List[UInt64]:
    """The same busy minutes moved to the slots 0 to 6."""
    return slots_until(60_000, 6, 24_000)


def _flat() -> List[UInt64]:
    """The same area charged flat: `p_bar` at every slot."""
    return flat_slots(32_000)


def _order(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def test_the_lease_lands_on_the_host_with_the_idle_gap_not_the_one_idle_now() raises:
    var fake = _hosts(_curve(), 16)
    # Both pass the predicate: A peaks at 84 cores, B at 90, the cap is 96.8.
    assert_true(fake.admits("a") and fake.admits("b"))
    var candidates = fake.admitted(_order("a", "b"))
    assert_equal(len(candidates), 2)
    # The previous rule looks at the load now: A 60, B 30. It picks B.
    assert_equal(fake.least_loaded_now(candidates), "b")
    # The score looks at every slot: B is 2 cores over 88 at the slots 5 to 15.
    assert_equal(pick(fake.copy(), candidates), "a")
    # Candidate order does not matter.
    var reversed = fake.admitted(_order("b", "a"))
    assert_equal(pick(fake.copy(), reversed), "a")


def test_busy_minutes_moved_to_the_start_fail_the_predicate_on_a_and_land_on_b() raises:
    var fake = _hosts(_shuffled_curve(), 7)
    # A is 60 + 60 = 120 cores at minute 0, above 96.8. B is 30 + 60 = 90.
    assert_false(fake.admits("a"))
    assert_true(fake.admits("b"))
    var candidates = fake.admitted(_order("a", "b"))
    assert_equal(len(candidates), 1)
    assert_equal(pick(fake.copy(), candidates), "b")


def test_the_same_area_charged_flat_lands_on_b_because_a_would_run_over_88_cores() raises:
    var fake = _hosts(_flat(), 1)
    # A is 60 + 32 = 92 cores (4.5% above 88, above the 1% tolerance), B is 62.
    # Both pass.
    assert_true(fake.admits("a") and fake.admits("b"))
    var candidates = fake.admitted(_order("a", "b"))
    assert_equal(len(candidates), 2)
    var scorer = Scorer.default()
    var choice = scorer.choose_among(fake.copy(), candidates)
    assert_true(Bool(choice), "a choice")
    assert_equal(choice.value().worker.as_str(), "b")
    assert_false(choice.value().slack_used, "B fits inside 100%")
    var key_a = scorer.key(fake.copy(), candidates[0])
    var key_b = scorer.key(fake.copy(), candidates[1])
    assert_true(key_a > key_b)


def test_with_key_1_constant_the_flat_lease_goes_to_the_fuller_host_that_does_not_fit() raises:
    # Control. Key 1 is the only thing that sees A's 92 cores: key 5 clamps the
    # leftover of an overfull slot to 0, so A looks like the perfect fit.
    var flat_case = _hosts(_flat(), 1)
    var candidates = flat_case.admitted(_order("a", "b"))
    assert_equal(pick(flat_case.copy(), candidates), "b")
    var constant = key_1_constant()
    assert_equal(pick_with(constant, flat_case.copy(), candidates), "a")

    # Where the lease fits inside 100% on A at every slot, key 5 alone also picks
    # A: key 1 is not what chose A there, it is what excludes B's slack in the
    # flat case above.
    var curve_case = _hosts(_curve(), 16)
    var curve_candidates = curve_case.admitted(_order("a", "b"))
    var constant2 = key_1_constant()
    assert_equal(pick_with(constant2, curve_case.copy(), curve_candidates), "a")


# ---- the shape alone: both hosts inside 100% at every slot, the same memory ----


def _leftover_host(life: UInt8, leftover: List[UInt64]) -> Host:
    var host = Host.empty(100_000, MEMORY)
    host.set_mem_load(flat_slots(MEMORY))
    var load = List[UInt64]()
    for slot in range(SLOTS):
        load.append(90_000 - leftover[slot] * 1_000)
    host.set_cpu_load(load^)
    host.set_cpu_new(flat_slots(10_000))
    host.set_life(life)
    return host^


def _shapes(life: UInt8, a: List[UInt64], b: List[UInt64]) raises -> Fake:
    """Two 100-core hosts with memory used to the last byte, so the memory
    leftover is 0 at every slot and the fit is the CPU leftover squared. The lease
    asks 10 cores at every slot and lives `life` minutes. `a` and `b` give the
    CPU left on each host after the lease at a slot, in cores."""
    var fake = Fake(False)
    fake.add("a", _leftover_host(life, a))
    fake.add("b", _leftover_host(life, b))
    # Both pass the predicate and neither is over 100% anywhere: key 1 is 0 for
    # both.
    assert_true(fake.admits("a") and fake.admits("b"))
    var candidates = fake.admitted(_order("a", "b"))
    var scorer = Scorer.default()
    var choice = scorer.choose_among(fake.copy(), candidates)
    assert_true(Bool(choice), "a choice")
    assert_false(choice.value().slack_used)
    return fake^


def _both_orders(fake: Fake) raises -> String:
    var forward = pick(fake.copy(), fake.admitted(_order("a", "b")))
    assert_equal(forward, pick(fake.copy(), fake.admitted(_order("b", "a"))))
    return forward


def test_the_leftover_at_every_minute_of_the_life_counts_not_only_minute_0() raises:
    # Leftovers over the three minutes of the life: A 10, 10, 40; B 2, 35, 35.
    # Minute 0 alone prefers B (2 against 10); over the life A is the tighter fit.
    var fake = _shapes(3, slots_of(10, 10, 40), slots_of(2, 35, 35, 40))
    assert_equal(_both_orders(fake), "a")


def test_the_leftover_is_squared_so_one_large_gap_costs_more_than_two_small_ones() raises:
    # Over two minutes A leaves 20 and 20, B leaves 0 and 40. Added up as they
    # are, B has the smaller sum (30 * 40 = 1,200 against 61 * 20 = 1,220,
    # weighted); squared, A's 24,400 is half of B's 48,000.
    var fake = _shapes(2, slots_of(20, 20, 40), slots_of(0, 40))
    assert_equal(_both_orders(fake), "a")


def test_a_gap_in_the_near_minutes_outweighs_a_slightly_larger_gap_in_the_far_ones() raises:
    # Thirty minutes of life. A leaves 30 in minutes 0 to 4 and nothing after; B
    # leaves 31 in minutes 25 to 29 and nothing before. Unweighted B's squares are
    # the larger sum (961 against 900 each); weighted by the minutes' distance A's
    # near gap is 145 against B's 20.
    var b = List[UInt64]()
    for slot in range(SLOTS):
        if slot >= 25 and slot < 30:
            b.append(31)
        else:
            b.append(0)
    var fake = _shapes(30, slots_until(30, 4, 0), b)
    assert_equal(_both_orders(fake), "b")


def main() raises:
    test_the_lease_lands_on_the_host_with_the_idle_gap_not_the_one_idle_now()
    test_busy_minutes_moved_to_the_start_fail_the_predicate_on_a_and_land_on_b()
    test_the_same_area_charged_flat_lands_on_b_because_a_would_run_over_88_cores()
    test_with_key_1_constant_the_flat_lease_goes_to_the_fuller_host_that_does_not_fit()
    test_the_leftover_at_every_minute_of_the_life_counts_not_only_minute_0()
    test_the_leftover_is_squared_so_one_large_gap_costs_more_than_two_small_ones()
    test_a_gap_in_the_near_minutes_outweighs_a_slightly_larger_gap_in_the_far_ones()
    print("test_sim_y_complementary_profiles: PASS")
