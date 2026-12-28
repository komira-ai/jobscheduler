# =============================================================================
# test_cloud_spend.mojo: what the scaler lets a cloud bill, measured from the
# cloud's side: the cap that is too small for one launch, the cap that fits
# exactly one, a pool in plan mode that makes no call, the overrun of demand
# that never pauses without `max_age`, and the bounds `max_age` gives with and
# without leases.
#
# The port of the other six tests of crates/js-scaler/tests/cloud_spend.rs (the
# bound over random outcomes is in test_cloud_spend_bound.mojo). The elastic
# fake keeps its own bill from its own launch and release times, so these tests
# can fail on an accounting bug in the scaler.
#
# Catches: a cap that lets a launch through when its least cost does not fit,
# a cap off by one at the edge, a plan mode that launches when demand is large,
# after a list failure or with a stale cooldown, a machine that outlives its
# `max_age` by more than the derivation allows, and a lease that does not hold
# a retired host.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic_fake import Bill, Billing, Call
from js_scaler import Blocked, LaunchMode, MINUTE_NS
from js_scaler.testing_cloud import DAY_MS, Rng, Sim, pool_name
from js_scaler.testing_spend import (
    DAYS,
    LATENCY_MINUTES,
    aged,
    capped,
    day_bound,
    fault,
    run_within,
)


# (ported)
def test_a_day_cap_below_the_least_cost_of_a_launch_launches_nothing() raises:
    var pool = capped()
    pool.max_spend_per_day = 14
    var sim = Sim(pool^, Billing.Lambda)
    sim.waiting = 2
    sim.run(3 * 60)
    assert_equal(sim.acquires(), 0)
    assert_equal(sim.fake.launched(), 0)
    assert_true(sim.is_blocked(Blocked.MaxSpendDay))
    assert_true(sim.fake.bill() == Bill())


# (ported)
def test_a_day_cap_equal_to_the_least_cost_of_a_launch_allows_exactly_one() raises:
    var pool = capped()
    pool.max_spend_per_day = 15
    var sim = Sim(pool^, Billing.Lambda)
    sim.waiting = 2
    sim.run(3 * 60)
    assert_equal(sim.fake.launched(), 1)
    assert_true(sim.is_blocked(Blocked.MaxSpendDay))


def _plan_seed(seed: UInt64) raises -> Int:
    var rng = Rng(UInt64(0xA11CE) + seed)
    var plan = capped()
    plan.launch = LaunchMode.Plan
    var sim = Sim(plan^, Billing.Lambda)
    var list_run: UInt64 = 0
    var would_have_launched = 0
    for _ in range(24 * 60):
        sim.waiting = Int(rng.below(6))
        var step = fault(rng, list_run, 3)
        sim.fake.script_forever(Call.List, step)
        _ = sim.tick()
        would_have_launched += len(sim.rig.state.plan)
    assert_equal(sim.sent, 0)
    assert_equal(sim.fake.count(Call.Acquire), 0)
    assert_equal(sim.fake.count(Call.Release), 0)
    assert_equal(sim.fake.launched(), 0)
    return would_have_launched


# (ported)
def test_a_pool_in_plan_mode_makes_zero_create_calls_through_the_cloud() raises:
    var would_have_launched = 0
    for seed in range(16):
        would_have_launched += _plan_seed(UInt64(seed))
    assert_true(would_have_launched > 100)


# (ported)
def test_demand_that_never_pauses_bills_past_the_day_cap_without_max_age() raises:
    var settings = capped()
    var bound = day_bound(settings, LATENCY_MINUTES)
    var sim = Sim(settings^, Billing.Lambda)
    sim.waiting = 2
    sim.run(2 * 24 * 60)
    var now = sim.clock.now_ms()
    var day = sim.fake.bill_between(now - DAY_MS, now).cents_up()
    assert_equal(len(sim.fake.running()), 2)
    assert_equal(day, UInt64(2 * 24 * 60))
    assert_true(day > bound)


# (ported)
def test_with_max_age_demand_that_never_pauses_bills_within_the_cap_plus_the_age_bound() raises:
    var settings = aged(60, 30)
    var sim = Sim(settings.copy(), Billing.Lambda)
    sim.waiting = 2
    var seen = run_within(sim, settings, (60 + 4) * 60000)
    assert_true(sim.fake.launched() > 4)
    assert_true(seen.capped)
    assert_true(seen.longest > UInt128(60 * 60000))


# (ported)
def test_with_max_age_and_leases_a_machine_lives_until_its_lease_ends_and_the_bill_follows() raises:
    var settings = aged(60, 50)
    var sim = Sim(settings.copy(), Billing.Lambda)
    sim.consumers = 2
    sim.lease_wall = Optional[UInt64](50 * 60000)
    var life = UInt64(60 + 50 + 5)
    assert_true(life * MINUTE_NS <= settings.lifetime().value())
    var seen = run_within(sim, settings, life * 60000)
    assert_true(sim.fake.launched() > 4)
    assert_true(seen.capped)
    assert_true(seen.longest > UInt128((60 + 4) * 60000))


def main() raises:
    test_a_day_cap_below_the_least_cost_of_a_launch_launches_nothing()
    print("test_a_day_cap_below_the_least_cost_of_a_launch_launches_nothing: PASS")
    test_a_day_cap_equal_to_the_least_cost_of_a_launch_allows_exactly_one()
    print("test_a_day_cap_equal_to_the_least_cost_of_a_launch_allows_exactly_one: PASS")
    test_a_pool_in_plan_mode_makes_zero_create_calls_through_the_cloud()
    print("test_a_pool_in_plan_mode_makes_zero_create_calls_through_the_cloud: PASS")
    test_demand_that_never_pauses_bills_past_the_day_cap_without_max_age()
    print("test_demand_that_never_pauses_bills_past_the_day_cap_without_max_age: PASS")
    test_with_max_age_demand_that_never_pauses_bills_within_the_cap_plus_the_age_bound()
    print("test_with_max_age_demand_that_never_pauses_bills_within_the_cap_plus_the_age_bound: PASS")
    test_with_max_age_and_leases_a_machine_lives_until_its_lease_ends_and_the_bill_follows()
    print("test_with_max_age_and_leases_a_machine_lives_until_its_lease_ends_and_the_bill_follows: PASS")
