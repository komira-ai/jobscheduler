# =============================================================================
# test_load_sims_cpu_b.mojo: simulations of admission by CPU load over the fluid
# model, the second half: a rise and an idle prelude, the mass cold event, the
# blocked head with its pools, and the worker marked for a whole machine.
#
# The port of the last five tests of crates/js-sched/tests/load_sims_cpu.rs:
# h_a_rise_is_believed_at_once_and_stops_placement,
# h_the_idle_prelude_cannot_stack_beyond_the_floor,
# o_a_mass_cold_event_ramps_at_the_cap_and_the_bound_is_the_corrected_one,
# b_a_blocked_head_starts_within_the_bound_and_pools_do_not_meet and
# a_worker_marked_for_a_whole_machine_lease_is_emptied_not_refilled. The first
# five are in test_load_sims_cpu_a.mojo. Each simulation bounds the true demand of
# the model (never the scheduler's own figures) and names the mechanism it
# exercises.
#
# Differences from the Rust tests: the world is `js_sched.testing_world`; the
# `_with` functions of the Rust file that a test runs with and without profiles
# are run by one loop in the test; the Rust `Option` of a first start is an
# `Optional[UInt64]`.
#
# Catches: a rise in load not believed at once; the covered-CPU floor missing; no
# cold cap or one that ignores its flag; a stream of small actions refilling the
# node a large one waits for; a pool's head delaying another pool's; a worker
# being emptied for a whole-machine lease taking small work.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report, request_from_platform
from js_caps import Request as Needs
from js_sched.admission.config import LoadConfig
from js_sched.admission.counters import Prediction
from js_sched.scheduler.view import head_hold, load_view
from js_sched.testing_load import Point, cold, warm
from js_sched.testing_rig import entry
from js_sched.testing_world import GIB, W, Spec, World, ph1, ph2
from js_types.sched import LeaseKind, Resources, WorkerId


def _cpu_bound(num: UInt64, den: UInt64, cores: UInt64, n_c: UInt64, a_cores: UInt64) -> UInt64:
    """The CPU bound of the design in millicores: `(r k / f) (1 + s_cpu) C + n_c
    A`, with `r k / f` given as `num / den` (4 is 4 / 1: `k` 4 at `f` 1)."""
    # (num / den) * 1.1 * cores, rounded up, plus n_c * A.
    var scaled = num * 1_100 * cores * 1_000
    var divisor = den * 1_000
    return (scaled + divisor - 1) // divisor + n_c * a_cores * 1_000


def _phased(awake: UInt64, hint: Prediction) -> Spec:
    """A phase change: idle for four windows, then `awake` millicores."""
    var spec = Spec.flat("phase", 0, 0, hint)
    spec.demand = ph2(20, 0, 100, awake)
    spec.mem = ph1(120, 0)
    return spec^


def _phase_world(profiles: Bool) raises -> World:
    """A world for sim h's actions, which run under two minutes: with `profiles`
    every key has the curve of one bucket, at the 4 cores they use when awake,
    over the 2 they are predicted at; otherwise none has a curve."""
    var w = World(LoadConfig())
    if profiles:
        var points = List[Point]()
        points.append(Point(2_000, 0))
        w.set_curve_all(points, 5)
    return w^


def _rise(profiles: Bool) raises:
    var w = _phase_world(profiles)
    w.linux("n", 16, 64)
    var phase = _phased(4_000, warm(2_000, 0))
    _ = w.submit_many(5, phase)
    w.run(21)
    var flat = Spec.flat("late", 2_000, 300, warm(2_000, 0))
    _ = w.submit_many(2, flat)
    w.run(4)
    assert_equal(w.stat("late").started, UInt64(2), "admitted against the idle readings")
    # The reading at the end of tick 24 covers a window with all five awake.
    _ = w.submit_many(10, flat)
    w.run(30)
    assert_equal(w.stat("late").started, UInt64(2), "nothing is placed after the rise")
    # Seven leases of up to 4 cores on 16: within `(r k / f) (1 + s) C + n_c A`,
    # with k = 2.
    var bound = _cpu_bound(2, 1, 16, 2, 4)
    assert_true(w.peak_demand("n") <= bound, "the bound")


def test_h_a_rise_is_believed_at_once_and_stops_placement() raises:
    _rise(False)
    _rise(True)


def _prelude(profiles: Bool) raises:
    var w = _phase_world(profiles)
    w.linux("n", 16, 64)
    var node = WorkerId.new("n")
    var sleeper = Spec.flat("sleeper", 0, 0, warm(1_000, 0))
    sleeper.demand = ph2(40, 0, 60, 4_000)
    sleeper.mem = ph1(100, 0)
    _ = w.submit_many(60, sleeper)
    var floor_held = True
    for _ in range(39):
        w.step()
        var view = load_view(w.s, node).value().copy()
        if not view.fallback:
            var covered = view.predicted_cpu_millis - view.uncovered_cpu_millis
            floor_held = floor_held and view.left_cpu_millis >= covered * 3 // 4
    assert_true(floor_held, "the covered charge fell below the floor")
    var admitted = w.stat("sleeper").started
    w.run(30)
    assert_equal(w.stat("sleeper").started, admitted, "no more after they wake")
    # A covered lease is charged all of its prediction (`f` 1); all wake at four
    # cores.
    assert_true(admitted <= 24, "the admitted leases")
    var bound = _cpu_bound(4, 1, 16, 2, 4)
    assert_equal(bound, UInt64(78_400))
    assert_true(w.peak_demand("n") <= bound, "the bound")


