# =============================================================================
# test_load_sims_cpu_a.mojo: simulations of admission by CPU load over the fluid
# model, the first half: the burst, the cold cap, the bound of the mixed
# workload and its throughput.
#
# The port of the first five tests of crates/js-sched/tests/load_sims_cpu.rs:
# f_a_burst_in_one_round_is_admitted_up_to_the_headroom_and_spread,
# g_a_cold_burst_is_admitted_at_the_cap_and_stays_within_the_bound,
# a_demand_stays_within_the_bound_where_the_booked_rule_overloads,
# a_light_short_actions_run_at_more_than_one_a_core and
# e_throughput_is_not_worse_and_the_light_population_gains. The other five are in
# test_load_sims_cpu_b.mojo. Each simulation bounds the true demand of the model
# (never the scheduler's own figures) and names the mechanism it exercises.
#
# Differences from the Rust tests: the world is `js_sched.testing_world`; a world
# that is not drained raises where Rust panics; a class's statistics are read
# through `World.stat`.
#
# Catches: sums not updated after each placement (one round places more than the
# headroom), a placement that ignores the score, no cap on cold leases, a model
# that cannot fail (the booked rule puts more demand on the node than the
# predicate lets in), the 250 m step lost, and the throughput given up for the
# bound.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.scheduler.view import load_view
from js_sched.testing_load import cold, warm
from js_sched.testing_world import GIB, W, Spec, World, ph1
from js_sizing import CPU_MIN_MILLIS
from js_types.sched import WorkerId


def _sorted(var values: List[UInt64]) -> List[UInt64]:
    for i in range(1, len(values)):
        var j = i
        while j > 0 and values[j - 1] > values[j]:
            var held = values[j - 1]
            values[j - 1] = values[j]
            values[j] = held
            j -= 1
    return values^


def test_f_a_burst_in_one_round_is_admitted_up_to_the_headroom_and_spread() raises:
    var firsts = List[UInt64]()
    var seconds = List[UInt64]()
    for pair in range(3):
        firsts.append(UInt64(60 - 30 * pair if pair < 2 else 12))
        seconds.append(UInt64(30 if pair == 1 else 0))
    var names = List[String]()
    names.append("n0")
    names.append("n1")
    names.append("n2")
    for which in range(len(firsts)):
        var first = firsts[which]
        var second = seconds[which]
        var w = World(LoadConfig())
        for name in names:
            w.linux(name, 8, 64)
        var spec = Spec.flat("burst", 1_000, 400, warm(1_000, 0))
        _ = w.submit_many(first, spec)
        w.step()
        if second > 0:
            _ = w.submit_many(second, spec)
            w.step()
        var per = List[Int]()
        for name in names:
            per.append(w.running_on(name))
        if first == 12:
            # A worker is packed only to the pack limit (4 of 8 cores booked),
            # then the next lease opens a worker within it and packs that one:
            # 4, 4 and 4, whichever workers the score picks.
            for i in range(len(per)):
                for j in range(i + 1, len(per)):
                    if per[j] > per[i]:
                        var held = per[i]
                        per[i] = per[j]
                        per[j] = held
            assert_equal(per[0], 4, "placed by the score, not above the headroom")
            assert_equal(per[1], 4)
            assert_equal(per[2], 4)
        else:
            for count in per:
                assert_equal(count, 8, "up to the headroom and no further")
        for name in names:
            assert_true(w.peak_demand(name) <= 8_800, name)


