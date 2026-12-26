# =============================================================================
# test_memory_curve.mojo: the memory curve of a class: the high end of its
# runs' peaks after 128 s, when a class has one, what each slot holds with the
# margin, and what a running job is still projected to hold.
#
# The ported tests of crates/js-sizing/src/tests/memory_curve.rs:
# the_tail_p90_is_the_high_end_of_the_runs_peaks_after_128_s,
# a_class_with_fewer_than_sixteen_scored_runs_has_no_memory_curve,
# each_slot_holds_its_p90_with_the_margin_and_never_more_than_flat,
# a_running_job_holds_the_slots_ahead_and_nothing_once_every_run_has_ended,
# a_slot_few_runs_reached_holds_what_they_held,
# a_job_that_outlived_its_class_holds_the_flat_booking,
# a_job_in_its_tail_holds_the_high_end_of_the_tails and
# a_held_out_miss_fails_the_check_for_the_next_sixteen_runs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    CHECK_RUNS,
    GIB,
    HALF_LIFE_MS,
    HeldOut,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Profile,
    RunSeries,
    TAIL_SLOT,
    TailSpans,
)

# When the runs of these tests end, and when every profile is read: each run
# weighs the same.
comptime E: UInt64 = 10 * HALF_LIFE_MS


def _rep(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _learn(mut p: Profile, points: List[UInt32], n: Int):
    """Feeds `points` to `p` as `n` clean runs ending at `E`."""
    for _ in range(n):
        _ = p.check_and_learn(_pts(points), E, True)


def _class(points: List[UInt32], n: Int) -> Profile:
    """A memory profile that learned `n` runs of `points`."""
    var p = Profile(MEMORY_UNIT)
    _learn(p, points, n)
    return p^


def _rising(secs: Int, rise: Int, low: UInt32, high: UInt32) -> List[UInt32]:
    """A run of `secs` seconds at `low` MiB for its first `rise` seconds, then
    at `high`."""
    var points = _rep(low, secs)
    for i in range(rise, secs):
        points[i] = high
    return points^


def _margined(mib: UInt64) -> UInt64:
    """`mib` with the margin of the flat memory booking, in bytes: `1.2 x mib +
    128 MiB`."""
    return (mib + (mib + 4) // 5 + 128) * MIB


def _curve(p: Profile, flat: UInt64) -> MemoryCurve:
    var found = MemoryCurve.of(p, TailSpans(), flat, E)
    return found.take()


def _some32(found: Optional[UInt32], value: UInt32) -> Bool:
    return Bool(found) and found.value() == value


def test_the_tail_p90_is_the_high_end_of_the_runs_peaks_after_128_s() raises:
    var p = _class(_rising(140, 128, 50, 100), 9)
    _learn(p, _rising(140, 128, 50, 1000), 1)
    _learn(p, _rep(700, 20), 1)
    assert_true(_some32(p.tail_p90(E), 1000))
    assert_true(_some32(p.tail(E), 190))
    assert_false(Bool(_class(_rep(700, 20), 3).tail_p90(E)))
    assert_true(_some32(_class(_rising(140, 128, 50, 0), 3).tail_p90(E), 0))


def test_a_class_with_fewer_than_sixteen_scored_runs_has_no_memory_curve() raises:
    var points = _rising(20, 10, 1000, 3000)
    var p = _class(points, 23)
    assert_false(Bool(MemoryCurve.of(p, TailSpans(), 4 * GIB, E)))
    _learn(p, points, 1)
    assert_true(Bool(MemoryCurve.of(p, TailSpans(), 4 * GIB, E)))


def test_each_slot_holds_its_p90_with_the_margin_and_never_more_than_flat() raises:
    var p = _class(_rising(20, 10, 1000, 3000), 24)
    var curve = _curve(p, 4 * GIB)
    assert_equal(curve.booking(0), _margined(1000))
    assert_equal(curve.booking(4), _margined(1000))
    assert_equal(curve.booking(5), _margined(3000))
    assert_equal(curve.booking(10), 0)
    assert_equal(curve.booking(TAIL_SLOT), 0)
    assert_equal(curve.booking(TAIL_SLOT + 5), 0)
    var capped = _curve(p, 3 * GIB)
    assert_equal(capped.booking(4), _margined(1000))
    assert_equal(capped.booking(5), 3 * GIB)


def test_a_running_job_holds_the_slots_ahead_and_nothing_once_every_run_has_ended() raises:
    var p = _class(_rising(20, 10, 1000, 3000), 24)
    var curve = _curve(p, 4 * GIB)
    assert_equal(curve.charge(4000, 0), _margined(1000))
    assert_equal(curve.charge(4000, 3), _margined(3000))
    assert_equal(curve.charge(4000, 8), 0)
    assert_equal(curve.charge(4000, TAIL_SLOT), 0)


def test_a_slot_few_runs_reached_holds_what_they_held() raises:
    var p = _class(_rising(20, 10, 1000, 3000), 24)
    _learn(p, _rising(30, 10, 1000, 3000), 3)
    var curve = _curve(p, 4 * GIB)
    assert_equal(curve.charge(4000, 8), _margined(3000))
    assert_equal(curve.charge(4000, 8), curve.ahead(4000)[8])
    assert_equal(curve.charge(4000, 13), 0)


def test_a_job_that_outlived_its_class_holds_the_flat_booking() raises:
    var p = _class(_rising(20, 10, 1000, 3000), 24)
    var curve = _curve(p, 4 * GIB)
    assert_equal(curve.charge(30000, 0), 4 * GIB)
    assert_equal(curve.charge(30000, TAIL_SLOT), 4 * GIB)


def test_a_job_in_its_tail_holds_the_high_end_of_the_tails() raises:
    var p = _class(_rising(140, 130, 2000, 8000), 24)
    var curve = _curve(p, 16 * GIB)
    assert_equal(curve.charge(130000, 0), _margined(8000))
    assert_equal(curve.charge(130000, 14), _margined(8000))
    assert_equal(curve.charge(130000, 15), 0)
    assert_equal(curve.charge(100000, 0), _margined(2000))
    assert_equal(curve.charge(100000, 13), _margined(2000))
    assert_equal(curve.charge(100000, 14), _margined(8000))
    assert_equal(curve.charge(200000, 0), 16 * GIB)


def test_a_held_out_miss_fails_the_check_for_the_next_sixteen_runs() raises:
    var window = HeldOut()
    assert_true(window.pass_all())
    window.push(False)
    assert_equal(window.misses(), 0)
    assert_true(window.pass_all())
    window.push(True)
    assert_equal(window.misses(), 1)
    assert_false(window.pass_all())
    for _ in range(1, CHECK_RUNS):
        window.push(False)
        assert_false(window.pass_all())
    window.push(False)
    assert_equal(window.misses(), 0)
    assert_true(window.pass_all())


def main() raises:
    test_the_tail_p90_is_the_high_end_of_the_runs_peaks_after_128_s()
    test_a_class_with_fewer_than_sixteen_scored_runs_has_no_memory_curve()
    test_each_slot_holds_its_p90_with_the_margin_and_never_more_than_flat()
    test_a_running_job_holds_the_slots_ahead_and_nothing_once_every_run_has_ended()
    test_a_slot_few_runs_reached_holds_what_they_held()
    test_a_job_that_outlived_its_class_holds_the_flat_booking()
    test_a_job_in_its_tail_holds_the_high_end_of_the_tails()
    test_a_held_out_miss_fails_the_check_for_the_next_sixteen_runs()
    print("test_memory_curve: PASS")
