# =============================================================================
# test_sim_aa_whole_node_exclusion_d.mojo: sim aa, the rise bound of sim h with the order of
# the workers and the hash of every lease against every worker changed.
#
# The port of the test the_rise_bound_of_sim_h_holds_for_any_order_and_hash of
# crates/js-sched/tests/sim_aa_whole_node_exclusion.rs. The first five tests, the
# exclusion of marked workers, are in test_sim_aa_whole_node_exclusion_a.mojo; the
# three order-and-hash tests are in test_sim_aa_whole_node_exclusion_b.mojo, _c.mojo
# and _d.mojo, one each.
#
# Differences from the Rust test: the model is `js_sched.testing_world`; the
# helpers are in `js_sched.testing_sim_aa`.
# =============================================================================

from std.testing import assert_true

from js_sched.admission.config import LoadConfig
from js_sched.testing_sim_aa import cpu_bound, light_warm, names
from js_sched.testing_world import Phase, Spec, World, ph2


def test_the_rise_bound_of_sim_h_holds_for_any_order_and_hash() raises:
    # Sim h (rise) over two 16-thread workers, for twelve seeds: ten leases
    # predicted at two cores wake to four after 20 ticks; more are queued while they
    # idle and after. No worker is asked for more than `(r k / f) (1 + s) C + n_c A`
    # of demand.
    for seed in range(1, 13):
        var order = names(UInt64(seed), 2)
        var world = World(LoadConfig())
        for name in order:
            world.linux(name, 16, 64)
        var phase = Spec.flat("phase", 0, 0, light_warm(2_000, 0))
        phase.demand = ph2(20, 0, 100, 4_000)
        phase.mem = List[Phase]()
        phase.mem.append(Phase(120, 0))
        _ = world.submit_many(10, phase)
        world.run(21)
        var late = Spec.flat("late", 2_000, 300, light_warm(2_000, 0))
        _ = world.submit_many(20, late)
        world.run(60)
        var bound = cpu_bound(2, 1, 16, 2, 4)
        for name in order:
            var peak = world.peak_demand(name)
            assert_true(peak <= bound, "seed " + String(seed) + ": " + name + " at " + String(peak))


def main() raises:
    test_the_rise_bound_of_sim_h_holds_for_any_order_and_hash()
    print("test_sim_aa_whole_node_exclusion_: PASS")