def test_h_the_idle_prelude_cannot_stack_beyond_the_floor() raises:
    _prelude(False)
    _prelude(True)


def _mass_cold(per_window: Optional[UInt32]) raises:
    var cold_spec = Spec.flat("cold", 2_000, 2_000, cold(2_000, 4 * GIB))
    cold_spec.mem = ph1(2_000, GIB)
    var config = LoadConfig()
    config.cold_per_window = per_window.copy()
    var w = World(config)
    w.linux("n", 88, 512)
    _ = w.submit_many(1_000, cold_spec)
    var cap = UInt64(3)
    if per_window:
        cap = UInt64(per_window.value())
    var n_c = 2 * cap
    var totals = List[UInt64]()
    for _ in range(24):
        w.run(W)
        totals.append(w.stat("cold").started)
        var view = load_view(w.s, WorkerId.new("n")).value().copy()
        assert_true(view.uncovered_cpu_millis <= n_c * 2_000, "uncovered cold cores")
    # Never more than the cap in a window, and exactly the cap while the node has
    # room for it.
    var steps = List[UInt64]()
    var last = UInt64(0)
    for total in totals:
        steps.append(total - last)
        last = total
    for step in steps:
        assert_true(step <= cap, "never more than the cap in a window")
    var full = Int(42 // cap)
    for i in range(full):
        assert_equal(steps[i], cap, "exactly the cap while the node has room")
    assert_equal(totals[full - 1], cap * UInt64(full))
    # The cold leases demand more than they are predicted at (4 cores against 2),
    # so once the node is saturated the measurement stops at its cores; the floor
    # is the whole prediction (`f` 1), so the ramp stops where the slack does:
    # 96800 of 2000 m, 48 leases, a demand of 2.2 C, inside the bound.
    assert_equal(w.running_of("cold"), 48, "the slack alone holds the ramp")
    var bound = _cpu_bound(4, 1, 88, n_c, 4)
    assert_true(w.peak_demand("n") <= bound, "the bound")
    assert_true(w.peak_demand("n") <= _cpu_bound(1, 1, 88, 0, 0), "the slack")


def test_o_a_mass_cold_event_ramps_at_the_cap_and_the_bound_is_the_corrected_one() raises:
    _mass_cold(Optional[UInt32]())
    _mass_cold(Optional[UInt32](UInt32(12)))
    assert_equal(_cpu_bound(4, 1, 88, 24, 4), UInt64(483_200))
    assert_equal(UInt64(483_200) * 10 // 88_000, UInt64(54), "5.4 C")
    assert_equal(_cpu_bound(4, 1, 88, 6, 4), UInt64(411_200))
    assert_equal(_cpu_bound(4, 1, 16, 2, 4), UInt64(78_400))


def _linux_only(var spec: Spec) raises -> Spec:
    var platform = List[CapEntry]()
    platform.append(entry("OSFamily", "linux"))
    spec.needs = Optional[Needs](request_from_platform(platform))
    return spec^


def _small() raises -> Spec:
    return _linux_only(Spec.flat("small", 1_000, 20, warm(1_000, 0)))


def _mac_caps() raises -> NodeCaps:
    var report = List[CapEntry]()
    report.append(entry("arch", "arm64"))
    report.append(entry("os", "macos"))
    var drivers = List[String]()
    drivers.append("container")
    return node_caps_from_report(report).with_drivers(drivers)


def _on_mac(var spec: Spec) raises -> Spec:
    var platform = List[CapEntry]()
    platform.append(entry("OSFamily", "macos"))
    spec.needs = Optional[Needs](request_from_platform(platform))
    return spec^


def _first_start(w: World, class_: String, from_: UInt64) -> Optional[UInt64]:
    """The tick the first lease of `class_` on one of the nodes started, after
    `from_`."""
    for s in w.starts:
        if s.class_ == class_ and s.tick >= from_:
            return Optional[UInt64](s.tick)
    return Optional[UInt64]()


def test_b_a_blocked_head_starts_within_the_bound_and_pools_do_not_meet() raises:
    var w = World(LoadConfig())
    w.linux("n0", 8, 64)
    w.linux("n1", 8, 64)
    w.add_node("m0", Resources.new(8_000, 64 * GIB), _mac_caps())
    # Leases that end one after the other, 12 to 26 ticks in: room appears
    # piecemeal, which is what a stream of small work fills up. The score packs
    # each Linux worker to the pack limit (four one-core leases of eight), then
    # places the other eight on the least full: eight on each.
    for i in range(8):
        var ticks = UInt64(12 + 2 * i)
        var lease = Spec.flat("small", 1_000, UInt64(12 + 2 * (i % 4)), warm(1_000, 0))
        _ = w.submit_many(2, _linux_only(lease^))
        _ = w.submit(_on_mac(Spec.flat("msmall", 1_000, ticks, warm(1_000, 0))))
    w.run(2)
    assert_equal(w.running_on("n0") + w.running_on("n1"), 16)
    assert_equal(w.running_on("m0"), 8)
    var head = Spec.flat("head", 8_000, 5, warm(8_000, 0))
    head.request_cpu = 8_000
    head = _linux_only(head^)
    var submitted = w.tick
    var h1 = w.submit(head)
    var second = head.copy()
    second.class_ = "head2"
    var h2 = w.submit(second)
    var mac = head.copy()
    mac.class_ = "mhead"
    var mac_head = w.submit(_on_mac(mac^))
    while w.tick < 100:
        if w.tick == submitted + 5:
            # One hold per pool: the first head holds a worker, the second none,
            # and the Mac pool's head holds the Mac.
            assert_true(Bool(head_hold(w.s, h1)))
            assert_false(Bool(head_hold(w.s, h2)))
            var mac_held = head_hold(w.s, mac_head)
            assert_true(Bool(mac_held))
            assert_equal(mac_held.value().as_str(), "m0")
        _ = w.submit_many(2, _small())
        var msmall = _small()
        msmall.class_ = "msmall"
        _ = w.submit(_on_mac(msmall^))
        w.step()
    var bound = UInt64(24) + 2 * W + 1
    var linux_bound = UInt64(17) + 2 * W + 1
    var head_start = _first_start(w, "head", submitted)
    assert_true(Bool(head_start), "the head starts")
    var mac_start = _first_start(w, "mhead", submitted)
    assert_true(Bool(mac_start), "the Mac head starts")
    var second_start = _first_start(w, "head2", submitted)
    assert_true(Bool(second_start), "the second head starts")
    var head_at = head_start.value()
    var mac_at = mac_start.value()
    var second_at = second_start.value()
    assert_true(head_at <= submitted + linux_bound, "the head starts within its bound")
    assert_true(mac_at <= submitted + bound, "the Mac head starts within its bound")
    assert_true(second_at >= head_at, "queue order")
    assert_true(second_at <= head_at + 5 + 2 * W + 1, "the second starts soon after the first")
    # No small action on the worker the head held, from its submission to its
    # start.
    var held = String()
    for s in w.starts:
        if s.class_ == "head" and s.tick == head_at:
            held = s.node.copy()
            break
    var on_held = 0
    var other = 0
    for s in w.starts:
        if s.class_ == "small" and s.tick > submitted and s.tick < head_at:
            if s.node == held:
                on_held += 1
            else:
                other += 1
    assert_equal(on_held, 0)
    # The rest of the pool went on meanwhile.
    assert_true(other > 0, "the other worker kept taking work")


def test_a_worker_marked_for_a_whole_machine_lease_is_emptied_not_refilled() raises:
    var w = World(LoadConfig())
    w.linux("a", 8, 32)
    w.linux("b", 8, 32)
    var short = Spec.flat("short", 1_000, 6, warm(1_000, 0))
    for _ in range(10):
        _ = w.submit_many(2, short)
        w.step()
    var whole = Spec.flat("whole", 8_000, 10, warm(8_000, 0))
    whole.kind = LeaseKind.WholeMachine
    whole.request_cpu = 8_000
    whole.limit = 32 * GIB
    whole.hint = Optional[Prediction]()
    var submitted = w.tick
    var op = w.submit(whole)
    for _ in range(30):
        _ = w.submit_many(2, short)
        w.step()
    var found = _first_start(w, "whole", submitted)
    assert_true(Bool(found), "the whole-machine lease starts")
    var started = found.value()
    assert_true(started <= submitted + 6 + 2, "started within the longest lease plus a round")
    var node = String()
    for s in w.starts:
        if s.operation == op:
            node = s.node.copy()
            break
    var refilled = 0
    var after = 0
    for s in w.starts:
        if s.class_ == "short" and s.node == node:
            if s.tick >= submitted and s.tick < started:
                refilled += 1
            if s.tick > started:
                after += 1
    assert_equal(refilled, 0, "the marked worker took small work")
    assert_true(after > 0, "small work returns to it afterwards")


def main() raises:
    test_h_a_rise_is_believed_at_once_and_stops_placement()
    test_h_the_idle_prelude_cannot_stack_beyond_the_floor()
    test_o_a_mass_cold_event_ramps_at_the_cap_and_the_bound_is_the_corrected_one()
    test_b_a_blocked_head_starts_within_the_bound_and_pools_do_not_meet()
    test_a_worker_marked_for_a_whole_machine_lease_is_emptied_not_refilled()
    print("test_load_sims_cpu_b: PASS")
