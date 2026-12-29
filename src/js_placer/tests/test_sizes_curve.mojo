# =============================================================================
# test_sizes_curve.mojo: the curve a class books under `Curves.On` from its
# first kept run, and the four checks that measure it and gate nothing
# (`ahead_of`, `curve_counts`): runs of the job tables on the in-memory fake,
# each with the series its host recorded; every clock is the test's.
#
# Ported from crates/js-sched-placer/src/sizes_curve_tests.rs
# All eight tests of that file are here.
#
# Differences from the Rust code:
#   - `sizes.ahead_of(&keys, Resource::Cpu, (0, now()), &mut cache)` is
#     `ahead_of(sizes, keys, Resource.Cpu, 0, now(), cache)`.
#   - The tuple arguments of the rig helpers (`teach`, `series_run`) are
#     flattened in order, and `curve_counts` answers a tuple whose three parts
#     are asserted one by one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.sizes import JobSizes
from js_placer.sizes_base import bounds_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_observe_on import observe
from js_placer.sizes_on import set_bounds
from js_placer.sizes_profile_ahead import CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of
from js_placer.sizes_profile_on import curve_counts
from js_placer.curves import ClassChecks
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    GRANULARITY,
    burst_at,
    failed,
    queued_of,
    series_run,
    teach,
    without_series,
)
from js_placer.testing_sizes import GIB, booked, capacity
from js_jobs import Booked, JobRecord
from js_sizing import JobCurve
from js_types.sched import FarmTime, Resources as Capacity


# The farm time every curve is read at.
def _now() -> FarmTime:
    return at(5_000_000)


def _no_checks() -> ClassChecks:
    return ClassChecks(scored=0, shaped=0, calibrated=0, usable=0, all=0)


# A history in mode `curves` over one host of 88 cores (a class's flat number is at most 22 of
# them, its curve at most all 88).
def _sizes_in(curves: Curves) -> JobSizes:
    var sizes = JobSizes.new().with_curves(curves)
    var caps = List[Capacity]()
    caps.append(capacity(88_000, 256 * GIB))
    set_bounds(sizes, bounds_of(caps))
    return sizes^


# The bursting class every test teaches: 22 cores in each of the four seconds from the 20th, of
# a run of 140 s.
def _bursting() -> List[UInt16]:
    return burst_at(20, 352, 140)


# The CPU curve `sizes` reads for a new job of the class of `job`: None before any host is
# known, for a class with no profile and for one whose profile has kept no CPU run.
def _curve_of(sizes: JobSizes, job: JobRecord) -> Optional[JobCurve]:
    var keys = mean_keys_of(job)
    var cache = CurveCache()
    var ahead = ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache)
    if ahead:
        return ahead.value().curve.copy()
    return Optional[JobCurve]()


# The figures of `curve` at `offsets` (milliseconds from its start).
def _values_at(curve: JobCurve, offsets: List[UInt64]) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(offsets)):
        out.append(curve.value_at(offsets[i]))
    return out^


def _list(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _assert_values(got: List[UInt64], want: List[UInt64]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i], "point " + String(i))


