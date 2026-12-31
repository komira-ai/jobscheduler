# =============================================================================
# test_load_sims_profile_mem.mojo: simulations of admission by memory curves over
# the fluid model: a lease released at its peak, a lease past its curve, the kill
# at the lease's own limit and the demotion it leads to, a misfit shared by many
# keys and the node guard on flat memory.
#
# The port of crates/js-sched/tests/load_sims_profile_mem.rs: the tests
# r_a_second_lease_is_admitted_once_the_first_is_past_its_peak,
# r_a_lease_above_its_curve_is_charged_its_working_set,
# r_two_kills_at_the_limit_in_a_row_charge_the_key_flat_for_eight_runs,
# u_a_misfit_every_third_run_is_demoted_and_every_fifth_run_is_not,
# u_a_misfit_shared_by_twenty_keys_is_bounded_by_the_limits,
# w_the_flat_memory_guard_refuses_at_the_flat_sum_and_bounds_the_node,
# x_a_retry_waits_for_the_flat_booking_that_blocks_it_and_then_runs and
# x_a_retry_waits_for_a_curve_charged_booking_that_blocks_it_by_flat_cost. Each
# bounds the true memory of the model (never the scheduler's own figures) and
# names the mechanism it exercises.
#
# A tick is a second; a profile minute is 60 ticks.
#
# Differences from the Rust tests: the world is `js_sched.testing_world` and its
# curves are the scheduler's own `CurveBook`; the keys are of the class `sim`; a
# world that is not drained raises where Rust panics; the pattern of a key's runs
# is a list of peaks in bytes where 0 is a run that holds its curve; the pair of
# runs left that Rust returns as a tuple is the `RunsLeft` the scheduler answers
# (`cpu`, `mem`).
#
# Catches: memory charged as the point of the curve or as the flat peak held to
# the end; a lease above its curve charged the curve; the kill at the lease's own
# limit not a misfit, the retry judged as a run of the curve, and the demotion
# lasting the wrong number of runs; the second trigger (3 of 10) missing or the
# first (2 of 3) off; the ladder and the per-lease limit not bounding a misfit
# shared by many keys; the node guard on flat memory missing; a retry charged flat
# that is refused with no end or not refused while the flat charges say it does
# not fit.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.scheduler.view import load_counters, load_view, shape_demoted_runs
from js_sched.testing_load import Point, warm
from js_sched.testing_world import GIB, W, Phase, Spec, World, ph1, ph2
from js_types.sched import WorkKey, WorkerId
from js_types.sched.usage import key_hash


def _node(config: LoadConfig, cores: UInt64, gib: UInt64) raises -> World:
    """A node of `cores` cores and `gib` GiB that has measured (two readings
    in)."""
    var w = World(config)
    w.linux("n", cores, gib)
    w.run(10)
    return w^


def _one(cores: UInt32, ws: UInt64) -> List[Point]:
    var out = List[Point]()
    out.append(Point(cores, ws))
    return out^


def _holding(key: String, total: UInt64, var mem: List[Phase], limit: UInt64, flat: UInt64) -> Spec:
    """An action of the key `key` that holds `mem` (ticks, bytes) over its run of
    `total` ticks and one core, with the cgroup limit `limit`, predicted at `flat`
    bytes."""
    var spec = Spec.flat(key, 1_000, total, warm(1_000, flat))
    spec.key = Optional[String](key)
    spec.limit = limit
    spec.mem = mem^
    return spec^


def _first_start(w: World, class_: String) -> Optional[UInt64]:
    for s in w.starts:
        if s.class_ == class_:
            return Optional[UInt64](s.tick)
    return Optional[UInt64]()


def _drain(mut w: World, limit: UInt64) raises:
    """Runs until every submitted action has finished, then two more windows."""
    for _ in range(Int(limit)):
        w.step()
        if w.all_finished():
            w.run(3 * W)
            return
    raise Error("not drained in " + String(limit) + " ticks: " + w.stats_text())


def _curves_alone() -> LoadConfig:
    """The default settings without the node guard on flat memory, which would
    refuse by the leases' flat costs (two of 8 GiB on 15 GiB; twenty of more than
    2 GiB on 40) before the curves are asked: these sims show the curve rule and
    the limits alone."""
    var config = LoadConfig()
    config.flat_memory_slack_permille = Optional[UInt32]()
    return config


