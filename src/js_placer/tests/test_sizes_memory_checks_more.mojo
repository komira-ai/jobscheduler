# =============================================================================
# test_sizes_memory_checks_more.mojo: the second half of the tests of a class's
# memory charge and its six memory checks as `JobSizes` keeps them: a run scored
# against the curve of the first, a run that booked no memory, a run its host's
# memory ended, how the counts split the classes, a kind's profile and a history
# that keeps no profile.
#
# Ported from crates/js-sched-placer/src/sizes_memory_checks_tests.rs
# The first seven tests of that file are in test_sizes_memory_checks.mojo; the
# helpers (`_Class` and the rest) are repeated here so that each file stands
# alone.
#
# Differences from the Rust code:
#   - The `Class` helper is the struct `_Class` (its `name` is a field the
#     tests change), and a `MemoryClassChecks` with some counts changed is
#     written out by `_checks(scored, shaped, held_out, exact_peak,
#     series_whole, spread, all)`; the Rust struct update names which count
#     moved, and a comment on each says so.
#   - `memory_curve_counts` answers a tuple whose three parts are asserted by
#     `_Class.assert_counts`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.curves import MemoryClassChecks
from js_placer.sizes import JobSizes
from js_placer.sizes_base import key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_kind import KindCurves
from js_placer.sizes_observe_on import observe
from js_placer.sizes_profile_on import memory_charge_of, memory_curve_counts, memory_curve_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import memory_run, queued_of, spec_falling_back
from js_placer.testing_profile import memory_series
from js_placer.testing_sizes import GIB, MIB, booked, needs, of_class, output, ran_for
from js_jobs import JobEnd, JobRecord, JobResult, ResultReason
from js_sizing import Key, MemoryCurve
from js_types import MemorySeries
from js_types.sched import FarmTime

# What every run of this module books, as the history teaches it: 32 GiB, more than any
# series here peaks at but the one of `a_run_that_booked_no_memory_is_held_to_no_flat_booking`.
comptime FLAT: UInt64 = 32 * GIB

# The wall time of a run: a minute.
comptime WALL_NS: UInt64 = 60_000_000_000


# The farm time every curve is read at.
def _now() -> FarmTime:
    return at(5_000_000)


