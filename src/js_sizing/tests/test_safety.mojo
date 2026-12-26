# =============================================================================
# test_safety.mojo: the safety state machine: kill floors, kill events, decay of
# a floor and the raise-only window.
#
# The ported tests of crates/js-sizing/src/tests/safety.rs:
# a_kill_sets_the_key_floor_above_the_booking,
# a_kill_without_a_rung_floors_one_step_above_the_booking,
# a_short_kill_still_sets_the_floor, a_node_pressure_kill_sets_no_floor,
# a_burst_of_kills_is_one_event, a_recurring_heavy_mode_never_decays_the_floor,
# the_floor_halves_after_256_runs_without_the_heavy_mode,
# the_floor_needs_seven_days_as_well_as_256_runs,
# a_heavy_day_this_week_holds_the_floor,
# a_clock_behind_the_last_sighting_is_ignored,
# two_kills_in_256_runs_make_the_key_raise_only,
# the_second_kill_must_be_within_256_runs, a_kill_at_the_ceiling_is_still_an_event,
# a_late_kill_with_a_higher_rung_raises_the_floor_in_the_same_event and
# the_kill_floor_rule_counts_events_and_stays_under_the_host.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    Estimate,
    Fallback,
    GIB,
    Hint,
    Instance,
    Key,
    Level,
    MIB,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    KillFloor,
    kill_floor,
    floor_ceiling,
)


comptime DAY = Day(100)


def _key(basis: Basis, cfg: Optional[UInt64]) -> Key:
    var hash = Optional[Cfg]()
    if cfg:
        hash = Cfg(cfg.value())
    return Key(Instance("main"), PlatformClass("linux-x86_64"), basis, Shape(7), hash)


def _linux(cfg: UInt64) -> Key:
    return _key(Basis.Cgroup, cfg)


def _success(peak: UInt64) -> Run:
    """A success that used `peak`, booked high enough never to have touched its
    limit."""
    var booked = peak
    if booked < 4 * GIB:
        booked = 4 * GIB
    return Run(Outcome.Success, 2000000, peak, booked, None, 0, 0, 0, None, None, False)


def _kill(booked: UInt64, used: UInt64, raised: Optional[UInt64]) -> Run:
    """An own-limit kill of an attempt booked at `booked` that had used
    `used`."""
    var run = _success(0)
    run.outcome = Outcome.OwnLimitKill
    run.peak_memory_bytes = used
    run.booked_memory_bytes = booked
    run.raised_memory_bytes = raised
    return run^


