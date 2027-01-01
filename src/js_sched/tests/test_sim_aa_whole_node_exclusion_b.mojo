# =============================================================================
# test_sim_aa_whole_node_exclusion_b.mojo: sim aa, the demand bound of sim a with the order of
# the workers and the hash of every lease against every worker changed.
#
# The port of the test the_demand_bound_of_sim_a_holds_for_any_order_and_hash of
# crates/js-sched/tests/sim_aa_whole_node_exclusion.rs. The first five tests, the
# exclusion of marked workers, are in test_sim_aa_whole_node_exclusion_a.mojo; the
# three order-and-hash tests are in test_sim_aa_whole_node_exclusion_b.mojo, _c.mojo
# and _d.mojo, one each.
#
# Differences from the Rust test: the model is `js_sched.testing_world`; the
# helpers are in `js_sched.testing_sim_aa`.
# =============================================================================

from std.testing import assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.testing_sim_aa import BOUND_88, light, names, single, three_nodes, wide, drain


def test_the_demand_bound_of_sim_a_holds_for_any_order_and_hash() raises:
    # Sim a over three 88-thread workers: the mixed workload of sim a, three times
    # over, with the workers registered in a different order and named differently
    # for each of twelve seeds. The demand on every worker stays within `1.47 C`, as
    # on one worker. The same bound is violated by the booked rule on the wide
    # population (the model can fail).
    for seed in range(1, 13):
        var order = List[String]()
        var world = three_nodes(LoadConfig(), UInt64(seed), order)
        for _ in range(4):
            _ = world.submit_many(90, wide())
            _ = world.submit_many(45, single())
            _ = world.submit_many(300, light())
        drain(world, 3_000)
        var busy = 0
        for name in order:
            if world.peak_demand(name) > 0:
                busy += 1
        assert_true(busy >= 2, "seed " + String(seed) + ": the load used " + String(busy) + " workers")
        for name in order:
            var peak = world.peak_demand(name)
            assert_true(peak <= BOUND_88, "seed " + String(seed) + ": " + name + " at " + String(peak))
    var booked_config = LoadConfig()
    booked_config.mode = PlacementLoad.Off
    var order = List[String]()
    var booked = three_nodes(booked_config, 1, order)
    _ = booked.submit_many(360, wide())
    booked.run(3)
    var worst = UInt64(0)
    for name in order:
        worst = max(worst, booked.peak_demand(name))
    assert_true(worst > BOUND_88, "the booked rule reached " + String(worst))


def main() raises:
    test_the_demand_bound_of_sim_a_holds_for_any_order_and_hash()
    print("test_sim_aa_whole_node_exclusion_: PASS")
