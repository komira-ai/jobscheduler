# =============================================================================
# test_load_sims_profile_cpu.mojo: simulations of admission by CPU profiles over
# the fluid model: what the per-minute rule admits that the flat one refuses, what
# the dilation and the horizon check keep out, what a wrong profile costs and how
# the shape guard ends it, and what the 30-minute charge does to short actions.
#
# The port of crates/js-sched/tests/load_sims_profile_cpu.rs: the tests
# p_non_overlapping_busy_phases_are_admitted_together_under_profiles,
# p_a_gap_under_twice_the_dilation_is_refused_at_first,
# p_two_busy_phases_at_minute_forty_are_refused_by_the_h_plus_check,
# q_a_wrong_profile_is_bounded_and_the_key_is_demoted_after_two_runs,
# q_a_shift_of_one_minute_is_absorbed_by_the_dilation,
# v_a_lease_longer_than_the_horizon_is_charged_its_remaining_maximum and
# af_short_actions_are_refused_by_the_tail_charge_unless_it_ends_at_their_life.
# Each bounds the true demand of the model (never the scheduler's own figures) and
# names the mechanism it exercises.
#
# A tick is a second; a profile minute is 60 ticks. Every curve is the dilated fit
# a curve source would give (two minutes either side).
#
# Differences from the Rust tests: the world is `js_sched.testing_world` and its
# curves are the scheduler's own `CurveBook`; the keys are of the class `sim`; a
# world that is not drained raises where Rust panics; the pair of runs left that
# Rust returns as a tuple is the `RunsLeft` the scheduler answers (`cpu`, `mem`).
#
# Catches: the per-minute rule missing; a busy phase that starts a little early
# not covered by the dilation; the check beyond the horizon missing; a wrong
# profile going unanswered, and the floor and the shape guard missing; a dilation
# that does not cover a phase one minute early; a lease longer than the horizon
# charged only for the next 30 minutes; the cost of charging a new lease for the
# whole horizon, and the setting that ends the charge at the expected life not
# removing it.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.admission.config import LoadConfig
from js_sched.scheduler.view import charged_ahead, load_counters, shape_demoted_runs
from js_sched.testing_load import Point, dilated, warm
from js_sched.testing_world import GIB, W, Phase, Spec, World, ph1
from js_types.sched import WorkKey, WorkerId
from js_types.sched.usage import key_hash

comptime BUSY: UInt32 = 58_000
comptime QUIET: UInt32 = 4_000
# The flat cost of both actions of sim p: two of them are 98 cores on 96.8.
comptime P_BAR: UInt64 = 49_000
# Sim q's actions: both keep 79 cores busy for 3 minutes, are predicted at 21
# cores and have the same curve shape as sim p's, six minutes apart.
comptime WRONG_BUSY: UInt32 = 79_000
comptime WRONG_P_BAR: UInt64 = 21_000


def _node(config: LoadConfig) raises -> World:
    """An 88-thread node that has measured (two readings in)."""
    var w = World(config)
    w.linux("n", 88, 512)
    w.run(10)
    return w^


def _shape(length: Int, busy_from: Int, busy_to: Int, busy_cores: UInt32, quiet: UInt32) -> List[UInt32]:
    """Millicores per minute of a run of `length` minutes that asks `busy_cores`
    during the minutes `busy_from` up to `busy_to` and `quiet` otherwise."""
    var out = List[UInt32]()
    for m in range(length):
        if m >= busy_from and m < busy_to:
            out.append(busy_cores)
        else:
            out.append(quiet)
    return out^


def _acting(class_: String, key: String, raw: List[UInt32], p_bar: UInt64) -> Spec:
    """An action of the key `key` that really asks `raw` millicores in each
    minute, predicted at `p_bar` (its flat cost)."""
    var spec = Spec.flat(class_, 0, 0, warm(p_bar, GIB))
    spec.key = Optional[String](key)
    var demand = List[Phase]()
    for c in raw:
        demand.append(Phase(60, UInt64(c)))
    spec.demand = demand^
    spec.mem = ph1(UInt64(len(raw)) * 60, GIB)
    return spec^


