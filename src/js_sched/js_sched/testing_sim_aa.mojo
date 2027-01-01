# =============================================================================
# testing_sim_aa.mojo: what the order-and-hash tests of sim aa share: the
# generator, the shuffled worker names, the light predictions, the drain loop
# and the CPU bounds.
#
# The port of the helpers of crates/js-sched/tests/sim_aa_whole_node_exclusion.rs
# (`Rng`, `names`, `light_warm`, `drain`, `cpu_bound`, `wide`, `single`, `light`,
# `three_nodes`).
#
# Differences from the Rust helpers: the model is `js_sched.testing_world`; `Rng`
# is the xorshift64* generator with wrapping arithmetic; a pool of `Spec` values
# is a list.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import Prediction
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


def host_name(i: Int) -> String:
    """The name of the worker at `i` in the pool."""
    if i < 10:
        return "host-0" + String(i)
    return "host-" + String(i)


def names(seed: UInt64, count: Int) -> List[String]:
    """`count` worker names drawn from a pool of twelve by `seed`, in a shuffled
    order: the order the workers register in, and (the hash taking the name) the
    scores of equal workers, both differ by seed."""
    var rng = Rng((seed * UInt64(0x9E3779B97F4A7C15)) | 1)
    var pool = List[String]()
    for i in range(12):
        pool.append(host_name(i))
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


def light_warm(cpu_millis: UInt64, memory_bytes: UInt64) -> Prediction:
    """A warm, one-minute prediction."""
    return Prediction(cpu_millis=cpu_millis, memory_bytes=memory_bytes, cold=False, life_minutes=1)


def drain(mut world: World, max: Int) raises:
    """Steps `world` until every action finished; it raises after `max` ticks."""
    var done = False
    for _ in range(max):
        if not done:
            world.step()
            done = world.all_finished()
    assert_true(done, "not drained in " + String(max) + " ticks: " + world.stats_text())


# The sim a bound for an 88-thread node in millicores: `1.47 C`.
comptime BOUND_88: UInt64 = 129_067


def cpu_bound(num: UInt64, den: UInt64, cores: UInt64, n_c: UInt64, a_cores: UInt64) -> UInt64:
    """The `h` bound for a 16-thread node: `(r k / f) (1 + s) C + n_c A` in
    millicores, `r k / f` being `num / den`."""
    var top = num * 1_100 * cores * 1_000
    var bottom = den * 1_000
    return (top + bottom - 1) // bottom + n_c * a_cores * 1_000


def wide() -> Spec:
    """The wide action of sim a."""
    return Spec.flat("wide", 1_500, 60, light_warm(2_000, GIB))


def single() -> Spec:
    """The single-thread action of sim a."""
    return Spec.flat("single", 1_000, 200, light_warm(1_000, GIB))


def light() -> Spec:
    """The light action of sim a."""
    return Spec.flat("light", 300, 8, light_warm(500, GIB // 4))


def three_nodes(config: LoadConfig, seed: UInt64, mut order: List[String]) raises -> World:
    """Three 88-thread workers named by `seed`; `order` gets their names."""
    order = names(seed, 3)
    var world = World(config)
    for name in order:
        world.linux(name, 88, 512)
    return world^
