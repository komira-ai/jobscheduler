# =============================================================================
# test_load_sims_mem.mojo: simulations of admission by memory, of the fallback and
# of the cost a lease keeps, over the fluid model.
#
# The port of crates/js-sched/tests/load_sims_mem.rs: the tests
# c_late_ramps_and_tail_runs_stay_within_the_memory_bound,
# c_retained_page_cache_on_an_idle_node_still_admits,
# c_retained_page_cache_beside_leases_costs_a_bounded_share,
# d_a_node_that_never_reports_is_admitted_by_the_sum_of_predictions,
# d_readings_without_covered_leases_charge_the_full_predictions,
# d_a_node_going_stale_and_returning, d_one_stale_node_among_fresh_ones,
# d_off_places_by_the_booked_rule, j_a_restart_keeps_what_was_admitted,
# l_a_pool_sized_key_runs_on_nodes_of_different_sizes,
# m_off_starts_the_booked_cores_and_on_the_charged_ones,
# n_a_retry_is_counted_at_the_rung and
# i_an_understated_key_is_bounded_by_its_prediction.
#
# Differences from the Rust tests: the world is `js_sched.testing_world`; the
# `_with` functions the Rust file runs with and without profiles are run by one
# loop in the test; a class's statistics and a node's peaks are read through
# `World.stat`, `peak_demand`, `peak_memory` and `peak_running`.
#
# Catches: predicted memory decaying with the measurement; the livelock of a node
# whose retained file pages fill its memory; the cap on file pages missing while
# leases run; a node that never reports admitted by the booked rule; a reading
# that lists no covered lease read as everything covered; a reading believed past
# three windows; the staleness of one worker spreading to another; `off` not
# placing by the booked rule; costs recomputed after a restart; the cost of a
# pool-sized key learned on a big node refusing it on a small one; a retry up the
# memory ladder counted at what was learned; a key understated four times
# admitted without the bound its prediction gives.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.admission.config import LoadConfig, PlacementLoad
from js_sched.admission.counters import Prediction
from js_sched.scheduler.view import fallback_workers, load_view
from js_sched.testing_load import Point, warm
from js_sched.testing_world import GIB, W, Reporting, Spec, World, ph1, ph2
from js_types.sched import WorkerId


def _world(profiles: Bool, hint: Prediction) raises -> World:
    """A world for sim c's and sim i's actions, which run under a minute: with
    `profiles` every key has the curve of one bucket, at the prediction `hint`
    gives it; otherwise none has a curve."""
    var w = World(LoadConfig())
    if profiles:
        var points = List[Point]()
        points.append(Point(UInt32(hint.cpu_millis), hint.memory_bytes))
        w.set_curve_all(points, 5)
    return w^


def _late_ramp(class_: String, peak: UInt64) -> Spec:
    """An action that holds 1 GiB and allocates up to `peak` at 60% of its 50
    ticks, predicted at 4 GiB."""
    var spec = Spec.flat(class_, 500, 50, warm(250, 4 * GIB))
    spec.limit = 8 * GIB
    spec.mem = ph2(30, GIB, 20, peak)
    return spec^


def _ramps_and_tails(profiles: Bool) raises:
    var w = _world(profiles, warm(250, 4 * GIB))
    w.linux("n", 8, 64)
    for n in range(120):
        if n % 33 == 32:
            _ = w.submit(_late_ramp("tail", 6 * GIB))
        else:
            _ = w.submit(_late_ramp("ramp", 4 * GIB))
    w.run(1_000)
    assert_true(w.all_finished(), w.stats_text())
    assert_true(w.peak_memory("n") <= 96 * GIB, "the memory bound")
    assert_equal(w.peak_running("n"), 16, "full at 4 GiB each")


def test_c_late_ramps_and_tail_runs_stay_within_the_memory_bound() raises:
    _ramps_and_tails(False)
    _ramps_and_tails(True)


