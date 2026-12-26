# =============================================================================
# test_stand_in.mojo: `Summaries.median_memory` as a stand-in: the figure a
# kind books for a target with no run of its own. A kill floor belongs to the
# key that was killed: the stand-in's own floor counts only while its kills are
# frequent (the key is raise-only: two own-limit kill events within
# `KILL_WINDOW_RUNS` runs, for `RAISE_ONLY_DAYS` days).
#
# The ported tests of crates/js-sizing/src/tests/stand_in.rs:
# a_stand_in_leaves_out_the_floor_of_one_kill_event,
# the_farms_busybox_pin_and_mojo_compile_stand_ins_book_their_median,
# a_stand_in_books_its_floor_while_its_kills_are_frequent and
# kills_are_frequent_only_within_256_runs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Day,
    GIB,
    Instance,
    Key,
    MIB,
    Outcome,
    PlatformClass,
    Run,
    Shape,
    Summaries,
    Summary,
    KILL_WINDOW_RUNS,
    RAISE_ONLY_DAYS,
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


def _floor(s: Summaries, key: Key) -> UInt64:
    return s.key_floor(key, Bounds.default())


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def _median_on(s: Summaries, k: Key, day: Day) -> Optional[UInt64]:
    return s.median_memory(k, day, Bounds.default())


def _median(s: Summaries, k: Key) -> Optional[UInt64]:
    return _median_on(s, k, DAY)


def _feed_mib(mut s: Summaries, k: Key, peaks_mib: List[UInt64]):
    """`peaks_mib` fed in order, one success each."""
    for i in range(len(peaks_mib)):
        _feed(s, k, _success(peaks_mib[i] * MIB), 1)


def test_a_stand_in_leaves_out_the_floor_of_one_kill_event() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(500 * MIB), 10)
    _ = s.observe(k, _heavy_kill(), DAY, Bounds.default())
    # The key keeps its floor.
    assert_equal(_floor(s, k), 16 * GIB)
    assert_false(_summary(s, k).raise_only(DAY))
    # One kill: not the floor.
    assert_true(_some(_median(s, k), GIB))
    var t = Summaries()
    _feed(t, k, _success(500 * MIB), 10)
    _feed(t, k, _kill(4 * GIB, GIB, UInt64(0)), 1)
    assert_equal(_floor(t, k), 4 * GIB + 256 * MIB)
    # The kill is one 4 GiB sample of 11.
    assert_true(_some(_median(t, k), GIB))


def test_the_farms_busybox_pin_and_mojo_compile_stand_ins_book_their_median() raises:
    var busybox: List[UInt64] = [
        90, 110, 130, 150, 160, 170, 180, 190, 200, 205, 208, 210, 212, 213, 214, 215,
        215, 220, 240, 260, 300, 350, 400, 450, 500, 600, 700, 730, 800, 1000, 1200, 1485,
    ]
    var mojo: List[UInt64] = [
        860, 1000, 1200, 1400, 1600, 1800, 1900, 2000, 2100, 2200, 2250, 2300, 2350, 2400,
        2420, 2430, 2437, 2450, 2500, 2550, 2600, 2650, 2700, 2750, 2800, 2850, 2900, 2950,
        3000, 3100, 3200, 3236,
    ]
    var killed = List[Run]()
    killed.append(_kill(4 * GIB, 4 * GIB, 8 * GIB))
    killed.append(_kill(39 * GIB // 4, 39 * GIB // 4, 39 * GIB // 2))
    var floors: List[UInt64] = [8 * GIB, 39 * GIB // 2]
    var books: List[UInt64] = [GIB, 3 * GIB]
    for i in range(2):
        var s = Summaries()
        var k = _linux(1)
        _feed(s, k, killed[i], 1)
        if i == 0:
            _feed_mib(s, k, busybox)
        else:
            _feed_mib(s, k, mojo)
        assert_equal(_floor(s, k), floors[i])
        assert_true(_some(_median(s, k), books[i]))


def _killed_twice(between: Int) -> Summaries:
    """`between` successes of 500 MiB between a kill that floors the key at 8
    GiB (booked 4 GiB) and one booked at that floor that raises it to 16 GiB:
    two kill events."""
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(500 * MIB), 10)
    _feed(s, k, _kill(4 * GIB, GIB, 8 * GIB), 1)
    _feed(s, k, _success(500 * MIB), between)
    _feed(s, k, _kill(8 * GIB, GIB, 16 * GIB), 1)
    return s^


def test_a_stand_in_books_its_floor_while_its_kills_are_frequent() raises:
    var s = _killed_twice(10)
    var k = _linux(1)
    assert_true(_summary(s, k).raise_only(DAY))
    assert_equal(_floor(s, k), 16 * GIB)
    # Frequent kills: the floor.
    assert_true(_some(_median(s, k), 16 * GIB))
    var sixth = Day(DAY.value + RAISE_ONLY_DAYS - 1)
    assert_true(_some(_median_on(s, k, sixth), 16 * GIB))
    var seventh = Day(DAY.value + RAISE_ONLY_DAYS)
    # The window lapsed.
    assert_true(_some(_median_on(s, k, seventh), GIB))
    assert_equal(s.key_floor(k, Bounds.default()), 16 * GIB)


def test_kills_are_frequent_only_within_256_runs() raises:
    var k = _linux(1)
    var betweens: List[Int] = [254, 255]
    var books: List[UInt64] = [16 * GIB, GIB]
    for i in range(2):
        var s = _killed_twice(betweens[i])
        assert_equal(_floor(s, k), 16 * GIB)
        assert_true(_some(_median(s, k), books[i]))


def main() raises:
    test_a_stand_in_leaves_out_the_floor_of_one_kill_event()
    test_the_farms_busybox_pin_and_mojo_compile_stand_ins_book_their_median()
    test_a_stand_in_books_its_floor_while_its_kills_are_frequent()
    test_kills_are_frequent_only_within_256_runs()
    print("test_stand_in: PASS")