def test_r_a_second_lease_is_admitted_once_the_first_is_past_its_peak() raises:
    var w = _node(_curves_alone(), 8, 15)
    var per_minute = List[Point]()
    per_minute.append(Point(1_000, 2 * GIB))
    per_minute.append(Point(1_000, 8 * GIB))
    per_minute.append(Point(1_000, 8 * GIB))
    per_minute.append(Point(1_000, GIB))
    w.set_curve("m1", per_minute, 5)
    w.set_curve("m2", per_minute, 5)
    var shape = ph2(60, 2 * GIB, 120, 8 * GIB)
    shape.append(Phase(120, GIB))
    _ = w.submit(_holding("m1", 300, shape.copy(), 12 * GIB, 8 * GIB))
    _ = w.submit(_holding("m2", 300, shape^, 12 * GIB, 8 * GIB))
    w.run(300)
    var m1 = _first_start(w, "m1")
    var m2 = _first_start(w, "m2")
    assert_true(Bool(m1) and Bool(m2), "both start")
    assert_equal(m1.value(), UInt64(10))
    assert_equal(m2.value(), UInt64(190), "three minutes after the first")
    assert_true(w.peak_memory("n") <= 15 * GIB, "the node's memory")


def test_r_a_lease_above_its_curve_is_charged_its_working_set() raises:
    var w = _node(LoadConfig(), 8, 15)
    w.set_curve("p", _one(1_000, 8 * GIB), 5)
    w.set_curve("m3", _one(1_000, 4 * GIB), 5)
    w.set_curve("n", _one(1_000, 2 * GIB), 5)
    _ = w.submit(_holding("p", 300, ph1(300, GIB), 12 * GIB, 8 * GIB))
    _ = w.submit(_holding("m3", 300, ph1(300, 9 * GIB), 12 * GIB, 4 * GIB))
    w.run(60)
    assert_equal(
        load_counters(w.s).misfit_memory_minutes,
        UInt64(1),
        "the minute that used 9 against 4",
    )
    _ = w.submit(_holding("n", 100, ph1(100, GIB), 12 * GIB, 2 * GIB))
    w.run(100)
    assert_equal(w.running_of("n"), 0, "9 + 8 + 2 > 15")
    _drain(w, 600)
    var started = _first_start(w, "n")
    assert_true(Bool(started), "it runs after m3")
    assert_true(started.value() >= 300, "after m3 ends")


@fieldwise_init
struct _Runs(Movable):
    """A world after a pattern of runs of one key, the kills so far after each
    run, and the runs the shape guard still charges the key's memory flat after
    each."""

    var world: World
    var kills: List[UInt64]
    var left: List[UInt32]


def _runs_of(pattern: List[UInt64]) raises -> _Runs:
    """Runs `pattern` of the key `k` one run after another on a 64 GiB node, each
    run's limit being the booking the earlier kills taught (the ladder: 4, 16, 32
    GiB, the node). A pattern entry of 0 is a run that holds its curve's 2 GiB, a
    peak is one that holds it for a minute and then that many bytes."""
    var w = _node(LoadConfig(), 8, 64)
    w.set_curve("k", _one(1_000, 2 * GIB), 5)
    var k = key_hash(WorkKey.new("sim", "k"))
    var kills = List[UInt64]()
    var left = List[UInt32]()
    for peak in pattern:
        var mem = ph1(180, 2 * GIB)
        if peak != 0:
            mem = ph2(60, 2 * GIB, 120, peak)
        _ = w.submit(_holding("k", 180, mem^, 4 * GIB, 2 * GIB))
        _drain(w, 2_000)
        kills.append(w.stat("k").killed)
        left.append(shape_demoted_runs(w.s, k).mem)
    return _Runs(w^, kills^, left^)


def test_r_two_kills_at_the_limit_in_a_row_charge_the_key_flat_for_eight_runs() raises:
    var pattern = List[UInt64]()
    pattern.append(8 * GIB)
    pattern.append(20 * GIB)
    for _ in range(10):
        pattern.append(0)
    var got = _runs_of(pattern)
    assert_equal(got.kills[0], UInt64(1))
    assert_equal(got.kills[1], UInt64(2))
    for i in range(2, len(got.kills)):
        assert_equal(got.kills[i], UInt64(2), "no kill after the demotion")
    assert_equal(got.left[0], UInt32(0))
    assert_equal(got.left[1], UInt32(8))
    var rest = List[UInt32]()
    for v in range(7, 0, -1):
        rest.append(UInt32(v))
    for _ in range(3):
        rest.append(0)
    for i in range(len(rest)):
        assert_equal(got.left[2 + i], rest[i])
    var c = load_counters(got.world.s)
    assert_equal(c.demotions_memory, UInt64(1))
    assert_equal(c.demotions_cpu, UInt64(0))
    # The profile placements: runs 1 and 2, then the run after the eight flat
    # ones, and all three after it that hold the curve; the retries and the flat
    # runs are not.
    assert_equal(c.profile_memory, UInt64(2 + 2))


