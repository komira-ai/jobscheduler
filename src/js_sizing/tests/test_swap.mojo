# =============================================================================
# test_swap.mojo: the swap peak of a success: a run that swapped is a held
# sample of its peak plus its swap peak (the most it can have held at once),
# kept below the host.
#
# The ported tests of crates/js-sizing/src/tests/swap.rs:
# a_success_that_swapped_books_its_peak_plus_its_swap,
# a_success_that_swapped_at_its_booking_books_the_larger_of_the_two,
# a_swap_past_the_host_is_held_below_it,
# a_run_its_hosts_memory_ended_books_its_peak_plus_its_swap,
# the_next_booking_after_a_run_its_hosts_memory_ended_is_at_least_its_peak,
# a_run_its_hosts_memory_ended_without_a_peak_is_no_sample and
# a_run_its_hosts_memory_ended_is_held_below_the_host.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    CpuSample,
    Day,
    Discard,
    Estimate,
    Fallback,
    GIB,
    Hint,
    Instance,
    Key,
    Level,
    MIB,
    Observed,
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


def _expect(answer: _Answer, fallback: Fallback) raises:
    """The answer is the fallback `fallback`."""
    assert_false(answer.ok)
    assert_equal(answer.fallback, fallback)


def _summary(s: Summaries, key: Key) raises -> Summary:
    var held = s.get(key)
    assert_true(Bool(held))
    return held.value().copy()


def _refused(seen: Observed, why: Discard) -> Bool:
    """Whether the run was refused as a memory sample for `why`."""
    return Bool(seen.memory) and seen.memory.value() == why


def _same_answer(a: _Answer, b: _Answer) -> Bool:
    if a.ok != b.ok:
        return False
    if a.ok:
        return a.est == b.est
    return a.fallback == b.fallback


def _some(found: Optional[UInt64], value: UInt64) -> Bool:
    """Whether `found` is `Some(value)`."""
    return Bool(found) and found.value() == value


def _swapped(peak: UInt64, swap: UInt64) -> Run:
    """A success that peaked at `peak` and held `swap` bytes of swap, booked
    high enough never to have touched its booking."""
    var run = _success(peak)
    run.swap_peak_bytes = swap
    return run^


struct _Booked(Copyable, Movable):
    """What five runs of a run book, by the estimate and by the high end of the
    recent peaks (the placer's figure for a class with its own runs)."""

    var answer: _Answer
    var peak: Optional[UInt64]

    def __init__(out self, var answer: _Answer, peak: Optional[UInt64]):
        self.answer = answer^
        self.peak = peak

    def books(self, memory: UInt64, peak: UInt64) -> Bool:
        """Whether the estimate is `Ok(memory)` and the peak `Some(peak)`."""
        return self.answer.ok and self.answer.est.memory_bytes == memory and _some(self.peak, peak)

    def same(self, other: Self) -> Bool:
        if not _same_answer(self.answer, other.answer):
            return False
        if Bool(self.peak) != Bool(other.peak):
            return False
        return (not Bool(self.peak)) or self.peak.value() == other.peak.value()


def _booked(run: Run) -> _Booked:
    var s = Summaries()
    var k = _linux(1)
    _feed(s, k, run, 5)
    return _Booked(_estimate(s, k), s.peak_memory(k, DAY, Bounds.default()))


def test_a_success_that_swapped_books_its_peak_plus_its_swap() raises:
    # Peak plus swap.
    assert_true(_booked(_swapped(3 * GIB, GIB)).books(5 * GIB, 5 * GIB))
    # No swap: the peak alone.
    assert_true(_booked(_swapped(3 * GIB, 0)).books(3840 * MIB, 3840 * MIB))
    assert_true(_booked(_swapped(3 * GIB, 0)).same(_booked(_success(3 * GIB))))


