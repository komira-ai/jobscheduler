# =============================================================================
# test_sim_aa_whole_node_exclusion_c.mojo: sim aa, the idle prelude bound of sim h with the order of
# the workers and the hash of every lease against every worker changed.
#
# The port of the test the_idle_prelude_bound_of_sim_h_holds_for_any_order_and_hash of
# crates/js-sched/tests/sim_aa_whole_node_exclusion.rs. The first five tests, the
# exclusion of marked workers, are in test_sim_aa_whole_node_exclusion_a.mojo; the
# three order-and-hash tests are in test_sim_aa_whole_node_exclusion_b.mojo, _c.mojo
# and _d.mojo, one each.
#
# Differences from the Rust test: the model is `js_sched.testing_world`; the
# helpers are in `js_sched.testing_sim_aa`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.scheduler.view import load_view
from js_sched.testing_load import w
from js_sched.testing_sim_aa import cpu_bound, light_warm, names
from js_sched.testing_world import Phase, Spec, World, ph2


def test_the_idle_prelude_bound_of_sim_h_holds_for_any_order_and_hash() raises:
    # Sim h (idle prelude) over two 16-thread workers, for twelve seeds of order and
    # names: 120 sleepers (a core predicted, idle 40 ticks, then four cores) are
    # admitted batch after batch while the earlier ones idle, at most 24 on a
    # worker, the covered charge of each worker never below `f` of its covered
    # predictions, and the demand on each worker stays within `(r k / f) (1 + s) C +
    # n_c A`.
    for seed in range(1, 13):
        var order = names(UInt64(seed), 2)
        var world = World(LoadConfig())
        for name in order:
            world.linux(name, 16, 64)
        var sleeper = Spec.flat("sleeper", 0, 0, light_warm(1_000, 0))
        sleeper.demand = ph2(40, 0, 60, 4_000)
        sleeper.mem = List[Phase]()
        sleeper.mem.append(Phase(100, 0))
        _ = world.submit_many(120, sleeper)
        var floor_held = True
        for _ in range(39):
            world.step()
            for name in order:
                var view = load_view(world.s, w(name)).value().copy()
                if not view.fallback:
                    var covered = view.predicted_cpu_millis - view.uncovered_cpu_millis
                    floor_held = floor_held and view.left_cpu_millis >= covered * 3 // 4
        assert_true(floor_held, "seed " + String(seed) + ": the covered charge fell below the floor")
        var admitted = world.stat("sleeper").started
        world.run(30)
        assert_equal(world.stat("sleeper").started, admitted, "seed " + String(seed))
        assert_true(admitted <= 48, "seed " + String(seed) + ": " + String(admitted))
        var bound = cpu_bound(4, 1, 16, 2, 4)
        for name in order:
            var peak = world.peak_demand(name)
            assert_true(peak <= bound, "seed " + String(seed) + ": " + name + " at " + String(peak))


def main() raises:
    test_the_idle_prelude_bound_of_sim_h_holds_for_any_order_and_hash()
    print("test_sim_aa_whole_node_exclusion_: PASS")