def test_u_a_misfit_every_third_run_is_demoted_and_every_fifth_run_is_not() raises:
    var g0 = 8 * GIB
    var g1 = 20 * GIB
    var g2 = 40 * GIB
    var third = _pat(g0, 2, g1, 2, g2)
    var got = _runs_of(third)
    assert_equal(got.kills[len(got.kills) - 1], UInt64(3))
    for i in range(6):
        assert_equal(got.left[i], UInt32(0))
    assert_equal(got.left[6], UInt32(8), "the third kill trips it")
    var fifth = _pat(g0, 4, g1, 4, g2)
    var got2 = _runs_of(fifth)
    assert_equal(got2.kills[len(got2.kills) - 1], UInt64(3), "killed every time")
    for l in got2.left:
        assert_equal(l, UInt32(0), "never demoted")


def _pat(a: UInt64, gap1: Int, b: UInt64, gap2: Int, c: UInt64) -> List[UInt64]:
    """The peaks `a`, `b`, `c` of a pattern with `gap1` holding runs after the
    first and `gap2` after the second."""
    var out = List[UInt64]()
    out.append(a)
    for _ in range(gap1):
        out.append(0)
    out.append(b)
    for _ in range(gap2):
        out.append(0)
    out.append(c)
    return out^


def _keys() -> List[String]:
    var out = List[String]()
    for i in range(20):
        var tens = i // 10
        var ones = i % 10
        out.append("u" + String(tens) + String(ones))
    return out^


# The cgroup limit of a lease booked at 4 GiB: 1.5 times that and 512 MiB.
comptime _LIMIT: UInt64 = 6 * GIB + 512 * (1 << 20)


def _misfitting(mut w: World, keys: List[String]) raises:
    """Twenty keys with learned curves of 2 GiB, each booked at 4 GiB, that all
    hold 2 GiB for a minute and then ask for 8 GiB: past the 6.5 GiB limit of
    their cgroup."""
    for key in keys:
        w.set_curve(key, _one(1_000, 2 * GIB), 5)
        _ = w.submit(_holding(key, 180, ph2(60, 2 * GIB, 120, 8 * GIB), _LIMIT, 4 * GIB))


def _running_of_all(w: World, keys: List[String]) -> Int:
    var total = 0
    for key in keys:
        total += w.running_of(key)
    return total


def test_u_a_misfit_shared_by_twenty_keys_is_bounded_by_the_limits() raises:
    var keys = _keys()
    var w = _node(_curves_alone(), 88, 40)
    _misfitting(w, keys)
    w.step()
    assert_equal(w.running_of("u00"), 1)
    assert_equal(_running_of_all(w, keys), 20)
    var n = WorkerId.new("n")
    var flat_after = UInt64(0)
    for _ in range(3_000):
        w.step()
        if w.tick > 100:
            var view = load_view(w.s, n).value().copy()
            flat_after = max(flat_after, view.predicted_memory_bytes)
        if w.all_finished():
            break
    var killed = UInt64(0)
    var finished = UInt64(0)
    for key in keys:
        killed += w.stat(key).killed
        finished += w.stat(key).finished
    assert_equal(killed, UInt64(20))
    assert_equal(finished, UInt64(20))
    var peak = w.peak_memory("n")
    assert_true(peak > 40 * GIB, "past the sum of the curves")
    assert_true(peak <= 40 * GIB + 20 * (_LIMIT - 2 * GIB), "the sum of the limits")
    var c = load_counters(w.s)
    assert_equal(c.profile_memory, UInt64(20), "the retries were flat")
    assert_equal(c.demotions_memory, UInt64(0), "the retries were flat")
    assert_true(flat_after <= 40 * GIB, "the retries at their rung")