def _learn(mut w: World, key: String, raw: List[UInt32]) raises:
    """Gives `key` the dilated curve of `raw`."""
    var points = List[Point]()
    for c in raw:
        points.append(Point(c, GIB))
    w.set_curve(key, dilated(points, 2), 5)


def _first_start(w: World, class_: String) -> Optional[UInt64]:
    for s in w.starts:
        if s.class_ == class_:
            return Optional[UInt64](s.tick)
    return Optional[UInt64]()


def _drain(mut w: World, limit: UInt64) raises:
    """Runs until every submitted action has finished, then two more windows, so
    that the readings no longer show the load that has just ended."""
    for _ in range(Int(limit)):
        w.step()
        if w.all_finished():
            w.run(3 * W)
            return
    raise Error("not drained in " + String(limit) + " ticks: " + w.stats_text())


def test_p_non_overlapping_busy_phases_are_admitted_together_under_profiles() raises:
    var a = _shape(12, 0, 3, BUSY, QUIET)
    var b = _shape(12, 7, 10, BUSY, QUIET)
    var w = _node(LoadConfig())
    _learn(w, "pa", a)
    _learn(w, "pb", b)
    _ = w.submit(_acting("pa", "pa", a, P_BAR))
    _ = w.submit(_acting("pb", "pb", b, P_BAR))
    w.step()
    assert_equal(w.running_of("pa") + w.running_of("pb"), 2, "both at once")
    _drain(w, 900)
    assert_true(w.peak_demand("n") <= 96_800, "true demand within the 110% line")
    var c = load_counters(w.s)
    assert_equal(c.profile_cpu, UInt64(2))
    assert_equal(c.demotions_cpu, UInt64(0))

    var flat = LoadConfig()
    flat.profile = False
    flat.profile_memory = False
    var w2 = _node(flat)
    _ = w2.submit(_acting("pa", "pa", a, P_BAR))
    _ = w2.submit(_acting("pb", "pb", b, P_BAR))
    w2.run(100)
    assert_equal(w2.running_of("pb"), 0, "49 + 49 > 96.8 while A is busy")
    _drain(w2, 2_500)
    var started = _first_start(w2, "pb")
    assert_true(Bool(started), "B runs")
    assert_true(started.value() >= 730, "after A has finished")


def test_p_a_gap_under_twice_the_dilation_is_refused_at_first() raises:
    var a = _shape(12, 0, 3, BUSY, QUIET)
    var b = _shape(12, 6, 9, BUSY, QUIET)
    var w = _node(LoadConfig())
    _learn(w, "pa", a)
    _learn(w, "pb", b)
    _ = w.submit(_acting("pa", "pa", a, P_BAR))
    _ = w.submit(_acting("pb", "pb", b, P_BAR))
    w.run(30)
    assert_equal(w.running_of("pa"), 1)
    assert_equal(w.running_of("pb"), 0, "dilated busy phases of 0..4 and 4..10 meet")
    w.run(60)
    var started = _first_start(w, "pb")
    assert_true(Bool(started), "B is admitted once A has aged")
    assert_true(started.value() - 10 >= 60 and started.value() - 10 < 90, "B starts as A has aged")
    assert_true(w.peak_demand("n") <= 96_800, "the 110% line")


def test_p_two_busy_phases_at_minute_forty_are_refused_by_the_h_plus_check() raises:
    var long = _shape(45, 40, 43, BUSY, QUIET)
    var early = _shape(45, 20, 23, BUSY, QUIET)
    for which in range(2):
        var second = String("pb")
        var together = 0
        if which == 1:
            second = "pc"
            together = 1
        var w = _node(LoadConfig())
        _learn(w, "pa", long)
        if which == 0:
            _learn(w, second, long)
        else:
            _learn(w, second, early)
        _ = w.submit(_acting("pa", "pa", long, P_BAR))
        if which == 0:
            _ = w.submit(_acting("second", second, long, P_BAR))
        else:
            _ = w.submit(_acting("second", second, early, P_BAR))
        w.run(40)
        assert_equal(w.running_of("pa"), 1)
        assert_equal(w.running_of("second"), together, second)