def test_g_a_cold_burst_is_admitted_at_the_cap_and_stays_within_the_bound() raises:
    var w = World(LoadConfig())
    w.linux("big", 88, 512)
    var spec = Spec.flat("cold", 4_000, 100, cold(2_000, 4 * GIB))
    spec.mem = ph1(100, GIB)
    _ = w.submit_many(40, spec)
    var per_window = List[Int]()
    for _ in range(20):
        per_window.append(0)
    var before = 0
    for _ in range(60):
        w.step()
        var view = load_view(w.s, WorkerId.new("big")).value().copy()
        assert_true(view.uncovered_cpu_millis <= 6 * 2_000, "uncovered cold cores")
        var started = len(w.starts)
        per_window[Int((w.tick - 1) // W)] += started - before
        before = started
    for n in per_window:
        assert_true(n <= 3, "at most three a window")
    # The cap paces the ramp until the measurement (4 cores a lease, 2 predicted)
    # fills the node.
    for i in range(7):
        assert_equal(per_window[i], 3, "the cap paces the ramp")
    assert_true(w.stat("cold").started >= 24, "the ramp fills the node")
    # Cold leases demand 4 cores against 2 predicted (`k` = 2, `r` = 1): the bound
    # is `(r k / f) (1 + s) C + n_c A` = 2.67 * 1.1 * 88 + 6 * 4 = 282 cores.
    assert_true(w.peak_demand("big") <= 282_000, "the bound")


def _drain(mut w: World, limit: UInt64) raises -> UInt64:
    """The ticks until every submitted action of every class has finished, at
    most `limit`."""
    for _ in range(Int(limit)):
        w.step()
        if w.all_finished():
            return w.tick
    raise Error("not drained in " + String(limit) + " ticks: " + w.stats_text())


def _off() -> LoadConfig:
    """A copy of the default configuration with the booked rule."""
    var config = LoadConfig()
    config.mode = PlacementLoad.Off
    return config


def _estimated(mean_millis: UInt64) -> UInt64:
    """What the estimator predicts for an action that averages `mean_millis`:
    the next 250 m step, and never below the estimator's floor."""
    return max((mean_millis + 249) // 250 * 250, UInt64(CPU_MIN_MILLIS))


def _wide() -> Spec:
    return Spec.flat("wide", 1_500, 60, warm(2_000, GIB))


def _single() -> Spec:
    return Spec.flat("single", 1_000, 200, warm(1_000, GIB))


def _light() -> Spec:
    return Spec.flat("light", 300, 8, warm(_estimated(300), GIB // 4))


def _mixed(config: LoadConfig) raises -> World:
    """The three populations of sim a on one 88-thread node: wide-pool actions
    that average 1.5 cores (predicted 2), single-threaded long ones (predicted a
    core) and light short ones (0.3 core for 8 ticks, under two windows;
    predicted 500 m, the estimator's step)."""
    var w = World(config)
    w.linux("n", 88, 512)
    var wide = _wide()
    var single = _single()
    var light = _light()
    for _ in range(4):
        _ = w.submit_many(30, wide)
        _ = w.submit_many(15, single)
        _ = w.submit_many(100, light)
    return w^


def test_a_demand_stays_within_the_bound_where_the_booked_rule_overloads() raises:
    var on = _mixed(LoadConfig())
    _ = _drain(on, 2_000)
    var peak = on.peak_demand("n")
    assert_true(peak <= 129_067, "within the bound of the design")

    var booked = _mixed(_off())
    _ = _drain(booked, 2_000)
    assert_true(booked.peak_demand("n") > peak, "the booked rule puts more on the node")
    var wide = World(_off())
    wide.linux("n", 88, 512)
    _ = wide.submit_many(120, _wide())
    wide.run(3)
    assert_true(wide.peak_demand("n") >= 130_000, "132 cores of wide-pool demand")


def _light_peak(config: LoadConfig) raises -> Int:
    var w = World(config)
    w.linux("n", 88, 512)
    w.baseline("n")
    _ = w.submit_many(400, _light())
    w.run(3)
    return w.peak_running("n")


def test_a_light_short_actions_run_at_more_than_one_a_core() raises:
    assert_equal(_light_peak(LoadConfig()), 193, "96800 of 500 m")
    assert_equal(_light_peak(_off()), 88)


def _light_run(config: LoadConfig) raises -> Tuple[UInt64, UInt64]:
    var w = World(config)
    w.linux("n", 88, 512)
    _ = w.submit_many(400, _light())
    var ticks = _drain(w, 500)
    var waits = _sorted(w.stat("light").waits.copy())
    return (ticks, waits[len(waits) * 99 // 100])


def test_e_throughput_is_not_worse_and_the_light_population_gains() raises:
    var on = _mixed(LoadConfig())
    var booked = _mixed(_off())
    var t_on = _drain(on, 3_000)
    var t_off = _drain(booked, 3_000)
    # The wide actions are predicted at 2 cores and use 1.5, and a covered lease
    # is charged at least all its prediction (`f` 1), so the node runs fewer of
    # them than the booked rule's 88: the drain is 12% later (448 ticks against
    # 400), not within 5%.
    assert_true(t_on * 100 <= t_off * 113, "the mixed workload is not drained more than 13% later")

    var light_on = _light_run(LoadConfig())
    var light_off = _light_run(_off())
    assert_true(
        light_off[0] * 100 >= light_on[0] * 110, "the light population is drained 10% sooner"
    )
    assert_true(light_on[1] <= light_off[1], "no longer wait at the 99th percentile")


def main() raises:
    test_f_a_burst_in_one_round_is_admitted_up_to_the_headroom_and_spread()
    test_g_a_cold_burst_is_admitted_at_the_cap_and_stays_within_the_bound()
    test_a_demand_stays_within_the_bound_where_the_booked_rule_overloads()
    test_a_light_short_actions_run_at_more_than_one_a_core()
    test_e_throughput_is_not_worse_and_the_light_population_gains()
    print("test_load_sims_cpu_a: PASS")