def _idle_cache(profiles: Bool) raises:
    var w = _world(profiles, warm(250, 4 * GIB))
    w.linux("n", 8, 64)
    _ = w.submit_many(3, _late_ramp("ramp", 4 * GIB))
    w.run(60)
    assert_equal(w.stat("ramp").finished, UInt64(3))
    w.set_cache("n", 64 * GIB + 64 * GIB // 10)
    w.run(2 * W)
    _ = w.submit_many(5, _late_ramp("late", 4 * GIB))
    w.run(1)
    assert_equal(w.running_on("n"), 5)


def test_c_retained_page_cache_on_an_idle_node_still_admits() raises:
    _idle_cache(False)
    _idle_cache(True)


def _busy_cache(profiles: Bool) raises:
    var w = _world(profiles, warm(250, 4 * GIB))
    w.linux("n", 8, 64)
    w.set_cache("n", 64 * GIB + 64 * GIB // 10)
    # Two readings in first, so the node is charged by measurement.
    w.run(12)
    _ = w.submit_many(40, _late_ramp("ramp", 4 * GIB))
    w.run(30)
    assert_equal(w.peak_running("n"), 16)


def test_c_retained_page_cache_beside_leases_costs_a_bounded_share() raises:
    _busy_cache(False)
    _busy_cache(True)


def _floor_bound(cores: UInt64) -> UInt64:
    """`(1 / f) (1 + s_cpu) C` for `cores` cores, in millicores: what
    constant-duty actions predicted at their demand can put on a measured node,
    since a saturated node's measurement stops at its cores and only the floor
    limits what is admitted after."""
    return cores * 1_100 * 4 // 3


def _constant(class_: String, millis: UInt64, ticks: UInt64) -> Spec:
    var spec = Spec.flat(class_, millis, ticks, warm(1_000, 0))
    spec.request_cpu = 2_000
    return spec^


def _node16(config: LoadConfig) raises -> World:
    var w = World(config)
    w.linux("n", 16, 64)
    return w^


def _run_constant(mut w: World, ticks: UInt64) raises -> Tuple[Int, UInt64]:
    """A queue of constant one-core actions that book two cores each, on a
    16-core node, run for `ticks` ticks; the most that was running, and the
    node's peak demand in millicores."""
    _ = w.submit_many(60, _constant("c", 1_000, 100))
    w.run(ticks)
    return (w.peak_running("n"), w.peak_demand("n"))


def test_d_a_node_that_never_reports_is_admitted_by_the_sum_of_predictions() raises:
    var w = _node16(LoadConfig())
    w.set_reporting("n", Reporting.Silent)
    var got = _run_constant(w, 60)
    assert_equal(got[0], 17)
    assert_equal(got[1], UInt64(17_000))
    assert_equal(fallback_workers(w.s), 1)


def test_d_readings_without_covered_leases_charge_the_full_predictions() raises:
    var w = _node16(LoadConfig())
    w.set_reporting("n", Reporting.NoCovered)
    var got = _run_constant(w, 60)
    assert_equal(got[0], 17)
    assert_equal(got[1], UInt64(17_000))
    var view = load_view(w.s, WorkerId.new("n")).value().copy()
    assert_false(view.fallback)
    assert_equal(view.uncovered_cpu_millis, view.predicted_cpu_millis)


def test_d_a_node_going_stale_and_returning() raises:
    var w = _node16(LoadConfig())
    _ = w.submit_many(60, _constant("c", 1_000, 100))
    w.run(40)
    assert_equal(fallback_workers(w.s), 0)
    assert_true(w.peak_demand("n") <= _floor_bound(16), "the bound of the floor")
    w.set_reporting("n", Reporting.Silent)
    w.run(3 * W)
    assert_equal(fallback_workers(w.s), 0, "three windows old is not stale yet")
    w.run(W)
    assert_equal(fallback_workers(w.s), 1)
    var started = w.stat("c").started
    w.run(W)
    assert_equal(w.stat("c").started, started, "the sum of predictions admits no more")
    w.set_reporting("n", Reporting.Normal)
    w.run(2 * W)
    assert_equal(fallback_workers(w.s), 0)


def test_d_one_stale_node_among_fresh_ones() raises:
    var w = World(LoadConfig())
    w.linux("a", 16, 64)
    w.linux("b", 16, 64)
    w.set_reporting("b", Reporting.Silent)
    _ = w.submit_many(80, _constant("c", 1_000, 100))
    w.run(60)
    assert_equal(fallback_workers(w.s), 1)
    var a = load_view(w.s, WorkerId.new("a")).value().copy()
    var b = load_view(w.s, WorkerId.new("b")).value().copy()
    assert_true(not a.fallback and b.fallback, "only the silent node is in fallback")
    assert_true(w.peak_demand("a") <= _floor_bound(16), "the measured one stays inside the bound")
    assert_true(w.peak_demand("b") <= 17_600, "by the sum of predictions")


def test_d_off_places_by_the_booked_rule() raises:
    var config = LoadConfig()
    config.mode = PlacementLoad.Off
    var w = World(config)
    w.linux("a", 16, 64)
    w.linux("b", 16, 64)
    _ = w.submit_many(80, _constant("c", 1_000, 30))
    w.run(300)
    assert_equal(len(w.starts), 80)


def test_j_a_restart_keeps_what_was_admitted() raises:
    var w = _node16(LoadConfig())
    _ = w.submit_many(60, _constant("c", 1_000, 100))
    w.run(40)
    var node = WorkerId.new("n")
    var before = load_view(w.s, node).value().copy()
    assert_true(before.predicted_cpu_millis >= 17_000, "the node is full")
    w.restart(warm(100, 0))
    var after = load_view(w.s, node).value().copy()
    assert_equal(after.predicted_cpu_millis, before.predicted_cpu_millis)
    assert_true(after.fallback, "the first reading of the new session is a baseline")
    w.run(30)
    assert_true(w.peak_demand("n") <= _floor_bound(16), "the bound across the restart")
    assert_true(w.running_on("n") <= 22, "no more than the bound")


def _count_pool_starts(w: World, node: String) -> Int:
    var count = 0
    for s in w.starts:
        if s.class_ == "pool" and s.node == node:
            count += 1
    return count


def test_l_a_pool_sized_key_runs_on_nodes_of_different_sizes() raises:
    var w = World(LoadConfig())
    w.linux("small", 16, 64)
    w.linux("big", 88, 512)
    var pool = Spec.flat("pool", 0, 20, warm(60_000, 4 * GIB))
    pool.wide = True
    pool.request_cpu = 16_000
    var light = Spec.flat("light", 300, 10, warm(500, GIB // 4))
    for _ in range(8):
        _ = w.submit(pool)
        _ = w.submit_many(10, light)
    w.run(400)
    assert_true(
        _count_pool_starts(w, "small") > 0 and _count_pool_starts(w, "big") > 0,
        "the pool-sized key runs on both",
    )
    assert_true(w.peak_demand("small") <= 17_600, "the slack on the small one")
    # On the big node the key is predicted at 60 cores and demands all 88: `k` =
    # 1.47, and the bound is `(k / f) (1 + s) C`.
    assert_true(w.peak_demand("big") <= 88 * 1_100 * 147 // 75 + 1_000, "the bound on the big one")


def _first_round(mode: PlacementLoad) raises -> UInt64:
    var config = LoadConfig()
    config.mode = mode
    var w = World(config)
    w.linux("n", 88, 512)
    _ = w.submit_many(300, Spec.flat("e", 2_000, 50, warm(2_000, 4 * GIB)))
    w.step()
    return w.stat("e").started


def test_m_off_starts_the_booked_cores_and_on_the_charged_ones() raises:
    var on_first = _first_round(PlacementLoad.On)
    var off_first = _first_round(PlacementLoad.Off)
    assert_equal(on_first, UInt64(48), "96800 of 2000 m: 48 leases")
    assert_equal(off_first, UInt64(88), "88 booked cores")


def test_n_a_retry_is_counted_at_the_rung() raises:
    var w = World(LoadConfig())
    w.linux("n", 16, 64)
    var spiky = Spec.flat("spiky", 500, 28, warm(500, 2 * GIB))
    spiky.limit = 4 * GIB
    spiky.mem = ph2(8, GIB, 20, 10 * GIB)
    _ = w.submit(spiky)
    var node = WorkerId.new("n")
    var charged = List[UInt64]()
    for _ in range(80):
        w.step()
        charged.append(load_view(w.s, node).value().copy().predicted_memory_bytes)
    var stats = w.stat("spiky")
    assert_equal(stats.killed, UInt64(1))
    assert_equal(stats.finished, UInt64(1))
    assert_equal(charged[0], 2 * GIB, "the first run at what was learned")
    var at_rung = False
    var only_known = True
    for c in charged:
        if c == 16 * GIB:
            at_rung = True
        if not (c == 0 or c == 2 * GIB or c == 16 * GIB):
            only_known = False
    assert_true(at_rung, "the retry at the rung")
    assert_true(only_known, "every charge is the learned figure, none, or the rung")
    # The booking the kill taught: the next action of the key is predicted at the
    # rung and limited to it, and runs once.
    var learned = spiky.copy()
    learned.limit = 16 * GIB
    learned.hint = Optional[Prediction](warm(500, 16 * GIB))
    _ = w.submit(learned)
    w.run(60)
    var later = w.stat("spiky")
    assert_equal(later.killed, UInt64(1))
    assert_equal(later.finished, UInt64(2))


def _understated(profiles: Bool, predicted: UInt64) raises -> UInt64:
    var w = _world(profiles, warm(predicted, GIB))
    w.linux("n", 88, 512)
    _ = w.submit_many(400, Spec.flat("k", 4_000, 60, warm(predicted, GIB)))
    w.run(30)
    return w.peak_demand("n")


def test_i_an_understated_key_is_bounded_by_its_prediction() raises:
    for index in range(2):
        var profiles = index == 1
        var understated = _understated(profiles, 1_000)
        var corrected = _understated(profiles, 5_000)
        # A covered lease is charged all of its prediction (`f` 1), with a curve
        # or without one: the demand is at most `k (1 + s) C` = 4.4 C, as the
        # design has it for a key whose prediction is a quarter of what it uses.
        assert_true(understated > 4_000 * 88, "past 4 C")
        assert_true(understated <= 4_400 * 88, "within 4.4 C")
        assert_true(corrected <= 96_800 + 4_000, "the corrected key")


def main() raises:
    test_c_late_ramps_and_tail_runs_stay_within_the_memory_bound()
    test_c_retained_page_cache_on_an_idle_node_still_admits()
    test_c_retained_page_cache_beside_leases_costs_a_bounded_share()
    test_d_a_node_that_never_reports_is_admitted_by_the_sum_of_predictions()
    test_d_readings_without_covered_leases_charge_the_full_predictions()
    test_d_a_node_going_stale_and_returning()
    test_d_one_stale_node_among_fresh_ones()
    test_d_off_places_by_the_booked_rule()
    test_j_a_restart_keeps_what_was_admitted()
    test_l_a_pool_sized_key_runs_on_nodes_of_different_sizes()
    test_m_off_starts_the_booked_cores_and_on_the_charged_ones()
    test_n_a_retry_is_counted_at_the_rung()
    test_i_an_understated_key_is_bounded_by_its_prediction()
    print("test_load_sims_mem: PASS")