def _pair_of(mut w: World, a: List[UInt32], b: List[UInt32]) raises:
    _ = w.submit(_acting("qa", "qa", a, WRONG_P_BAR))
    _ = w.submit(_acting("qb", "qb", b, WRONG_P_BAR))


def test_q_a_wrong_profile_is_bounded_and_the_key_is_demoted_after_two_runs() raises:
    var a = _shape(12, 0, 3, WRONG_BUSY, QUIET)
    var said = _shape(12, 7, 10, WRONG_BUSY, QUIET)
    var w = _node(LoadConfig())
    _learn(w, "qa", a)
    _learn(w, "qb", said)
    var qb = key_hash(WorkKey.new("sim", "qb"))
    for run in range(2):
        _pair_of(w, a, a)
        w.step()
        assert_equal(w.running_of("qa") + w.running_of("qb"), 2, "admitted together")
        _drain(w, 1_500)
        var left = shape_demoted_runs(w.s, qb)
        if run == 0:
            assert_equal(left.cpu, UInt32(0))
            assert_equal(left.mem, UInt32(0))
        else:
            assert_equal(left.cpu, UInt32(8))
            assert_equal(left.mem, UInt32(0))
    # k = 79 / 21 = 3.76: (3.76 / 0.75) * 96.8 = 485 cores.
    var limit = UInt64(96_800) * UInt64(WRONG_BUSY) // (WRONG_P_BAR * 750 // 1000)
    assert_true(
        w.peak_demand("n") > 96_800 and w.peak_demand("n") <= limit,
        "the wrong-profile limit",
    )
    var c = load_counters(w.s)
    assert_equal(c.demotions_cpu, UInt64(1))
    var qa = shape_demoted_runs(w.s, key_hash(WorkKey.new("sim", "qa")))
    assert_equal(qa.cpu, UInt32(0))
    assert_equal(qa.mem, UInt32(0))
    # The same pair again: B is charged its flat 21 cores beside A's 79 and is
    # refused.
    _pair_of(w, a, a)
    w.run(10)
    assert_equal(w.running_of("qa"), 1)
    assert_equal(w.running_of("qb"), 0)


def test_q_a_shift_of_one_minute_is_absorbed_by_the_dilation() raises:
    var a = _shape(12, 0, 3, WRONG_BUSY, QUIET)
    var said = _shape(12, 7, 10, WRONG_BUSY, QUIET)
    var early = _shape(12, 6, 9, WRONG_BUSY, QUIET)
    var w = _node(LoadConfig())
    _learn(w, "qa", a)
    _learn(w, "qb", said)
    for _ in range(3):
        _pair_of(w, a, early)
        w.step()
        assert_equal(w.running_of("qa") + w.running_of("qb"), 2)
        _drain(w, 1_000)
    assert_true(w.peak_demand("n") <= 96_800, "the 110% line")
    var c = load_counters(w.s)
    assert_equal(c.demotions_cpu, UInt64(0))
    assert_equal(c.misfit_cpu_minutes, UInt64(0))


def _ahead(w: World, minutes: UInt32) raises -> UInt64:
    var got = charged_ahead(w.s, WorkerId.new("n"), minutes)
    assert_true(Bool(got), "registered")
    return got.value().cpu_millis


def test_v_a_lease_longer_than_the_horizon_is_charged_its_remaining_maximum() raises:
    var run = _shape(90, 40, 43, BUSY, QUIET)
    # A curve has 64 points; the last stands for every later minute.
    var long = List[UInt32]()
    for i in range(64):
        long.append(run[i])
    var w = _node(LoadConfig())
    _learn(w, "pa", long)
    _learn(w, "pb", long)
    _ = w.submit(_acting("pa", "pa", run, P_BAR))
    _ = w.submit(_acting("pb", "pb", run, P_BAR))
    w.step()
    assert_equal(w.running_of("pb"), 0, "the pair is refused")
    assert_equal(_ahead(w, 10), UInt64(36_750), "nothing busy inside the horizon")
    assert_equal(_ahead(w, 31), UInt64(58_000), "beyond it the busy phase")
    # The busy phase reaches minute 44: until A is 15 minutes old, the H+ slot
    # holds it.
    while _ahead(w, 31) == 58_000:
        assert_equal(w.running_of("pb"), 0, "B waits")
        w.step()
    assert_equal(w.tick, UInt64(10 + 15 * 60), "the reading that gives A its fifteenth minute")
    assert_equal(_ahead(w, 25), UInt64(58_000), "minute 40 is inside the horizon now")
    assert_equal(_ahead(w, 31), UInt64(36_750), "and from minute 45 on only the tail")
    w.step()
    assert_equal(w.running_of("pb"), 1, "B is admitted at once")


