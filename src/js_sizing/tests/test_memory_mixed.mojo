# =============================================================================
# test_memory_mixed.mojo: the remaining maximum of a class whose many runs hold
# little and few hold much (one build target's many small compile actions and its
# few large ones): a job is charged the 90th percentile, by run, of what the
# kept runs that reached its age still held, not the largest.
#
# The ported tests of crates/js-sizing/src/tests/memory_mixed.rs:
# a_mixed_class_charges_a_new_job_what_most_runs_held_and_rises_once_they_end,
# one_heavy_run_in_ten_is_under_the_percentile_and_more_is_not,
# each_run_weighs_its_decay_weight_and_a_class_too_old_to_weigh_is_charged_its_largest,
# the_present_figure_is_never_above_the_remaining_maximum,
# a_large_compile_of_a_mixed_class_misses_the_charge_it_had_as_a_new_job and
# the_profile_reads_what_its_runs_still_held_from_each_slot.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    GIB,
    HALF_LIFE_MS,
    MEMORY_UNIT,
    MIB,
    MemoryCurve,
    Profile,
    RunSeries,
    START_SLOTS,
    TailSpans,
)

# When the runs of these tests end, and when every profile is read unless a test
# says otherwise.
comptime E: UInt64 = 10 * HALF_LIFE_MS


def _pts(points: List[UInt32]) -> RunSeries:
    """A series of one-second points in MiB whose run lasts exactly its
    points."""
    return RunSeries(1, points.copy(), UInt64(len(points)) * 1000000)


def _series(*parts: Int) -> List[UInt32]:
    """The seconds as the parts `seconds, MiB` in order, flattened."""
    var out = List[UInt32]()
    var i = 0
    while i + 1 < len(parts):
        for _ in range(parts[i]):
            out.append(UInt32(parts[i + 1]))
        i += 2
    return out^


def _learn(mut p: Profile, points: List[UInt32], n: Int, ended_ms: UInt64):
    """`n` clean runs of `points` ending at `ended_ms`."""
    for _ in range(n):
        _ = p.check_and_learn(_pts(points), ended_ms, True)


