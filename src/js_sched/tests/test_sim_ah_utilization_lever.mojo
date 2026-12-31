# =============================================================================
# test_sim_ah_utilization_lever.mojo: sim ah, the utilization lever. The pool's
# ground-truth per-run means are drawn from the lognormal of the design's
# Utilization section (median / P90 = 0.75, `sigma = 0.2245`) and every run is
# predicted at the distribution's P90. Admitted at that prediction, a host whose
# predicted load is held at 100% of `C` runs at about `E[k] = 0.77 C`, the model's
# p99 of `k` (actual over predicted) is about 1.26, and no placement is planned
# above `(1 + s_cpu) C`. This checks the arithmetic of the model, not the farm.
# Exercises: the percentile setting (predicted at the median instead, the same pool
# runs at about `C`).
#
# The draws are a fixed sequence (SplitMix64 and Box-Muller from a constant seed),
# so the sim replays exactly. Time is the model's logical ticks; no assertion reads
# a clock.
#
# The port of crates/js-sched/tests/sim_ah_utilization_lever.rs: the tests
# the_draws_are_the_lognormal_of_the_utilization_section,
# ah_admitted_at_the_p90_a_host_held_at_c_runs_at_about_0_77_c,
# ah_at_the_default_slack_nothing_is_planned_above_1_1_c and
# ah_control_predicted_at_the_median_the_same_pool_runs_at_about_c.
#
# Differences from the Rust tests: the model is `js_sched.testing_world`; a run's
# `k`, its mean over its prediction, is ordered through the means (the same order:
# the prediction is one number); a float is rounded to an integer by adding a half
# and truncating, as the figures are positive; the figures of `report` are printed
# without fixed decimals.
# =============================================================================

from std.math import cos, exp, log, sqrt
from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.scheduler.view import load_view, queued_len
from js_sched.testing_load import w
from js_sched.testing_world import GIB, Spec, World

# The pool: four 88-thread hosts.
comptime CORES: UInt64 = 88
# `C`, in millicores.
comptime C: UInt64 = CORES * 1_000
# Runs drawn; 50 rounds of the pool's 88 concurrent runs at the P90.
comptime RUNS: Int = 4_400
# Every run lasts four windows at its own mean (it is never slowed: see the
# tests).
comptime RUN_TICKS: UInt64 = 20
# The spread of the log of a key's per-run mean: median / P90 = 0.75.
comptime SIGMA: Float64 = 0.2245
# The 90th percentile of the standard normal.
comptime Z90: Float64 = 1.2815516
# The median per-run mean, in millicores.
comptime MEDIAN: Float64 = 3_000.0
comptime SEED: UInt64 = 0x5EED00A4
# Queued runs kept ahead of the pool: more than it starts in one round, so that
# every host is refilled in the round after its runs end.
comptime QUEUED: Int = 96
comptime TWO_53: Float64 = 9007199254740992.0
comptime TAU: Float64 = 6.283185307179586


def _hosts() -> List[String]:
    var out = List[String]()
    out.append("a")
    out.append("b")
    out.append("c")
    out.append("d")
    return out^


struct _Draws:
    """SplitMix64: a fixed sequence of 64-bit draws."""

    var state: UInt64

    def __init__(out self, seed: UInt64):
        self.state = seed

    def next_u64(mut self) -> UInt64:
        self.state = self.state + UInt64(0x9E3779B97F4A7C15)
        var z = self.state
        z = (z ^ (z >> 30)) * UInt64(0xBF58476D1CE4E5B9)
        z = (z ^ (z >> 27)) * UInt64(0x94D049BB133111EB)
        return z ^ (z >> 31)

    def unit(mut self) -> Float64:
        """A draw in `(0, 1]`."""
        return Float64((self.next_u64() >> 11) + 1) / TWO_53

    def normal(mut self) -> Float64:
        """A standard normal draw (Box-Muller)."""
        var u1 = self.unit()
        var u2 = self.unit()
        return sqrt(-2.0 * log(u1)) * cos(TAU * u2)


def _round(x: Float64) -> UInt64:
    return UInt64(x + 0.5)