def _level(value: UInt16, count: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(count):
        out.append(value)
    return out^


# What every run of this module booked.
def _booked_by() -> Booked:
    return booked(2000, 4 * GIB)


# Asserts the counts `curve_counts` answers: the classes with a kept CPU run, those with a
# profile and none, and how many pass each check.
def _assert_counts(
    sizes: JobSizes, curve: UInt64, flat: UInt64, checks: ClassChecks, msg: String
) raises:
    var counts = curve_counts(sizes)
    assert_equal(counts[0], curve, msg)
    assert_equal(counts[1], flat, msg)
    assert_equal(counts[2].scored, checks.scored, msg)
    assert_equal(counts[2].shaped, checks.shaped, msg)
    assert_equal(counts[2].calibrated, checks.calibrated, msg)
    assert_equal(counts[2].usable, checks.usable, msg)
    assert_equal(counts[2].all, checks.all, msg)


# Asserts the curve a class of 24 runs is read as: its mean at each point of 2 s, rounded to the
# nearest millicore, with no least booking and no ceiling but the host's: 22 000 m at the two
# points the burst is in (the seconds 20 to 23), a quarter core in every other point to the 140
# s the runs lasted and nothing after. Catches a curve read in any other unit, one held to a
# least booking, and one that books the points of another age.
def test_a_class_of_many_runs_is_read_at_the_points_of_its_burst() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    teach(sizes, tables, "burst", 24, _bursting())
    var job = queued_of(tables, "next", "burst")
    var curve = _curve_of(sizes, job)
    assert_true(Bool(curve), "it has runs")
    var offsets = _list(0, 19_999, 20_000, 23_999, 24_000, 100_000, 139_999, 140_000)
    _assert_values(
        _values_at(curve.value(), offsets),
        _list(250, 250, 22_000, 22_000, 250, 250, 250, 0),
    )


# Asserts that a curve is what its class's runs used at each point, and a host holds it to its
# cores: a class whose runs burst to 60 cores is 60 000 m in its burst, one whose runs burst to
# all 88 is 88 000 m (the boundary), whichever host the history knows; held to a host of 16
# cores (`JobCurve.capped`) the same class is 16 000 m there, and a quarter core outside the
# burst. Catches a curve held to a quarter of the host (22 000 m at the burst), which let
# compiles that use every core fit four to a host, and one held in the history to the cores of
# the largest host, where a smaller host's cores are the limit.
def test_a_curve_is_what_its_runs_used_and_a_host_holds_it_to_its_cores() raises:
    var bursts = List[UInt16]()
    var useds = List[UInt64]()
    bursts.append(960)
    useds.append(60_000)
    bursts.append(1408)
    useds.append(88_000)
    for i in range(len(bursts)):
        var tables = Tables()
        var sizes = _sizes_in(Curves.On)
        teach(sizes, tables, "wide", 24, burst_at(20, bursts[i], 140))
        var job = queued_of(tables, "next", "wide")
        var curve = _curve_of(sizes, job)
        assert_true(Bool(curve), "it has runs")
        var offsets = _list(19_999, 20_000, 24_000)
        _assert_values(_values_at(curve.value(), offsets), _list(250, useds[i], 250))
        var small = curve.value().capped(16_000)
        _assert_values(_values_at(small, offsets), _list(250, 16_000, 250))


# Asserts a class books a curve from its first clean run, not its flat number: the run's burst
# of 22 cores at the points from 20 s to 24 s and a quarter core in every other point, where
# its flat number (750) would be 750 throughout. Catches a class held to flat until it has
# scored runs.
def test_a_class_with_one_clean_run_books_a_curve_not_its_flat_number() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    teach(sizes, tables, "burst", 1, _bursting())
    var job = queued_of(tables, "next", "burst")
    var curve = _curve_of(sizes, job)
    assert_true(Bool(curve), "a curve from one run")
    var offsets = _list(0, 19_999, 20_000, 23_999, 24_000, 100_000)
    _assert_values(
        _values_at(curve.value(), offsets),
        _list(250, 250, 22_000, 22_000, 250, 250),
    )


# Asserts that adding runs changes the points, each from the runs that reached it: after a run
# bursting at 20 s, one bursting at 60 s makes the points of both bursts the decayed mean of a
# burst and a quiet second, near (22 000 + 250) / 2 = 11 125 m: the run that ended later weighs a
# little more, so the point where the first run burst is a little below that and the point where
# the second did a little above, the two adding up to 22 250 m. Catches a curve that keeps its
# first run, and one that books another statistic.
def test_adding_runs_changes_the_points_of_a_class() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var job = queued_of(tables, "next", "burst")
    var granularity = UInt32(GRANULARITY)
    var starts = List[Int]()
    starts.append(20)
    starts.append(60)
    var seen = List[List[UInt64]]()
    for n in range(len(starts)):
        var run = series_run(
            tables,
            "burst-" + String(n),
            "burst",
            burst_at(starts[n], 352, 140),
            granularity,
        )
        assert_true(observe(sizes, run, _booked_by()))
        var curve = _curve_of(sizes, job)
        assert_true(Bool(curve), "a curve")
        seen.append(_values_at(curve.value(), _list(20_000, 60_000)))
    _assert_values(seen[0], _list(22_000, 250))
    var first = seen[1][0]
    var second = seen[1][1]
    var sum = first + second
    var off = sum - 22_250 if sum > 22_250 else 22_250 - sum
    assert_true(first < second and first > 11_000, String(first) + " " + String(second))
    assert_true(off <= 1, String(first) + " " + String(second))


# Asserts when a class has a curve: under `Curves.Shadow`, which only judges by it, and
# `Curves.On`, which books it, for a class with one kept run; not under `Curves.Off` (it
# keeps no profile), before any host is known, for a class with no profile, or for one whose
# profile has kept no CPU run (its runs recorded no series). A class whose curve predicts no
# better than its level (check 2 fails) has its curve all the same. Catches a curve kept with no
# profiles, with no bounds or with no run, a shadow that cannot judge by the curve `on` would
# book, and a curve the checks still gate.
def test_a_curve_is_known_outside_off_for_a_class_with_a_run_and_with_bounds_known() raises:
    var tables = Tables()
    var job = queued_of(tables, "next", "burst")
    var modes = List[Curves]()
    modes.append(Curves.Off)
    modes.append(Curves.Shadow)
    modes.append(Curves.On)
    var known = List[Bool]()
    for m in range(len(modes)):
        var sizes = _sizes_in(modes[m])
        var scratch = Tables()
        teach(sizes, scratch, "burst", 1, _bursting())
        known.append(Bool(_curve_of(sizes, job)))
    assert_false(known[0])
    assert_true(known[1])
    assert_true(known[2])

    var unbounded = JobSizes.new().with_curves(Curves.On)
    var more = Tables()
    teach(unbounded, more, "burst", 24, _bursting())
    assert_false(Bool(_curve_of(unbounded, job)), "no host is known")

    var sizes = _sizes_in(Curves.On)
    var bare = without_series(tables, "bare-0", "bare")
    assert_true(observe(sizes, bare, _booked_by()))
    var bare_job = queued_of(tables, "n2", "bare")
    assert_false(Bool(_curve_of(sizes, bare_job)), "no CPU run")

    for n in range(24):
        var run = series_run(
            tables, "flat-" + String(n), "flat", _level(UInt16(16 * (1 + n % 2)), 10), 1
        )
        assert_true(observe(sizes, run, _booked_by()))
    var flat_job = queued_of(tables, "n3", "flat")
    assert_true(Bool(_curve_of(sizes, flat_job)), "not shaped, and booked by its curve all the same")
    var unknown = queued_of(tables, "n4", "unknown")
    assert_false(Bool(_curve_of(sizes, unknown)), "no profile")


# Asserts that check 4 gates nothing: a class whose last 16 runs held 11 usable series (5 runs
# that recorded none after its 24 good ones), and one with 5 failed runs after them, keep their
# curves, unchanged. Catches a curve that check 4 still turns flat.
def test_a_class_with_few_usable_series_keeps_its_curve() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    teach(sizes, tables, "burst", 24, _bursting())
    var next_job = queued_of(tables, "next", "burst")
    var before = _curve_of(sizes, next_job)
    assert_true(Bool(before), "a curve")
    for n in range(5):
        var run = without_series(tables, "none-" + String(n), "burst")
        assert_true(observe(sizes, run, _booked_by()))
    var after = _curve_of(sizes, next_job)
    assert_true(Bool(after) and after.value() == before.value(), "11 of 16")

    var failing = _sizes_in(Curves.On)
    teach(failing, tables, "burstf", 24, _bursting())
    var nextf = queued_of(tables, "nextf", "burstf")
    for n in range(5):
        var run = failed(tables, "fail-" + String(n), "burstf")
        _ = observe(failing, run, _booked_by())
    var after_failed = _curve_of(failing, nextf)
    assert_true(Bool(after_failed) and after_failed.value() == before.value(), "11 of 16")


# Asserts that a run that is no success starts no class (a failed run of a class never seen
# leaves the profiles as they are). Catches a failure that makes a class (and may evict a
# learned one).
def test_a_failed_run_of_a_class_never_seen_starts_no_class() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var run = failed(tables, "fail-0", "never")
    _ = observe(sizes, run, _booked_by())
    _assert_counts(sizes, 0, 0, _no_checks(), "a failed run")


# Asserts the counts `/metrics` reads: the classes with a kept CPU run (a bursting class of 24
# runs, one of 3, two that are not shaped, and a bursting one whose last 5 runs recorded no
# series), those with a profile and none (a class whose run recorded no series), and how many
# pass each check, every count a different number: scored the four of 24 runs, shaped the two
# bursting ones, calibrated all six (none overran), usable the three of 24 whose series were
# usable, all four the first bursting one; and nothing when the profiles are not kept. Catches
# a count that includes a class with no profile, counts by the checks, a check counted as
# another, or a count under `off`.
def test_the_classes_are_counted_by_whether_they_have_a_curve_and_by_each_check() raises:
    var modes = List[Curves]()
    modes.append(Curves.Off)
    modes.append(Curves.On)
    for m in range(len(modes)):
        var sizes = _sizes_in(modes[m])
        var tables = Tables()
        _assert_counts(sizes, 0, 0, _no_checks(), "before any run")
        teach(sizes, tables, "burst", 24, _bursting())
        teach(sizes, tables, "young", 3, _bursting())
        teach(sizes, tables, "weak", 24, _bursting())
        for n in range(5):
            var run = without_series(tables, "weak-none-" + String(n), "weak")
            _ = observe(sizes, run, _booked_by())
        var names = List[String]()
        names.append("flat")
        names.append("level")
        for c in range(len(names)):
            for n in range(24):
                var id = names[c] + "-" + String(n)
                var run = series_run(tables, id, names[c], _level(UInt16(16 * (1 + n % 2)), 10), 1)
                assert_true(observe(sizes, run, _booked_by()))
        var bare = without_series(tables, "bare-0", "bare")
        _ = observe(sizes, bare, _booked_by())
        if m == 0:
            _assert_counts(sizes, 0, 0, _no_checks(), "off")
        else:
            var checks = ClassChecks(scored=4, shaped=2, calibrated=6, usable=3, all=1)
            _assert_counts(sizes, 5, 1, checks, "on")


def main() raises:
    test_a_class_of_many_runs_is_read_at_the_points_of_its_burst()
    test_a_curve_is_what_its_runs_used_and_a_host_holds_it_to_its_cores()
    test_a_class_with_one_clean_run_books_a_curve_not_its_flat_number()
    test_adding_runs_changes_the_points_of_a_class()
    test_a_curve_is_known_outside_off_for_a_class_with_a_run_and_with_bounds_known()
    test_a_class_with_few_usable_series_keeps_its_curve()
    test_a_failed_run_of_a_class_never_seen_starts_no_class()
    test_the_classes_are_counted_by_whether_they_have_a_curve_and_by_each_check()
    print("test_sizes_curve: PASS")
