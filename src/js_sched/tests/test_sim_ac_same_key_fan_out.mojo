# =============================================================================
# test_sim_ac_same_key_fan_out.mojo: sim ac, same-key concentration. One fan-out
# submits 30 leases of one action key on a pool of six 88-thread hosts. The key
# has a learned curve (every lease the same: 4 cores and 1 GiB a minute for 5
# minutes), and its real demand is twice the prediction (`k = 2`, 8 cores a
# lease), with every lease starting in the same round. Best fit alone (key 5)
# packs a key's leases onto the fullest host, so a misprediction of the key lands
# on one host at once; key 4 moves a lease off a host once the key would pass its
# share of the host's CPU (`--placement-key-share`, 25% by default: 22 cores, five
# leases of 4). Exercises: key 4.
#
# The port of crates/js-sched/tests/sim_ac_same_key_fan_out.rs: the tests
# ac_a_fan_out_of_one_key_is_held_to_the_key_share_of_each_host and
# ac_control_with_a_key_share_of_100_percent_the_fan_out_packs_and_the_assertion_fails.
# Logical ticks only (a tick is a second); no assertion reads a clock.
#
# Differences from the Rust tests: the model is `js_sched.testing_world`, whose
# curves are the scheduler's own; the report lines of `report` are printed
# without the fixed decimals; the hosts' counts and p99 shares are lists in the
# order of `HOSTS`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.scheduler.view import load_counters
from js_sched.testing_load import Point
from js_sched.testing_world import GIB, Spec, World, ph1

comptime CORES: UInt64 = 88
# `C_cpu`, in millicores.
comptime C: UInt64 = CORES * 1_000
comptime FAN_OUT: UInt64 = 30
# The key's prediction and its curve, in millicores a lease.
comptime PREDICTED: UInt64 = 4_000
# The real demand: `k = 2`.
comptime REAL: UInt64 = 2 * PREDICTED
# Five minutes.
comptime TICKS: UInt64 = 300


def _hosts() -> List[String]:
    var out = List[String]()
    out.append("a")
    out.append("b")
    out.append("c")
    out.append("d")
    out.append("e")
    out.append("f")
    return out^


def _warm(cpu_millis: UInt64) -> Prediction:
    return Prediction(cpu_millis=cpu_millis, memory_bytes=GIB, cold=False, life_minutes=5)


def _leaf() -> Spec:
    """A lease of the fan-out: it books and is predicted at 4 cores and really
    asks 8."""
    var spec = Spec.flat("fan", REAL, TICKS, _warm(PREDICTED))
    spec.key = Optional[String]("fan")
    spec.request_cpu = PREDICTED
    spec.mem = ph1(TICKS, GIB)
    return spec^


struct _Spread(Copyable, Movable):
    """What the fan-out did on each host."""

    # The leases of the key each host holds, by host.
    var leases: List[UInt64]
    # The 99th percentile of the ground-truth CPU / `C` of each host over the
    # fan-out's run.
    var p99: List[Float64]
    var killed: UInt64
    var concentrated_choices: UInt64
    var profile_cpu: UInt64

    def __init__(out self):
        self.leases = List[UInt64]()
        self.p99 = List[Float64]()
        self.killed = 0
        self.concentrated_choices = 0
        self.profile_cpu = 0

    def key_millis(self, host: Int) -> UInt64:
        """The predicted cores of the key on host number `host`, in
        millicores."""
        return self.leases[host] * PREDICTED


def _sort(mut values: List[UInt64]):
    for i in range(1, len(values)):
        var v = values[i]
        var j = i
        while j > 0 and values[j - 1] > v:
            values[j] = values[j - 1]
            j -= 1
        values[j] = v