def _per_run_means() -> List[UInt64]:
    """The ground-truth per-run means of the pool, in millicores, in submission
    order."""
    var draws = _Draws(SEED)
    var out = List[UInt64]()
    for _ in range(RUNS):
        out.append(_round(MEDIAN * exp(SIGMA * draws.normal())))
    return out^


def _percentile(z: Float64) -> UInt64:
    """A percentile of the distribution, in millicores: `z` standard deviations
    of the log from the median."""
    return _round(MEDIAN * exp(SIGMA * z))


def _warm(cpu_millis: UInt64) -> Prediction:
    return Prediction(cpu_millis=cpu_millis, memory_bytes=GIB, cold=False, life_minutes=1)


def _sort(mut values: List[UInt64]):
    for i in range(1, len(values)):
        var v = values[i]
        var j = i
        while j > 0 and values[j - 1] > v:
            values[j] = values[j - 1]
            j -= 1
        values[j] = v


struct _Outcome(Copyable, Movable):
    """What a run of the pool measured."""

    # The mean of the ground-truth CPU / `C` over the binding host-ticks: those at
    # which the host's predicted load leaves no room for one more run.
    var mean_binding: Float64
    # How many host-ticks were binding.
    var binding: Int
    # The 99th percentile of `k`, a run's ground-truth mean over its prediction,
    # over the runs that ran.
    var p99_k: Float64
    # The most predicted CPU any host was planned at, in millicores.
    var planned_max: UInt64
    # The most ground-truth demand any host had at the end of a tick, in
    # millicores.
    var demand_max: UInt64
    var started: UInt64

    def __init__(out self):
        self.mean_binding = 0.0
        self.binding = 0
        self.p99_k = 0.0
        self.planned_max = 0
        self.demand_max = 0
        self.started = 0


def _run(predict: UInt64, s_cpu_permille: UInt32) raises -> _Outcome:
    """The pool with every run predicted at `predict` millicores, under the CPU
    slack `s_cpu_permille`."""
    var config = LoadConfig()
    config.s_cpu_permille = s_cpu_permille
    var cap = C * UInt64(1_000 + s_cpu_permille) // 1_000
    var world = World(config)
    var hosts = _hosts()
    for host in hosts:
        world.linux(host, CORES, 256)
    # Two readings in: every host has measured.
    world.run(10)
    var means = _per_run_means()
    var next = 0
    var binding_sum = 0.0
    var binding = 0
    var planned_max = UInt64(0)
    var demand_max = UInt64(0)
    for _ in range(20_000):
        while next < RUNS and queued_len(world.s) < QUEUED:
            _ = world.submit(Spec.flat("run", means[next], RUN_TICKS, _warm(predict)))
            next += 1
        world.step()
        for host in hosts:
            var view = load_view(world.s, w(host)).value().copy()
            var demand = world.demand_on(host)
            planned_max = max(planned_max, view.predicted_cpu_millis)
            demand_max = max(demand_max, demand)
            if view.predicted_cpu_millis + predict > cap:
                binding_sum += Float64(demand) / Float64(C)
                binding += 1
        if next == RUNS and world.stat("run").finished == UInt64(RUNS):
            break
    var stats = world.stat("run")
    assert_equal(stats.finished, UInt64(RUNS), "drained: " + world.stats_text())
    assert_equal(stats.killed, UInt64(0))
    _sort(means)
    var p99 = (len(means) * 99 + 99) // 100 - 1
    var out = _Outcome()
    out.mean_binding = binding_sum / Float64(binding)
    out.binding = binding
    out.p99_k = Float64(means[p99]) / Float64(predict)
    out.planned_max = planned_max
    out.demand_max = demand_max
    out.started = stats.started
    return out^


def _report(name: String, o: _Outcome):
    print(
        "sim ah " + name + ": mean CPU/C", o.mean_binding, "over", o.binding,
        "binding host-ticks, p99 k", o.p99_k, ", planned at most", o.planned_max,
        "m, demand at most", o.demand_max, "m,", o.started, "runs",
    )