@fieldwise_init
struct _Stream(Copyable, Movable):
    """What a stream of short actions makes of a node that holds one long action
    with a late busy phase: the actions that started, the 95th percentile of
    their waits in ticks, and the requests the load kept out."""

    var started: UInt64
    var p95: UInt64
    var blocked: UInt64


def _sorted(var values: List[UInt64]) -> List[UInt64]:
    for i in range(1, len(values)):
        var j = i
        while j > 0 and values[j - 1] > values[j]:
            var held = values[j - 1]
            values[j - 1] = values[j]
            values[j] = held
            j -= 1
    return values^


def _stream(config: LoadConfig) raises -> _Stream:
    """Sim af's world: a long action `lg` (25 minutes, 94 cores busy in minutes 12
    to 16, predicted at 28 cores) placed first, then two 30-second one-core
    actions a second for 300 seconds, none with a curve of its own and every one
    with a P90 life of a minute; 150 seconds more to finish."""
    var raw = _shape(25, 12, 17, 94_000, QUIET)
    var w = _node(config)
    _learn(w, "lg", raw)
    w.set_life("lg", 25)
    w.set_life_all(1)
    _ = w.submit(_acting("lg", "lg", raw, 28_000))
    w.step()
    var short = Spec.flat("short", 1_000, 30, warm(1_000, GIB // 4))
    for _ in range(300):
        _ = w.submit_many(2, short)
        w.step()
    w.run(150)
    var waits = _sorted(w.stat("short").waits.copy())
    return _Stream(
        w.stat("short").started,
        waits[len(waits) * 95 // 100],
        load_counters(w.s).blocked,
    )


def test_af_short_actions_are_refused_by_the_tail_charge_unless_it_ends_at_their_life() raises:
    var flat_config = LoadConfig()
    flat_config.profile = False
    flat_config.profile_memory = False
    var flat = _stream(flat_config)
    assert_equal(flat.started, UInt64(600))
    assert_equal(flat.p95, UInt64(0))
    assert_equal(flat.blocked, UInt64(0))
    var tail_config = LoadConfig()
    tail_config.expected_life_delta_minutes = Optional[UInt32]()
    var tail = _stream(tail_config)
    assert_true(tail.blocked > 0, "the refusals the tail charge causes")
    assert_true(tail.started * 4 < flat.started, "few started")
    assert_true(tail.p95 * 10 > flat.p95 * 11, "p95 wait")
    var life = _stream(LoadConfig())
    assert_equal(life.started, flat.started)
    assert_equal(life.blocked, UInt64(0))
    assert_true(life.p95 * 10 <= flat.p95 * 11, "p95 wait")


def main() raises:
    test_p_non_overlapping_busy_phases_are_admitted_together_under_profiles()
    test_p_a_gap_under_twice_the_dilation_is_refused_at_first()
    test_p_two_busy_phases_at_minute_forty_are_refused_by_the_h_plus_check()
    test_q_a_wrong_profile_is_bounded_and_the_key_is_demoted_after_two_runs()
    test_q_a_shift_of_one_minute_is_absorbed_by_the_dilation()
    test_v_a_lease_longer_than_the_horizon_is_charged_its_remaining_maximum()
    test_af_short_actions_are_refused_by_the_tail_charge_unless_it_ends_at_their_life()
    print("test_load_sims_profile_cpu: PASS")