def _fan_out(key_share_percent: UInt32) raises -> _Spread:
    """The fan-out on the pool under `key_share_percent`."""
    var config = LoadConfig()
    config.key_share_percent = key_share_percent
    var world = World(config)
    var hosts = _hosts()
    for host in hosts:
        world.linux(host, CORES, 512)
    var points = List[Point]()
    for _ in range(5):
        points.append(Point(4_000, GIB))
    world.set_curve("fan", points, 5)
    world.set_life("fan", 5)
    # Two readings in: every host has measured, and all are equal on keys 1 to 3.
    world.run(10)
    # One operation each: a fan-out's leaves are not joined into one run.
    var leaf = _leaf()
    for _ in range(Int(FAN_OUT)):
        _ = world.submit_unjoined(leaf)
    var at = world.tick
    world.step()
    var started = 0
    var leases = List[UInt64]()
    for _ in range(len(hosts)):
        leases.append(0)
    for s in world.starts:
        if s.class_ == "fan":
            started += 1
            assert_equal(s.tick, at, "start-aligned")
            var found = False
            for h in range(len(hosts)):
                if hosts[h] == s.node:
                    leases[h] += 1
                    found = True
            assert_true(found, "a host of the pool")
    assert_equal(UInt64(started), FAN_OUT, "the fan-out in one round")
    var counters = load_counters(world.s)
    # The ground-truth demand of each host at every tick of the fan-out's run (the
    # first tick's sharing has happened in the step above).
    var demand = List[List[UInt64]]()
    for host in hosts:
        var first = List[UInt64]()
        first.append(world.demand_on(host))
        demand.append(first^)
    while world.stat("fan").finished + world.stat("fan").killed < FAN_OUT:
        assert_true(world.tick < at + 2 * TICKS, "the fan-out ends: " + world.stats_text())
        for h in range(len(hosts)):
            demand[h].append(world.demand_on(hosts[h]))
        world.step()
    var out = _Spread()
    out.leases = leases^
    for h in range(len(hosts)):
        _sort(demand[h])
        var i = (len(demand[h]) * 99 + 99) // 100 - 1
        out.p99.append(Float64(demand[h][i]) / Float64(C))
    out.killed = world.stat("fan").killed
    out.concentrated_choices = counters.chose_concentrated
    out.profile_cpu = counters.profile_cpu
    return out^


def _within_share(spread: _Spread, share_percent: UInt64) -> Bool:
    """Whether no host holds more than `share_percent` of its CPU of the key
    while another host (all are equal on keys 1 to 3 here) holds less."""
    var share = C * share_percent // 100
    var over = False
    var under = False
    for h in range(6):
        if spread.key_millis(h) > share:
            over = True
        if spread.key_millis(h) < share:
            under = True
    return not (over and under)


def _report(name: String, spread: _Spread):
    var hosts = _hosts()
    for h in range(6):
        print(
            "sim ac " + name + ": host " + hosts[h] + ": " + String(spread.leases[h]),
            "leases of the key, p99 CPU/C",
            spread.p99[h],
        )
    print("sim ac " + name + ": " + String(spread.killed) + " killed")


def test_ac_a_fan_out_of_one_key_is_held_to_the_key_share_of_each_host() raises:
    # Sim ac. Catches: key 4 missing or not updated within a round, so that the fit
    # packs the fan-out onto the fullest hosts. Under the default share of 25%
    # every host takes five leases (20 cores; a sixth would make 24, above 22) and
    # none is above the share while another is below; at `k = 2` each host runs at
    # 40 cores, a p99 of 0.45 C, at most the key share times `k` (0.5 C), and
    # nothing is killed. No placement had to take a host past the share, and every
    # lease was charged by its curve.
    var spread = _fan_out(25)
    _report("share 25%", spread)
    assert_true(_within_share(spread, 25))
    for h in range(6):
        assert_equal(spread.leases[h], UInt64(5))
    for h in range(6):
        assert_true(spread.p99[h] <= 0.5, "host " + _hosts()[h] + " p99 CPU/C " + String(spread.p99[h]))
    assert_equal(spread.killed, UInt64(0))
    assert_equal(spread.concentrated_choices, UInt64(0))
    assert_equal(spread.profile_cpu, FAN_OUT)


def test_ac_control_with_a_key_share_of_100_percent_the_fan_out_packs_and_the_assertion_fails() raises:
    # Control: with `--placement-key-share=100` key 4 never prefers another host,
    # the fit packs the key onto the fullest host up to the pack limit (eleven
    # leases, 44 cores of 88), and the assertion above fails: a host holds more
    # than 25% of its CPU of the key while another holds less, and at `k = 2` it
    # runs at its cores (p99 1.0 C, above 0.5).
    var spread = _fan_out(100)
    _report("share 100%", spread)
    assert_false(_within_share(spread, 25))
    var most = 0
    for h in range(6):
        if spread.leases[h] > spread.leases[most]:
            most = h
    assert_true(spread.leases[most] > 5)
    assert_true(spread.p99[most] > 0.5, "host " + _hosts()[most] + " p99 CPU/C " + String(spread.p99[most]))
    assert_equal(spread.killed, UInt64(0))


def main() raises:
    test_ac_a_fan_out_of_one_key_is_held_to_the_key_share_of_each_host()
    test_ac_control_with_a_key_share_of_100_percent_the_fan_out_packs_and_the_assertion_fails()
    print("test_sim_ac_same_key_fan_out: PASS")
