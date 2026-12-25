# =============================================================================
# test_median.mojo: `Summaries.median_memory`: what a typical recent sample of
# a key asks for, the figure a key that stands in for another one books (a kind
# for a target with no run of its own).
#
# The ported tests of crates/js-sizing/src/tests/median.rs:
# median_memory_is_none_without_a_sample_and_one_sample_answers_with_the_margin,
# heavy_samples_among_light_ones_do_not_move_the_median,
# the_median_of_an_even_count_is_the_larger_middle_sample,
# the_median_follows_the_last_32_samples and
# the_median_counts_held_samples_takes_the_larger_level_and_is_none_when_stale.
# =============================================================================

from std.testing import assert_false, assert_true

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
    MIN_MEMORY,
    STALE_DAYS,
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


def _feed_on(mut s: Summaries, key: Key, run: Run, times: Int, day: Day):
    for _ in range(times):
        _ = s.observe(key, run, day, Bounds.default())


def _feed(mut s: Summaries, key: Key, run: Run, times: Int):
    _feed_on(s, key, run, times, DAY)


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def _median(s: Summaries, k: Key) -> Optional[UInt64]:
    return s.median_memory(k, DAY, Bounds.default())


def test_median_memory_is_none_without_a_sample_and_one_sample_answers_with_the_margin() raises:
    var s = Summaries()
    var k = _linux(1)
    assert_false(Bool(_median(s, k)))
    _feed(s, k, _success(3 * GIB), 1)
    # 3 GiB x 1.2 + 128 MiB = 3.725 GiB, rounded up to 3.75 GiB.
    assert_true(_some(_median(s, k), 15 * 256 * MIB))
    var small = Summaries()
    _feed(small, k, _success(100 * MIB), 1)
    assert_true(_some(_median(small, k), MIN_MEMORY))


def test_heavy_samples_among_light_ones_do_not_move_the_median() raises:
    var s = Summaries()
    var k = _linux(1)
    var light = 270 * MIB
    var heavy = 7 * GIB
    _feed(s, k, _success(light), 15)
    _feed(s, k, _success(heavy), 2)
    _feed(s, k, _success(light), 15)
    assert_true(_some(s.peak_memory(k, DAY, Bounds.default()), 35 * 256 * MIB))
    assert_true(_some(_median(s, k), GIB))


def test_the_median_of_an_even_count_is_the_larger_middle_sample() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(GIB), 1)
    _feed(s, k, _success(3 * GIB), 1)
    # Two: the larger.
    assert_true(_some(_median(s, k), 15 * 256 * MIB))
    _feed(s, k, _success(2 * GIB), 1)
    # 2 GiB x 1.2 + 128 MiB = 2.525 GiB, rounded up to 2.75 GiB: three, the
    # middle.
    assert_true(_some(_median(s, k), 11 * 256 * MIB))


def test_the_median_follows_the_last_32_samples() raises:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, _success(500 * MIB), 40)
    assert_true(_some(_median(s, k), GIB))
    _feed(s, k, _success(4 * GIB), 16)
    # 16 of the last 32 at 4 GiB: the larger middle sample is 4 GiB: 4.8 GiB +
    # 128 MiB.
    assert_true(_some(_median(s, k), 20 * 256 * MIB))
    _feed(s, k, _success(500 * MIB), 17)
    # The 4 GiB runs are a minority again.
    assert_true(_some(_median(s, k), GIB))


def test_the_median_counts_held_samples_takes_the_larger_level_and_is_none_when_stale() raises:
    var s = Summaries()
    var at_limit = _success(GIB)
    at_limit.limit_hits = 1
    at_limit.booked_memory_bytes = 3 * GIB
    _feed(s, _linux(1), at_limit, 1)
    # The held booking.
    assert_true(_some(_median(s, _linux(1)), 15 * 256 * MIB))

    var t = Summaries()
    _feed(t, _linux(1), _success(500 * MIB), 3)
    _feed(t, _linux(2), _success(3 * GIB), 4)
    # L1 of config 1 is 1 GiB; L2 holds 3 small and 4 large runs: 3.75 GiB.
    assert_true(_some(_median(t, _linux(1)), 15 * 256 * MIB))
    var later = Day(DAY.value + STALE_DAYS + 1)
    assert_false(Bool(t.median_memory(_linux(1), later, Bounds.default())))

    var lone = _key(Basis.Cgroup, None)
    var u = Summaries()
    assert_false(Bool(_median(u, lone)))
    _feed(u, lone, _success(2 * GIB), 1)
    assert_true(_some(_median(u, lone), 11 * 256 * MIB))


def main() raises:
    test_median_memory_is_none_without_a_sample_and_one_sample_answers_with_the_margin()
    test_heavy_samples_among_light_ones_do_not_move_the_median()
    test_the_median_of_an_even_count_is_the_larger_middle_sample()
    test_the_median_follows_the_last_32_samples()
    test_the_median_counts_held_samples_takes_the_larger_level_and_is_none_when_stale()
    print("test_median: PASS")
