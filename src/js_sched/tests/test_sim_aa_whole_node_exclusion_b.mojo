# =============================================================================
# test_sim_aa_whole_node_exclusion_b.mojo: sim aa, the demand bounds of sims a and
# h with the order of the workers and the hash of every lease against every worker
# changed.
#
# The port of the last three tests of
# crates/js-sched/tests/sim_aa_whole_node_exclusion.rs:
# the_demand_bound_of_sim_a_holds_for_any_order_and_hash,
# the_idle_prelude_bound_of_sim_h_holds_for_any_order_and_hash and
# the_rise_bound_of_sim_h_holds_for_any_order_and_hash. The first five tests, the
# exclusion of marked workers, are in test_sim_aa_whole_node_exclusion_a.mojo.
#
# Differences from the Rust tests: the model is `js_sched.testing_world`; `Rng` is
# the xorshift64* generator with wrapping arithmetic; a pool of `Spec` values is
# a list.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import Prediction
from js_sched.scheduler.view import load_view
from js_sched.testing_load import GIB, w
from js_sched.testing_world import Phase, Spec, World, ph2


struct Rng:
    """A small deterministic generator (xorshift64*), so a seed replays."""

    var state: UInt64

    def __init__(out self, state: UInt64):
        """The generator at `state`."""
        self.state = state

    def next(mut self) -> UInt64:
        """The next draw."""
        self.state ^= self.state >> 12
        self.state ^= self.state << 25
        self.state ^= self.state >> 27
        return self.state * UInt64(0x2545F4914F6CDD1D)

    def below(mut self, n: Int) -> Int:
        """A draw below `n`."""
        return Int(self.next() % UInt64(n))


def _host_name(i: Int) -> String:
    if i < 10:
        return "host-0" + String(i)
    return "host-" + String(i)


def _names(seed: UInt64, count: Int) -> List[String]:
    """`count` worker names drawn from a pool of twelve by `seed`, in a shuffled
    order: the order the workers register in, and (the hash taking the name) the
    scores of equal workers, both differ by seed."""
    var rng = Rng((seed * UInt64(0x9E3779B97F4A7C15)) | 1)
    var pool = List[String]()
    for i in range(12):
        pool.append(_host_name(i))
    var i = len(pool) - 1
    while i >= 1:
        var j = rng.below(i + 1)
        var tmp = pool[i]
        pool[i] = pool[j]
        pool[j] = tmp^
        i -= 1
    var out = List[String]()
    for k in range(count):
        out.append(pool[k])
    return out^


def _light_warm(cpu_millis: UInt64, memory_bytes: UInt64) -> Prediction:
    return Prediction(cpu_millis=cpu_millis, memory_bytes=memory_bytes, cold=False, life_minutes=1)


def _drain(mut world: World, max: Int) raises:
    for _ in range(max):
        world.step()
        if world.all_finished():
            return
    raise Error("not drained in " + String(max) + " ticks: " + world.stats_text())


# The sim a bound for an 88-thread node in millicores: `1.47 C`.
comptime BOUND_88: UInt64 = 129_067


def _cpu_bound(num: UInt64, den: UInt64, cores: UInt64, n_c: UInt64, a_cores: UInt64) -> UInt64:
    """The `h` bound for a 16-thread node: `(r k / f) (1 + s) C + n_c A` in
    millicores, `r k / f` being `num / den`."""
    var top = num * 1_100 * cores * 1_000
    var bottom = den * 1_000
    return (top + bottom - 1) // bottom + n_c * a_cores * 1_000


def _wide() -> Spec:
    return Spec.flat("wide", 1_500, 60, _light_warm(2_000, GIB))


def _single() -> Spec:
    return Spec.flat("single", 1_000, 200, _light_warm(1_000, GIB))


def _light() -> Spec:
    return Spec.flat("light", 300, 8, _light_warm(500, GIB // 4))


def _three_nodes(config: LoadConfig, seed: UInt64, mut order: List[String]) raises -> World:
    order = _names(seed, 3)
    var world = World(config)
    for name in order:
        world.linux(name, 88, 512)
    return world^


def test_the_demand_bound_of_sim_a_holds_for_any_order_and_hash() raises:
    # Sim a over three 88-thread workers: the mixed workload of sim a, three times
    # over, with the workers registered in a different order and named differently
    # for each of twelve seeds. The demand on every worker stays within `1.47 C`, as
    # on one worker. The same bound is violated by the booked rule on the wide
    # population (the model can fail).
    for seed in range(1, 13):
        var order = List[String]()
        var world = _three_nodes(LoadConfig(), UInt64(seed), order)
        for _ in range(4):
            _ = world.submit_many(90, _wide())
            _ = world.submit_many(45, _single())
            _ = world.submit_many(300, _light())
        _drain(world, 3_000)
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
    var booked = _three_nodes(booked_config, 1, order)
    _ = booked.submit_many(360, _wide())
    booked.run(3)
    var worst = UInt64(0)
    for name in order:
        worst = max(worst, booked.peak_demand(name))
    assert_true(worst > BOUND_88, "the booked rule reached " + String(worst))


def test_the_idle_prelude_bound_of_sim_h_holds_for_any_order_and_hash() raises:
    # Sim h (idle prelude) over two 16-thread workers, for twelve seeds of order and
    # names: 120 sleepers (a core predicted, idle 40 ticks, then four cores) are
    # admitted batch after batch while the earlier ones idle, at most 24 on a
    # worker, the covered charge of each worker never below `f` of its covered
    # predictions, and the demand on each worker stays within `(r k / f) (1 + s) C +
    # n_c A`.
    for seed in range(1, 13):
        var order = _names(UInt64(seed), 2)
        var world = World(LoadConfig())
        for name in order:
            world.linux(name, 16, 64)
        var sleeper = Spec.flat("sleeper", 0, 0, _light_warm(1_000, 0))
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
        var bound = _cpu_bound(4, 1, 16, 2, 4)
        for name in order:
            var peak = world.peak_demand(name)
            assert_true(peak <= bound, "seed " + String(seed) + ": " + name + " at " + String(peak))


def test_the_rise_bound_of_sim_h_holds_for_any_order_and_hash() raises:
    # Sim h (rise) over two 16-thread workers, for twelve seeds: ten leases
    # predicted at two cores wake to four after 20 ticks; more are queued while they
    # idle and after. No worker is asked for more than `(r k / f) (1 + s) C + n_c A`
    # of demand.
    for seed in range(1, 13):
        var order = _names(UInt64(seed), 2)
        var world = World(LoadConfig())
        for name in order:
            world.linux(name, 16, 64)
        var phase = Spec.flat("phase", 0, 0, _light_warm(2_000, 0))
        phase.demand = ph2(20, 0, 100, 4_000)
        phase.mem = List[Phase]()
        phase.mem.append(Phase(120, 0))
        _ = world.submit_many(10, phase)
        world.run(21)
        var late = Spec.flat("late", 2_000, 300, _light_warm(2_000, 0))
        _ = world.submit_many(20, late)
        world.run(60)
        var bound = _cpu_bound(2, 1, 16, 2, 4)
        for name in order:
            var peak = world.peak_demand(name)
            assert_true(peak <= bound, "seed " + String(seed) + ": " + name + " at " + String(peak))


def main() raises:
    test_the_demand_bound_of_sim_a_holds_for_any_order_and_hash()
    test_the_idle_prelude_bound_of_sim_h_holds_for_any_order_and_hash()
    test_the_rise_bound_of_sim_h_holds_for_any_order_and_hash()
    print("test_sim_aa_whole_node_exclusion_b: PASS")