def test_the_draws_are_the_lognormal_of_the_utilization_section() raises:
    # The premise: the distribution's P90 is 4 cores (its median is 3), and the
    # draws have the distribution's median and spread.
    assert_equal(_percentile(Z90), UInt64(4_000))
    assert_equal(_percentile(0.0), UInt64(3_000))
    var means = _per_run_means()
    _sort(means)
    var median = means[RUNS // 2]
    var p90 = means[RUNS * 9 // 10]
    assert_true(median >= 2_940 and median <= 3_060, "median " + String(median))
    assert_true(p90 >= 3_920 and p90 <= 4_080, "P90 " + String(p90))


def test_ah_admitted_at_the_p90_a_host_held_at_c_runs_at_about_0_77_c() raises:
    # Sim ah. Catches: a predicate that plans a host above `(1 + s_cpu) C`, and a
    # model whose figures are not the design's. With `s_cpu = 0` the predicted load
    # is held at exactly `C` (22 runs of 4 cores on 88): the ground-truth CPU over
    # the binding host-ticks is within 0.03 of 0.77 C, the p99 of `k` within 0.05 of
    # 1.26, and no host is planned above `C`. The pool's demand never passes `C`
    # there, so no run is slowed and the ground truth is each run's own mean.
    var o = _run(_percentile(Z90), 0)
    _report("P90, s_cpu 0", o)
    assert_true(o.planned_max <= C, "planned at " + String(o.planned_max) + " m")
    assert_equal(o.planned_max, C, "held at 100% of C")
    assert_true(o.demand_max <= C, "a run was slowed: " + String(o.demand_max) + " m")
    assert_true(o.binding > 0)
    assert_true(abs(o.mean_binding - 0.77) <= 0.03, "mean CPU/C " + String(o.mean_binding))
    assert_true(abs(o.p99_k - 1.26) <= 0.05, "p99 k " + String(o.p99_k))


def test_ah_at_the_default_slack_nothing_is_planned_above_1_1_c() raises:
    # Sim ah at the default slack. Catches: a placement planned above `(1 + s_cpu)
    # C = 96.8` cores. At the cap (24 runs of 4 cores, 96 cores) the ground-truth
    # CPU is the design's 0.85 C (0.77 times 1.1), within 0.03.
    var o = _run(_percentile(Z90), 100)
    _report("P90, s_cpu 0.10", o)
    assert_true(o.planned_max <= C * 11 // 10, "planned at " + String(o.planned_max) + " m")
    assert_equal(o.planned_max, UInt64(96_000), "24 runs of 4 cores")
    assert_true(abs(o.mean_binding - 0.85) <= 0.03, "mean CPU/C " + String(o.mean_binding))
    assert_true(abs(o.p99_k - 1.26) <= 0.05, "p99 k " + String(o.p99_k))


def test_ah_control_predicted_at_the_median_the_same_pool_runs_at_about_c() raises:
    # Control: the same pool predicted at the median (3 cores) instead of the P90.
    # The predicate still plans nothing above `C`, but the ground truth over the
    # binding host-ticks is near `C` (29 runs of 3 cores at `E[k] = 1.03`, a little
    # less where the measurement holds the 29th back), far outside 0.77 plus 0.03:
    # the 0.77 is the percentile's doing.
    var o = _run(_percentile(0.0), 0)
    _report("median, s_cpu 0", o)
    assert_true(o.planned_max <= C, "planned at " + String(o.planned_max) + " m")
    assert_true(o.mean_binding > 0.77 + 0.03, "mean CPU/C " + String(o.mean_binding))
    assert_true(o.mean_binding > 0.9, "mean CPU/C " + String(o.mean_binding))
    assert_true(o.p99_k > 1.26 + 0.05, "p99 k " + String(o.p99_k))


def main() raises:
    test_the_draws_are_the_lognormal_of_the_utilization_section()
    test_ah_admitted_at_the_p90_a_host_held_at_c_runs_at_about_0_77_c()
    test_ah_at_the_default_slack_nothing_is_planned_above_1_1_c()
    test_ah_control_predicted_at_the_median_the_same_pool_runs_at_about_c()
    print("test_sim_ah_utilization_lever: PASS")