def test_w_the_flat_memory_guard_refuses_at_the_flat_sum_and_bounds_the_node() raises:
    var keys = _keys()
    var guarded = LoadConfig()
    guarded.flat_memory_slack_permille = Optional[UInt32](UInt32(250))
    var w = _node(guarded, 88, 40)
    _misfitting(w, keys)
    w.step()
    assert_equal(_running_of_all(w, keys), 12, "12 * 4 <= 50 < 13 * 4")
    for _ in range(4_000):
        w.step()
        if w.all_finished():
            break
    var finished = UInt64(0)
    for key in keys:
        finished += w.stat(key).finished
    assert_equal(finished, UInt64(20))
    var peak = w.peak_memory("n")
    assert_true(peak <= 40 * GIB * 163 * 125 // 10_000, "the node's memory")
    # A whole-host action: the guard does not apply to it.
    w.set_curve("whole", _one(1_000, GIB), 5)
    _ = w.submit(_holding("whole", 30, ph1(30, GIB), 40 * GIB, 40 * GIB))
    w.run(2)
    assert_equal(w.running_of("whole"), 1)


def _retry_beside_a_big_booking(config: LoadConfig, o_curve: Bool) raises -> World:
    """A key that peaks at 10 GiB where its curve says 1 and its limit is 4,
    beside `o`, which books 20 GiB and holds 1 for 600 ticks, on a 32 GiB node;
    `o` has a curve (1 GiB) when `o_curve` is set. `k` starts, is killed at its
    limit and its retry (the 16 GiB rung, charged flat) is placed or refused.
    Returns the world after `k` is killed."""
    var w = _node(config, 8, 32)
    if o_curve:
        w.set_curve("o", _one(1_000, GIB), 5)
    w.set_curve("k", _one(1_000, GIB), 5)
    _ = w.submit(_holding("o", 600, ph1(600, GIB), 20 * GIB, 20 * GIB))
    w.run(5)
    _ = w.submit(_holding("k", 150, ph2(30, GIB, 120, 10 * GIB), 4 * GIB, 2 * GIB))
    # The first run fits (2 + 20 <= 32) and the kill at 4 GiB comes within a
    # minute.
    w.run(120)
    assert_equal(w.stat("k").killed, UInt64(1), w.stats_text())
    return w^


def _retry_start(w: World) raises -> UInt64:
    """The tick the second run of `k` started."""
    var seen = 0
    for s in w.starts:
        if s.class_ == "k":
            seen += 1
            if seen == 2:
                return s.tick
    raise Error("the retry never started")


def test_x_a_retry_waits_for_the_flat_booking_that_blocks_it_and_then_runs() raises:
    var w = _retry_beside_a_big_booking(LoadConfig(), False)
    assert_equal(w.running_of("k"), 0, "refused beside o by the flat sum")
    assert_equal(w.running_of("o"), 1)
    assert_equal(w.stat("k").started, UInt64(1))
    _drain(w, 2_000)
    assert_equal(w.stat("o").finished, UInt64(1))
    assert_equal(w.stat("k").finished, UInt64(1))
    assert_equal(w.stat("k").started, UInt64(2), "one kill, one retry")
    var o_started = _first_start(w, "o").value()
    var retry = _retry_start(w)
    assert_true(retry >= o_started + 600, "the retry started while o still ran")


def test_x_a_retry_waits_for_a_curve_charged_booking_that_blocks_it_by_flat_cost() raises:
    var w = _retry_beside_a_big_booking(LoadConfig(), True)
    assert_equal(w.running_of("k"), 0, "refused beside o by the flat sum")
    assert_equal(w.running_of("o"), 1)
    _drain(w, 2_000)
    assert_equal(w.stat("k").finished, UInt64(1))
    assert_equal(w.stat("k").started, UInt64(2), "one kill, one retry")
    var o_started = _first_start(w, "o").value()
    var retry = _retry_start(w)
    assert_true(retry >= o_started + 600, "the retry started while o still ran")


def main() raises:
    test_r_a_second_lease_is_admitted_once_the_first_is_past_its_peak()
    test_r_a_lease_above_its_curve_is_charged_its_working_set()
    test_r_two_kills_at_the_limit_in_a_row_charge_the_key_flat_for_eight_runs()
    test_u_a_misfit_every_third_run_is_demoted_and_every_fifth_run_is_not()
    test_u_a_misfit_shared_by_twenty_keys_is_bounded_by_the_limits()
    test_w_the_flat_memory_guard_refuses_at_the_flat_sum_and_bounds_the_node()
    test_x_a_retry_waits_for_the_flat_booking_that_blocks_it_and_then_runs()
    test_x_a_retry_waits_for_a_curve_charged_booking_that_blocks_it_by_flat_cost()
    print("test_load_sims_profile_mem: PASS")