def test_a_success_that_swapped_at_its_booking_books_the_larger_of_the_two() raises:
    var first = _swapped(4 * GIB - 100 * MIB, 2 * GIB)
    first.booked_memory_bytes = 4 * GIB
    first.limit_hits = 1
    var one = _booked(first)
    assert_true(one.answer.ok)
    assert_equal(one.answer.est.memory_bytes, 7424 * MIB)
    var second = _swapped(8 * GIB - 200 * MIB, 100 * MIB)
    second.booked_memory_bytes = 8 * GIB
    second.limit_hits = 1
    var two = _booked(second)
    assert_true(two.answer.ok)
    assert_equal(two.answer.est.memory_bytes, 9984 * MIB)


def test_a_swap_past_the_host_is_held_below_it() raises:
    var swaps: List[UInt64] = [30 * GIB, UInt64(18446744073709551615)]
    for i in range(2):
        _expect(_booked(_swapped(40 * GIB, swaps[i])).answer, Fallback.OverCap)


def _ended_by_its_host(peak: Optional[UInt64], swap: UInt64) -> Run:
    """A run its host's memory ended (a node-pressure kill) that peaked at
    `peak` with `swap` bytes of swap, booked 4 GiB."""
    var run = _success(0)
    run.outcome = Outcome.NodePressureKill
    run.peak_memory_bytes = peak
    run.swap_peak_bytes = swap
    return run^


def test_a_run_its_hosts_memory_ended_books_its_peak_plus_its_swap() raises:
    # Peak plus swap.
    assert_true(_booked(_ended_by_its_host(3 * GIB, GIB)).books(5 * GIB, 5 * GIB))
    # No swap: the peak alone.
    assert_true(_booked(_ended_by_its_host(3 * GIB, 0)).same(_booked(_success(3 * GIB))))


def test_the_next_booking_after_a_run_its_hosts_memory_ended_is_at_least_its_peak() raises:
    var walls: List[UInt64] = [2000000, 1]
    for i in range(2):
        var s = Summaries()
        var k = _linux(1)
        _feed(s, k, _success(GIB), 40)
        var before = s.peak_memory(k, DAY, Bounds.default())
        var run = _ended_by_its_host(6 * GIB, 0)
        run.wall_us = walls[i]
        assert_false(Bool(s.observe(k, run, DAY, Bounds.default()).memory))
        assert_true(_some(before, 1536 * MIB))
        assert_true(_some(s.peak_memory(k, DAY, Bounds.default()), 7680 * MIB))


def test_a_run_its_hosts_memory_ended_without_a_peak_is_no_sample() raises:
    var peaks: List[Optional[UInt64]] = [Optional[UInt64](), Optional[UInt64](0)]
    for i in range(2):
        var s = Summaries()
        var k = _linux(1)
        var run = _ended_by_its_host(peaks[i], GIB)
        run.cpu_usage_us = 4000000
        var seen = s.observe(k, run, DAY, Bounds.default())
        assert_true(_refused(seen, Discard.Untrusted))
        assert_equal(seen.cpu, CpuSample.Skipped)
        assert_equal(_summary(s, k).samples(), UInt64(0))


def test_a_run_its_hosts_memory_ended_is_held_below_the_host() raises:
    var swaps: List[UInt64] = [30 * GIB, UInt64(18446744073709551615)]
    for i in range(2):
        _expect(_booked(_ended_by_its_host(40 * GIB, swaps[i])).answer, Fallback.OverCap)


def main() raises:
    test_a_success_that_swapped_books_its_peak_plus_its_swap()
    test_a_success_that_swapped_at_its_booking_books_the_larger_of_the_two()
    test_a_swap_past_the_host_is_held_below_it()
    test_a_run_its_hosts_memory_ended_books_its_peak_plus_its_swap()
    test_the_next_booking_after_a_run_its_hosts_memory_ended_is_at_least_its_peak()
    test_a_run_its_hosts_memory_ended_without_a_peak_is_no_sample()
    test_a_run_its_hosts_memory_ended_is_held_below_the_host()
    print("test_swap: PASS")