def _heavy_kill() -> Run:
    """The kill that sets a 16 GiB floor (booked 4 GiB, ladder retries at 16
    GiB)."""
    return _kill(4 * GIB, 6 * GIB + GIB // 2, 16 * GIB)


def _feed_on(mut s: Summaries, key: Key, run: Run, times: Int, day: Day):
    for _ in range(times):
        _ = s.observe(key, run, day, Bounds.default())


def _feed(mut s: Summaries, key: Key, run: Run, times: Int):
    _feed_on(s, key, run, times, DAY)


struct _Answer(Copyable, Movable):
    """What `Summaries.estimate` answered: an estimate, or the fallback it
    raised."""

    var ok: Bool
    var fallback: Fallback
    var est: Estimate

    def __init__(out self, ok: Bool, fallback: Fallback, est: Estimate):
        self.ok = ok
        self.fallback = fallback
        self.est = est


def _ask(s: Summaries, key: Key, day: Day, bounds: Bounds, hint: Hint) -> _Answer:
    try:
        return _Answer(True, Fallback.Missing, s.estimate(key, day, bounds, hint))
    except e:
        return _Answer(False, e, Estimate(0, 0, Level.L1, 0))


def _estimate(s: Summaries, key: Key) -> _Answer:
    return _ask(s, key, DAY, Bounds.default(), Hint())


def _memory(s: Summaries, key: Key) raises -> UInt64:
    var answer = _estimate(s, key)
    assert_true(answer.ok)
    return answer.est.memory_bytes


def _floor(s: Summaries, key: Key) -> UInt64:
    return s.key_floor(key, Bounds.default())


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


def _at(s: Summaries, k: Key, day: Day) -> _Answer:
    return _ask(s, k, day, Bounds.default(), Hint())


def _kill_on(mut s: Summaries, k: Key, run: Run, day: Day):
    _ = s.observe(k, run, day, Bounds.default())


def test_a_kill_sets_the_key_floor_above_the_booking() raises:
    var s = Summaries()
    var k = _linux(1)
    _kill_on(s, k, _kill(4 * GIB, 6 * GIB, 16 * GIB), DAY)
    assert_equal(_floor(s, k), 16 * GIB)
    assert_equal(_summary(s, k).oom_floor(), 16 * GIB)
    assert_true(_memory(s, k) >= 16 * GIB)


def test_a_kill_without_a_rung_floors_one_step_above_the_booking() raises:
    var s = Summaries()
    var k = _linux(1)
    _kill_on(s, k, _kill(4 * GIB, GIB, None), DAY)
    assert_equal(_floor(s, k), 4 * GIB + 256 * MIB)
    _kill_on(s, k, _kill(4 * GIB, GIB, GIB), DAY)
    assert_equal(_floor(s, k), 4 * GIB + 256 * MIB)
    assert_true(_memory(s, k) > 4 * GIB)


def test_a_short_kill_still_sets_the_floor() raises:
    var s = Summaries()
    var k = _linux(1)
    var run = _heavy_kill()
    run.wall_us = 0
    assert_false(Bool(s.observe(k, run, DAY, Bounds.default()).memory))
    assert_equal(_floor(s, k), 16 * GIB)


def test_a_node_pressure_kill_sets_no_floor() raises:
    var s = Summaries()
    var k = _linux(1)
    var run = _heavy_kill()
    run.outcome = Outcome.NodePressureKill
    var seen = s.observe(k, run, DAY, Bounds.default())
    assert_false(Bool(seen.memory))
    assert_equal(_summary(s, k).samples(), UInt64(1))
    assert_equal(_floor(s, k), UInt64(0))
    assert_false(_summary(s, k).raise_only(DAY))


def test_a_burst_of_kills_is_one_event() raises:
    var s = Summaries()
    var k = _linux(1)
    for _ in range(50):
        _kill_on(s, k, _heavy_kill(), DAY)
    assert_false(_summary(s, k).raise_only(DAY))
    assert_equal(_floor(s, k), 16 * GIB)
    for _ in range(50):
        assert_true(_memory(s, k) >= 16 * GIB)
    # A kill of an attempt booked at the raised rung is a new event, and the
    # second within 256 runs.
    _kill_on(s, k, _kill(16 * GIB, 0, 32 * GIB), DAY)
    assert_true(_summary(s, k).raise_only(DAY))
    assert_equal(_floor(s, k), 32 * GIB)


def test_a_recurring_heavy_mode_never_decays_the_floor() raises:
    var s = Summaries()
    var k = _linux(1)
    _ = s.observe(k, _heavy_kill(), DAY, Bounds.default())
    for i in range(1, 3001):
        var peak = 500 * MIB
        if i % 30 == 0:
            peak = 9 * GIB
        _feed_on(s, k, _success(peak), 1, Day(DAY.value + UInt32(i // 20)))
        assert_equal(s.key_floor(k, Bounds.default()), 16 * GIB)


def test_the_floor_halves_after_256_runs_without_the_heavy_mode() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    _ = s.observe(k, _heavy_kill(), DAY, b)
    # Every run is on day 10 or later, so only the run count can hold the
    # floor.
    var day = Day(DAY.value + 10)
    _feed_on(s, k, _success(500 * MIB), 255, day)
    assert_equal(s.key_floor(k, b), 16 * GIB)
    _feed_on(s, k, _success(500 * MIB), 1, day)
    assert_equal(s.key_floor(k, b), 8 * GIB)
    var now: List[UInt64] = [8, 4, 2, 1]
    var next: List[UInt64] = [4, 2, 1, 0]
    for i in range(4):
        day = Day(day.value + 8)
        _feed_on(s, k, _success(500 * MIB), 255, day)
        assert_equal(s.key_floor(k, b), now[i] * GIB)
        _feed_on(s, k, _success(500 * MIB), 1, day)
        assert_equal(s.key_floor(k, b), next[i] * GIB)


def test_the_floor_needs_seven_days_as_well_as_256_runs() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    _ = s.observe(k, _heavy_kill(), DAY, b)
    _feed(s, k, _success(500 * MIB), 600)
    assert_equal(_floor(s, k), 16 * GIB)
    _feed_on(s, k, _success(500 * MIB), 1, Day(DAY.value + 6))
    assert_equal(s.key_floor(k, b), 16 * GIB)
    _feed_on(s, k, _success(500 * MIB), 1, Day(DAY.value + 7))
    assert_equal(s.key_floor(k, b), 8 * GIB)


def test_a_heavy_day_this_week_holds_the_floor() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    _ = s.observe(k, _heavy_kill(), DAY, b)
    _feed(s, k, _success(9 * GIB), 1)
    _feed(s, k, _success(500 * MIB), 300)
    assert_true(_summary(s, k).long_max() < 9 * GIB)
    _feed_on(s, k, _success(500 * MIB), 1, Day(DAY.value + 7))
    # 9 GiB, seven days ago, is half of 16 GiB.
    assert_equal(s.key_floor(k, b), 16 * GIB)
    _feed_on(s, k, _success(500 * MIB), 1, Day(DAY.value + 9))
    # Nine days ago is out of the week.
    assert_equal(s.key_floor(k, b), 8 * GIB)


def test_a_clock_behind_the_last_sighting_is_ignored() raises:
    var s = Summaries()
    var k = _linux(1)
    var b = Bounds.default()
    _ = s.observe(k, _heavy_kill(), DAY, b)
    _ = s.observe(k, _kill(16 * GIB, 0, 32 * GIB), DAY, b)
    var summary = _summary(s, k)
    assert_true(summary.raise_only(Day(DAY.value + 6)))
    assert_false(summary.raise_only(Day(DAY.value + 7)))
    _feed_on(s, k, _success(GIB), 1, Day(DAY.value + 10))
    _feed_on(s, k, _success(GIB), 1, Day(DAY.value - 50))
    summary = _summary(s, k)
    assert_equal(summary.last_seen(), Day(DAY.value + 10))
    # 5 is behind the sighting at 10.
    assert_false(summary.raise_only(Day(DAY.value + 5)))


def test_two_kills_in_256_runs_make_the_key_raise_only() raises:
    var s = Summaries()
    var k = _linux(1)
    _kill_on(s, k, _kill(GIB, 2 * GIB, GIB * 5 // 4), DAY)
    _feed(s, k, _success(GIB), 100)
    # One kill: lowered below the default.
    assert_equal(_memory(s, k), 2816 * MIB)
    _kill_on(s, k, _kill(GIB * 5 // 4, 0, 2 * GIB), DAY)
    assert_equal(_summary(s, k).oom_floor(), 2 * GIB)
    # Raise-only: not below the default.
    assert_equal(_memory(s, k), 4 * GIB)
    assert_equal(_at(s, k, Day(DAY.value + 6)).est.memory_bytes, 4 * GIB)
    # The seventh day lowers again.
    assert_equal(_at(s, k, Day(DAY.value + 7)).est.memory_bytes, 2816 * MIB)


def test_the_second_kill_must_be_within_256_runs() raises:
    var b = Bounds.default()
    var betweens: List[Int] = [254, 255]
    var raise_only: List[Bool] = [True, False]
    for i in range(2):
        var s = Summaries()
        var k = _linux(1)
        _ = s.observe(k, _heavy_kill(), DAY, b)
        _feed(s, k, _success(500 * MIB), betweens[i])
        _ = s.observe(k, _kill(16 * GIB, 0, 32 * GIB), DAY, b)
        assert_equal(_summary(s, k).raise_only(DAY), raise_only[i])


def test_a_kill_at_the_ceiling_is_still_an_event() raises:
    var b = Bounds.default()
    b.host_memory = 8 * GIB
    var s = Summaries()
    var k = _linux(1)
    _ = s.observe(k, _kill(4 * GIB, 0, 16 * GIB), DAY, b)
    assert_equal(s.key_floor(k, b), 8 * GIB - 256 * MIB)
    _ = s.observe(k, _kill(8 * GIB - 256 * MIB, 0, None), DAY, b)
    assert_true(_summary(s, k).raise_only(DAY))
    assert_equal(s.key_floor(k, b), 8 * GIB - 256 * MIB)


def test_a_late_kill_with_a_higher_rung_raises_the_floor_in_the_same_event() raises:
    var s = Summaries()
    var k = _linux(1)
    _ = s.observe(k, _heavy_kill(), DAY, Bounds.default())
    _ = s.observe(k, _kill(4 * GIB, 0, 20 * GIB), DAY, Bounds.default())
    assert_equal(_floor(s, k), 20 * GIB)
    assert_false(_summary(s, k).raise_only(DAY))


def test_the_kill_floor_rule_counts_events_and_stays_under_the_host() raises:
    var first = kill_floor(0, 4 * GIB, 16 * GIB, 64 * GIB)
    assert_true(first == KillFloor(16 * GIB, True, True))
    # Booked below the floor in force: the same event, and no higher floor.
    var burst = kill_floor(16 * GIB, 4 * GIB, 16 * GIB, 64 * GIB)
    assert_true(burst == KillFloor(16 * GIB, False, False))
    # Booked at the floor: a new event, one rung up.
    var next = kill_floor(16 * GIB, 16 * GIB, 32 * GIB, 64 * GIB)
    assert_true(next == KillFloor(32 * GIB, True, True))
    # No rung given: one step above the booking.
    assert_equal(kill_floor(0, 4 * GIB, None, 64 * GIB).floor, 4 * GIB + 256 * MIB)
    # The rung is the whole host: the floor stays strictly below it.
    var capped = kill_floor(0, 32 * GIB, 64 * GIB, 64 * GIB)
    assert_equal(capped.floor, 64 * GIB - 256 * MIB)
    assert_equal(floor_ceiling(64 * GIB), 64 * GIB - 256 * MIB)
    assert_equal(floor_ceiling(64 * GIB + 1), 64 * GIB)
    # A node with no memory leaves no floor.
    assert_equal(kill_floor(0, 4 * GIB, 16 * GIB, 0).floor, UInt64(0))
    assert_equal(floor_ceiling(0), UInt64(0))


def main() raises:
    test_a_kill_sets_the_key_floor_above_the_booking()
    test_a_kill_without_a_rung_floors_one_step_above_the_booking()
    test_a_short_kill_still_sets_the_floor()
    test_a_node_pressure_kill_sets_no_floor()
    test_a_burst_of_kills_is_one_event()
    test_a_recurring_heavy_mode_never_decays_the_floor()
    test_the_floor_halves_after_256_runs_without_the_heavy_mode()
    test_the_floor_needs_seven_days_as_well_as_256_runs()
    test_a_heavy_day_this_week_holds_the_floor()
    test_a_clock_behind_the_last_sighting_is_ignored()
    test_two_kills_in_256_runs_make_the_key_raise_only()
    test_the_second_kill_must_be_within_256_runs()
    test_a_kill_at_the_ceiling_is_still_an_event()
    test_a_late_kill_with_a_higher_rung_raises_the_floor_in_the_same_event()
    test_the_kill_floor_rule_counts_events_and_stays_under_the_host()
    print("test_safety: PASS")