def _u32s(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


# A series of 60 s, one MiB point a second: `low` for the first `at_second` seconds, `high` for
# the rest.
def _stepped(low: UInt32, at_second: Int, high: UInt32) -> List[UInt32]:
    var points = _u32s(low, at_second)
    points.extend(_u32s(high, 60 - at_second))
    return points^


# The class that rises over its life: 1 GiB for 40 s, then 10 GiB to 60 s. Its memory is shaped
# (it changes over its life), its peak is 10 GiB.
def _rising() -> List[UInt32]:
    return _stepped(1024, 40, 10240)


# The class that falls over its life: 10 GiB for 20 s, then 1 GiB to 60 s. A run of it that
# holds 5 GiB over its last 20 s is above what the class is charged from 20 s on, and under
# its age-0 charge.
def _falling() -> List[UInt32]:
    var points = _u32s(10240, 20)
    points.extend(_u32s(1024, 40))
    return points^


# `_falling` but for 5 GiB in its last 20 s.
def _falling_then_rising() -> List[UInt32]:
    var points = _falling()
    for i in range(40, 60):
        points[i] = 5120
    return points^


# A whole memory series of `points` MiB at one second a point.
def _whole(points: List[UInt32]) raises -> MemorySeries:
    return memory_series(points, False)


# The counts of the checks: the classes passing each of the six (all but `n` zero where a
# test says so), in the order of the fields.
def _checks(
    scored: UInt64,
    shaped: UInt64,
    held_out: UInt64,
    exact_peak: UInt64,
    series_whole: UInt64,
    spread: UInt64,
    all: UInt64,
) -> MemoryClassChecks:
    return MemoryClassChecks(
        scored=scored,
        shaped=shaped,
        held_out=held_out,
        exact_peak=exact_peak,
        series_whole=series_whole,
        spread=spread,
        all=all,
    )


# What the counts of no class are.
def _none() -> MemoryClassChecks:
    return _checks(0, 0, 0, 0, 0, 0, 0)


# What the counts of `n` classes that pass every check are.
def _every(n: UInt64) -> MemoryClassChecks:
    return _checks(n, n, n, n, n, n, n)


def _assert_checks(got: MemoryClassChecks, want: MemoryClassChecks, msg: String) raises:
    assert_equal(got.scored, want.scored, msg + ": scored")
    assert_equal(got.shaped, want.shaped, msg + ": shaped")
    assert_equal(got.held_out, want.held_out, msg + ": held_out")
    assert_equal(got.exact_peak, want.exact_peak, msg + ": exact_peak")
    assert_equal(got.series_whole, want.series_whole, msg + ": series_whole")
    assert_equal(got.spread, want.spread, msg + ": spread")
    assert_equal(got.all, want.all, msg + ": all")


def _same_curve(a: Optional[MemoryCurve], b: Optional[MemoryCurve]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


# One class of a history in a mode, and the tables its runs are recorded in.
struct _Class(Movable):
    var sizes: JobSizes
    var tables: Tables
    var name: String
    var key: Key
    var taught: Int

    # A class `name` with no run, under `curves`.
    def __init__(out self, name: String, curves: Curves) raises:
        var tables = Tables()
        var key = key_of(queued_of(tables, "queued", name))
        self.sizes = JobSizes.new().with_curves(curves)
        self.tables = tables^
        self.name = name.copy()
        self.key = key^
        self.taught = 0

    # The next run's id.
    def next_id(mut self) -> String:
        self.taught += 1
        var text = String(self.taught)
        if self.taught < 10:
            var joined = "0" + text
            text = joined^
        return self.name + "-" + text

    # A successful run with the whole series `points`, booked `memory_bytes`.
    def learns_booked(mut self, points: List[UInt32], memory_bytes: UInt64) raises:
        var id = self.next_id()
        var job = memory_run(self.tables, id, self.name, points)
        _ = observe(self.sizes, job, booked(2000, memory_bytes))

    # A successful run with the whole series `points`, booked `FLAT`.
    def learns(mut self, points: List[UInt32]) raises:
        self.learns_booked(points, FLAT)

    # `runs` successful runs with the whole series `points`.
    def learns_runs(mut self, runs: Int, points: List[UInt32]) raises:
        for _ in range(runs):
            self.learns(points)

    # A run exiting with `exit_code` that reports `series` and the exact peak `peak_bytes`,
    # booked `FLAT`.
    def ends(mut self, exit_code: Int32, series: Optional[MemorySeries], peak_bytes: UInt64) raises:
        var id = self.next_id()
        var out = output(peak_bytes, WALL_NS)
        out.memory_series = series.copy()
        var end = JobEnd.exited(exit_code, out^)
        var spec = of_class(self.name, needs(0, 0))
        var job = ran_for(
            self.tables, id, Optional[String](), spec^, booked(2000, 4 * GIB), end^, WALL_NS
        )
        _ = observe(self.sizes, job, booked(2000, FLAT))

    # A successful run that records a partial series (its host adopted it late), peaking at
    # `peak_bytes`.
    def learns_partial(mut self, peak_bytes: UInt64) raises:
        var series = memory_series(_u32s(1024, 60), True)
        self.ends(0, Optional[MemorySeries](series^), peak_bytes)

    # A successful run that records no series, peaking at `peak_bytes`.
    def learns_bare(mut self, peak_bytes: UInt64) raises:
        self.ends(0, Optional[MemorySeries](), peak_bytes)

    # A run its host's memory ended, whose series is `points` MiB, booked `booked_bytes`.
    def killed(mut self, points: List[UInt32], booked_bytes: UInt64) raises:
        var id = self.next_id()
        var job = memory_run(self.tables, id, self.name, points)
        var result = job.result.value().copy()
        result.reason = ResultReason.HostMemory
        result.exit_code = Optional[Int32](137)
        job.result = Optional[JobResult](result^)
        assert_true(observe(self.sizes, job, booked(2000, booked_bytes)), id)

    # The classes passing each check.
    def checks(self) -> MemoryClassChecks:
        var counts = memory_curve_counts(self.sizes)
        return counts[2].copy()

    # Asserts the counts of classes with a memory run, without, and passing each check.
    def assert_counts(self, curve: UInt64, flat: UInt64, want: MemoryClassChecks, msg: String) raises:
        var counts = memory_curve_counts(self.sizes)
        assert_equal(counts[0], curve, msg + ": classes with a memory run")
        assert_equal(counts[1], flat, msg + ": classes without")
        _assert_checks(counts[2], want, msg)

    # The memory charge of the class at `_now`.
    def charge(self) -> Optional[MemoryCurve]:
        return memory_charge_of(self.sizes, self.key, FLAT, _now())

    # The memory curve of the class at `_now`.
    def curve(self) -> Optional[MemoryCurve]:
        return memory_curve_of(self.sizes, self.key, FLAT, _now())


# A class of 24 runs of `_rising`, which passes all six memory checks.
def _passing() raises -> _Class:
    var class_ = _Class("link", Curves.On)
    class_.learns_runs(24, _rising())
    return class_^


# Asserts that a run is scored against the curve its class's first run gave: a second run that
# rises above the first (5 GiB over the 1 GiB the first held from 20 s on) misses, and the same
# run as a class's first run, which has no curve to be held to, passes; both classes are
# charged. Catches a run scored against a curve the class does not have, and a class that
# waits for scored runs before it scores its runs.
def test_a_second_run_is_scored_against_the_curve_of_the_first_and_a_first_run_against_none() raises:
    # held_out misses, exact_peak and spread pass.
    var miss = _checks(0, 0, 0, 1, 0, 1, 0)
    var second = _Class("second", Curves.On)
    second.learns(_falling())
    second.learns(_falling_then_rising())
    assert_true(Bool(second.charge()))
    second.assert_counts(1, 0, miss, "a second run above the first")

    var first = _Class("first", Curves.On)
    first.learns(_falling_then_rising())
    assert_true(Bool(first.charge()))
    # The same counts with held_out passing.
    var pass_ = _checks(0, 0, 1, 1, 0, 1, 0)
    first.assert_counts(1, 0, pass_, "a first run")


# Asserts that a run that booked no memory (a whole host) is held to no flat booking: a run
# peaking at 33 000 MiB after 24 runs of a class peaking at 30 720 MiB passes the held-out and
# exact-peak counts when it booked 0 (the curve is not held to its flat, so its age-0 charge is
# the margin over 30 720 MiB, above 32 GiB), and misses both when it booked 32 GiB (the curve is
# held to it, and the run is above); the class is charged either way. Catches a booking of 0
# taken as a flat of 0, which would hold the curve to nothing, and a booking of 0 as flat.
def test_a_run_that_booked_no_memory_is_held_to_no_flat_booking() raises:
    var big = _stepped(3072, 40, 30720)
    var beyond = _stepped(3072, 40, 33000)

    var free = _Class("big", Curves.On)
    free.learns_runs(24, big)
    var curve = free.curve()
    assert_true(Bool(curve), "it has a curve")
    assert_equal(curve.value().age0(), FLAT)
    free.learns_booked(beyond, 0)
    assert_true(Bool(free.charge()))
    assert_equal(free.checks().held_out, 1)
    assert_equal(free.checks().exact_peak, 1)

    var held = _Class("big", Curves.On)
    held.learns_runs(24, big)
    held.learns(beyond)
    assert_true(Bool(held.charge()))
    assert_equal(held.checks().held_out, 0)
    assert_equal(held.checks().exact_peak, 0)


# Asserts how a run its host's memory ended is scored: one that held 10 GiB of a 16 GiB booking
# moves no count, one that held it of a 4 GiB booking moves the held-out count (the scored
# window) and the count passing all six, and keeps the class's memory curve from the shadow (the
# kill window) while the class keeps its charge; and 15 runs later the miss is still there, and
# at the 16th it has left both windows. A kill does not count in the whole-series check. Catches
# a kill scored in one window only, one at its booking counted as a miss, a miss forgotten early
# or late, and a kill that gates the charge.
def test_a_kill_above_its_charge_moves_the_held_out_count_and_ages_out_after_16_runs() raises:
    var class_ = _passing()
    class_.killed(_rising(), 16 * GIB)
    class_.assert_counts(1, 0, _every(1), "a kill at 16 GiB")
    assert_true(Bool(class_.curve()))

    class_.killed(_rising(), 4 * GIB)
    assert_true(Bool(class_.charge()))
    assert_false(Bool(class_.curve()))
    # Every check passes but held_out, and with it all.
    var missed = _checks(1, 1, 0, 1, 1, 1, 0)
    class_.assert_counts(1, 0, missed, "a kill at 4 GiB")

    class_.learns_runs(15, _rising())
    assert_false(Bool(class_.curve()))
    class_.assert_counts(1, 0, missed, "15 runs later")
    class_.learns(_rising())
    assert_true(Bool(class_.curve()))
    class_.assert_counts(1, 0, _every(1), "16 runs later")


# Asserts how the counts split the classes: a class with a memory run kept is counted as curve
# whatever its checks say (a class whose memory is the same at every second, 2 GiB for 20 s,
# which has no shape, is charged and fails only the shaped count), a class whose runs kept no
# memory run (a successful run with no series) as flat, and its checks are counted as the
# checks of a class with no run: held out and exact peak. Catches counts that lump classes
# together, a class gated out of the curve count by a check, and a flat class counted as curve.
def test_the_counts_split_the_classes_with_a_memory_run_from_those_without() raises:
    var class_ = _passing()
    class_.name = "steady"
    class_.learns_runs(24, _u32s(2048, 20))
    var steady = key_of(queued_of(class_.tables, "queued-steady", "steady"))
    var charged = memory_charge_of(class_.sizes, steady, FLAT, _now())
    assert_true(Bool(charged), "a class with no shape is charged")
    assert_true(charged.value().age0() >= 2048 * MIB)
    assert_true(charged.value().age0() < FLAT)
    assert_true(Bool(class_.charge()))
    # Two classes pass every check but shaped and all, which the steady class fails.
    var both = _checks(2, 1, 2, 2, 2, 2, 1)
    class_.assert_counts(2, 0, both, "the steady class beside the rising one")

    class_.name = "bare"
    class_.learns_bare(GIB)
    var bare = key_of(queued_of(class_.tables, "queued-bare", "bare"))
    assert_false(Bool(memory_charge_of(class_.sizes, bare, FLAT, _now())))
    # The same counts with held_out and exact_peak counting the class with no run too.
    var three = _checks(2, 1, 3, 3, 2, 2, 1)
    class_.assert_counts(2, 1, three, "a class with no memory run")


# A successful run `id` of `class_` that names `kind` as its fallback, with the whole series
# `points` MiB at one second a point.
def _memory_run_falling_back(
    mut tables: Tables, id: String, class_: String, kind: String, points: List[UInt32]
) raises -> JobRecord:
    var secs = UInt64(len(points))
    var most: UInt32 = 0
    for i in range(len(points)):
        if points[i] > most:
            most = points[i]
    var peak = UInt64(most) * MIB
    var out = output(peak, secs * 1_000_000_000)
    out.memory_series = Optional[MemorySeries](memory_series(points, False))
    var end = JobEnd.exited(0, out^)
    var spec = spec_falling_back(class_, kind)
    return ran_for(
        tables, id, Optional[String](), spec^, booked(2000, 4 * GIB), end^, secs * 1_000_000_000
    )


# Asserts that a kind's profile is counted as the class it is keyed as: one run of the class
# `thin` that names the kind `early` as its fallback makes two classes with a memory run while
# kinds are taught, and one when they are not. Catches counts that leave a kind's profile out,
# and kinds taught under `off`.
def test_a_kinds_profile_counts_as_the_class_it_is_keyed_as() raises:
    var kinds_list = List[KindCurves]()
    var classes_list = List[UInt64]()
    kinds_list.append(KindCurves.Shadow)
    classes_list.append(2)
    kinds_list.append(KindCurves.Off)
    classes_list.append(1)
    for i in range(len(kinds_list)):
        var classes = classes_list[i]
        var tables = Tables()
        var sizes = JobSizes.new().with_curves(Curves.On).with_kind_curves(kinds_list[i])
        var job = _memory_run_falling_back(tables, "thin-01", "thin", "early", _rising())
        assert_true(observe(sizes, job, booked(2000, FLAT)), kinds_list[i].as_str())
        var counts = memory_curve_counts(sizes)
        assert_equal(counts[0], classes, kinds_list[i].as_str())
        assert_equal(counts[1], 0, kinds_list[i].as_str())
        # held_out, exact_peak and spread: the checks a single run can pass, for each class.
        _assert_checks(counts[2], _checks(0, 0, classes, classes, 0, classes, 0), kinds_list[i].as_str())


# Asserts that no profile is kept under `Curves.Off`: after 24 runs the counts are zero
# and the class has no curve and no charge, while the same runs under `Curves.Shadow` count
# one curve class passing all six checks. Catches profiles learned with curves off, and counts
# that read them.
def test_the_counts_are_zero_when_profiles_are_not_kept() raises:
    var off = _Class("link", Curves.Off)
    off.learns_runs(24, _rising())
    off.assert_counts(0, 0, _none(), "off")
    assert_false(Bool(off.curve()))
    assert_false(Bool(off.charge()))

    var shadow = _Class("link", Curves.Shadow)
    shadow.learns_runs(24, _rising())
    shadow.assert_counts(1, 0, _every(1), "shadow")
    assert_true(Bool(shadow.charge()))


def main() raises:
    test_a_second_run_is_scored_against_the_curve_of_the_first_and_a_first_run_against_none()
    test_a_run_that_booked_no_memory_is_held_to_no_flat_booking()
    test_a_kill_above_its_charge_moves_the_held_out_count_and_ages_out_after_16_runs()
    test_the_counts_split_the_classes_with_a_memory_run_from_those_without()
    test_a_kinds_profile_counts_as_the_class_it_is_keyed_as()
    test_the_counts_are_zero_when_profiles_are_not_kept()
    print("test_sizes_memory_checks_more: PASS")
