# =============================================================================
# test_recent_peak.mojo: `Summaries.peak_memory`, what a key's own runs book:
# the nearest-rank 95th percentile of its last 32 samples (the largest under 20
# samples, the second largest from 20 on) with the margin, at least the heavy
# mode that came back over the last 256 or more runs (what runs in two
# different chunks of 32 reached), its largest held sample of those runs and its
# kill floor. One outlier run no longer holds the key up, nor does a heavy run
# older than the last 32 that no run of another chunk matched.
#
# The ported tests of crates/js-sizing/src/tests/recent_peak.rs:
# the_farms_sql_compile_books_its_recent_runs_not_an_old_outlier,
# one_outlier_among_20_runs_books_nothing_and_two_do,
# a_run_older_than_the_last_32_no_longer_books,
# a_held_run_and_an_own_kill_floor_still_raise_the_key,
# a_targets_large_compiles_book_what_they_used_on_the_builds_before,
# a_heavy_mode_books_when_two_chunks_reached_it_not_one and
# a_heavy_mode_books_until_the_chunks_that_reached_it_leave_the_span.
# =============================================================================

from std.testing import assert_equal, assert_true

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


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def _peak(s: Summaries, k: Key) -> Optional[UInt64]:
    return s.peak_memory(k, DAY, Bounds.default())


def _small_runs() -> List[UInt64]:
    """The peaks, in MiB, of the farm's many small compile actions."""
    return [2250, 2560, 3070, 3480, 3990, 4444]


def _feed_cycle(mut s: Summaries, k: Key, count: Int):
    """`count` small runs, one after the other in a cycle of the six."""
    var runs = _small_runs()
    for i in range(count):
        _feed(s, k, _success(runs[i % 6] * MIB), 1)


def test_the_farms_sql_compile_books_its_recent_runs_not_an_old_outlier() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed_cycle(s, k, 30)
    _feed(s, k, _success(12690 * MIB), 1)
    # One outlier among 31 runs.
    assert_true(_some(_peak(s, k), 11 * GIB // 2))
    _feed_cycle(s, k, 70)
    # Still in the span.
    assert_equal(_summary(s, k).long_max(), 12690 * MIB)
    assert_true(_some(_peak(s, k), 11 * GIB // 2))


def test_one_outlier_among_20_runs_books_nothing_and_two_do() raises:
    var k = _linux(1)
    var lights: List[Int] = [18, 19]
    var books: List[UInt64] = [39 * GIB // 4, 3 * GIB // 2]
    for i in range(2):
        var s = Summaries()
        _feed(s, k, _success(GIB), lights[i])
        _feed(s, k, _success(8 * GIB), 1)
        assert_true(_some(_peak(s, k), books[i]))
        _feed(s, k, _success(8 * GIB), 1)
        # Two outliers.
        assert_true(_some(_peak(s, k), 39 * GIB // 4))


def test_a_run_older_than_the_last_32_no_longer_books() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(7 * GIB), 1)
    _feed(s, k, _success(GIB), 32)
    assert_equal(_summary(s, k).long_max(), 7 * GIB)
    assert_true(_some(_peak(s, k), 3 * GIB // 2))


def test_a_held_run_and_an_own_kill_floor_still_raise_the_key() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(GIB), 31)
    var at_limit = _success(6 * GIB)
    at_limit.limit_hits = 1
    at_limit.booked_memory_bytes = 6 * GIB
    _feed(s, k, at_limit, 1)
    # 6 GiB x 1.2 + 128 MiB = 7.325 GiB, rounded up to 7.5 GiB: the held
    # booking.
    assert_true(_some(_peak(s, k), 15 * GIB // 2))
    _feed(s, k, _success(GIB), 200)
    # Held for 256 runs.
    assert_true(_some(_peak(s, k), 15 * GIB // 2))
    _ = s.observe(k, _heavy_kill(), DAY, Bounds.default())
    _feed(s, k, _success(GIB), 40)
    # The kill's floor.
    assert_true(_some(_peak(s, k), 16 * GIB))


def test_a_targets_large_compiles_book_what_they_used_on_the_builds_before() raises:
    var s = Summaries()
    var k = _linux(1)
    for _ in range(2):
        _feed_cycle(s, k, 100)
        _feed(s, k, _success(12 * GIB), 12)
    _feed_cycle(s, k, 40)
    assert_true(_some(_peak(s, k), 59 * GIB // 4))


def test_a_heavy_mode_books_when_two_chunks_reached_it_not_one() raises:
    var k = _linux(1)
    var light_before: List[Int] = [31, 10]
    var books: List[UInt64] = [39 * GIB // 4, 3 * GIB // 2]
    for i in range(2):
        var s = Summaries()
        _feed(s, k, _success(GIB), light_before[i])
        _feed(s, k, _success(8 * GIB), 2)
        _feed(s, k, _success(GIB), 40)
        assert_true(_some(_peak(s, k), books[i]))


def test_a_heavy_mode_books_until_the_chunks_that_reached_it_leave_the_span() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(GIB), 31)
    _feed(s, k, _success(8 * GIB), 2)
    _feed(s, k, _success(GIB), 288 - 33)
    # After 288 runs.
    assert_true(_some(_peak(s, k), 39 * GIB // 4))
    _feed(s, k, _success(GIB), 1)
    # After 289.
    assert_true(_some(_peak(s, k), 3 * GIB // 2))


def main() raises:
    test_the_farms_sql_compile_books_its_recent_runs_not_an_old_outlier()
    test_one_outlier_among_20_runs_books_nothing_and_two_do()
    test_a_run_older_than_the_last_32_no_longer_books()
    test_a_held_run_and_an_own_kill_floor_still_raise_the_key()
    test_a_targets_large_compiles_book_what_they_used_on_the_builds_before()
    test_a_heavy_mode_books_when_two_chunks_reached_it_not_one()
    test_a_heavy_mode_books_until_the_chunks_that_reached_it_leave_the_span()
    print("test_recent_peak: PASS")