def _margined(mib: UInt64) -> UInt64:
    """`mib` with the margin of the flat memory booking, in bytes: `1.2 x mib +
    128 MiB`."""
    return (mib + (mib + 4) // 5 + 128) * MIB


def _small() -> List[UInt32]:
    """A small compile: 3000 MiB for 30 s."""
    return _series(30, 3000)


def _large() -> List[UInt32]:
    """A large compile: 3000 MiB for its first 30 s, then 40 GiB until its 200th
    second."""
    return _series(30, 3000, 170, 40960)


def _mixed() -> Profile:
    """A class of 58 small compiles and 6 large ones, the large one run in ten
    after nine small ones as a build runs them."""
    var p = Profile(MEMORY_UNIT)
    for _ in range(6):
        _learn(p, _small(), 9, E)
        _learn(p, _large(), 1, E)
    _learn(p, _small(), 4, E)
    return p^


def _first(p: Profile, flat: UInt64, at_ms: UInt64) -> MemoryCurve:
    var found = MemoryCurve.from_first_run(p, TailSpans(), flat, at_ms)
    return found.take()


def _some32(found: Optional[UInt32], value: UInt32) -> Bool:
    return Bool(found) and found.value() == value


def test_a_mixed_class_charges_a_new_job_what_most_runs_held_and_rises_once_they_end() raises:
    var p = _mixed()
    assert_equal(p.runs(), 64)
    var c = _first(p, 64 * GIB, E)
    assert_equal(c.age0(), _margined(3000))
    assert_equal(c.remaining_max(28000), _margined(3000))
    assert_equal(c.remaining_max(30000), _margined(40960))
    assert_equal(c.remaining_max(130000), _margined(40960))
    assert_equal(c.remaining_max(600000), _margined(40960))
    var capped = _first(p, 48 * GIB, E)
    assert_equal(capped.age0(), _margined(3000))
    assert_equal(capped.remaining_max(30000), 48 * GIB)


def test_one_heavy_run_in_ten_is_under_the_percentile_and_more_is_not() raises:
    var light = _series(10, 1000)
    var heavy = _series(10, 9000)
    var lights = List[Int]()
    lights.append(18)
    lights.append(17)
    lights.append(8)
    var heavies = List[Int]()
    heavies.append(2)
    heavies.append(3)
    heavies.append(1)
    var charged = List[UInt64]()
    charged.append(_margined(1000))
    charged.append(_margined(9000))
    charged.append(_margined(9000))
    for i in range(3):
        var p = Profile(MEMORY_UNIT)
        _learn(p, light, lights[i], E)
        _learn(p, heavy, heavies[i], E)
        assert_equal(_first(p, 16 * GIB, E).age0(), charged[i])


def test_each_run_weighs_its_decay_weight_and_a_class_too_old_to_weigh_is_charged_its_largest() raises:
    var light = _series(10, 1000)
    var heavy = _series(10, 9000)
    var recent = Profile(MEMORY_UNIT)
    _learn(recent, light, 17, E)
    _learn(recent, heavy, 3, E)
    assert_equal(_first(recent, 16 * GIB, E).age0(), _margined(9000))
    var old = E - 10 * HALF_LIFE_MS
    var faded = Profile(MEMORY_UNIT)
    _learn(faded, heavy, 3, old)
    _learn(faded, light, 17, E)
    assert_equal(_first(faded, 16 * GIB, E).age0(), _margined(1000))
    var later = E + 40 * HALF_LIFE_MS
    assert_equal(_first(recent, 16 * GIB, later).age0(), _margined(9000))
    var loaded = Profile(MEMORY_UNIT)
    _learn(loaded, light, 18, E)
    _learn(loaded, heavy, 2, E)
    assert_equal(_first(loaded, 16 * GIB, E).age0(), _margined(1000))


def test_the_present_figure_is_never_above_the_remaining_maximum() raises:
    var light = _series(10, 1000)
    var heavy = _series(10, 10000)
    var p = Profile(MEMORY_UNIT)
    _learn(p, light, 18, E)
    _learn(p, heavy, 2, E)
    var c = _first(p, 16 * GIB, E)
    assert_equal(c.booking(0), _margined(1000))
    assert_equal(c.remaining_max(0), _margined(1000))
    assert_equal(c.present(0), _margined(1000))
    for step in range(5):
        var age = UInt64(step) * 2000
        assert_true(c.present(age) <= c.remaining_max(age))


def test_a_large_compile_of_a_mixed_class_misses_the_charge_it_had_as_a_new_job() raises:
    var c = _first(_mixed(), 64 * GIB, E)
    assert_false(c.misses(_pts(_small())))
    assert_true(c.misses(_pts(_large())))
    assert_false(c.misses(_pts(_series(32, 3000))))


def test_the_profile_reads_what_its_runs_still_held_from_each_slot() raises:
    var short = Profile(MEMORY_UNIT)
    _learn(short, _series(2, 500, 2, 100), 1, E)
    var reading = short.remaining_p90s(E)
    assert_equal(len(reading.starts), START_SLOTS)
    assert_true(_some32(reading.starts[0], 500))
    assert_true(_some32(reading.starts[1], 100))
    assert_false(Bool(reading.starts[2]))
    assert_false(Bool(reading.tail))
    var long = Profile(MEMORY_UNIT)
    _learn(long, _series(130, 50, 10, 700), 1, E)
    var held = long.remaining_p90s(E)
    for slot in range(START_SLOTS):
        assert_true(_some32(held.starts[slot], 700))
    assert_true(_some32(held.tail, 700))


def main() raises:
    test_a_mixed_class_charges_a_new_job_what_most_runs_held_and_rises_once_they_end()
    test_one_heavy_run_in_ten_is_under_the_percentile_and_more_is_not()
    test_each_run_weighs_its_decay_weight_and_a_class_too_old_to_weigh_is_charged_its_largest()
    test_the_present_figure_is_never_above_the_remaining_maximum()
    test_a_large_compile_of_a_mixed_class_misses_the_charge_it_had_as_a_new_job()
    test_the_profile_reads_what_its_runs_still_held_from_each_slot()
    print("test_memory_mixed: PASS")
