# =============================================================================
# test_sizes_memory_checks.mojo: a class's memory charge and its six memory
# checks as `JobSizes` keeps them: a class is charged its remaining maximum from
# its first kept memory run (`memory_charge_of`), and the checks only measure its
# curve (`memory_curve_counts` counts the classes passing each), after runs that
# stay within the curve, rise above it, peak over its age-0 charge, record no
# whole series, spread too wide, book no memory or are ended by their host's
# memory. Runs of the job tables on the in-memory fake; every clock is the
# test's.
#
# Ported from crates/js-sched-placer/src/sizes_memory_checks_tests.rs
# The first seven tests of that file are here (to a_spread_of_exactly_twice_the_
# median_passes_and_above_it_moves_only_the_spread_count); the other six are in
# test_sizes_memory_checks_more.mojo.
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


# Asserts that a class with no run has no charge and no count, that its first run charges it
# (one kept run is enough: the counts move from none to one curve class, passing only the
# checks a single run can pass), the charge being the run's own values with the margin (10 GiB
# for its first 20 s, then at least 1 GiB, never above the flat booking), that its memory curve
# for the shadow waits for 16 scored runs (23 runs: none) and is the same figure as the charge
# at 24. Catches a charge that waits for scored runs, a charge from the flat booking, and a
# memory curve read before its 16 scored runs.
def test_a_class_is_charged_from_its_first_kept_run_and_its_curve_waits_for_16_scored_runs() raises:
    var class_ = _Class("fall", Curves.On)
    assert_false(Bool(class_.charge()))
    class_.assert_counts(0, 0, _none(), "no run")

    class_.learns(_falling())
    var charged = class_.charge()
    assert_true(Bool(charged), "one kept run charges")
    var charge = charged.value().copy()
    assert_false(Bool(class_.curve()))
    # held_out, exact_peak and spread: the checks a single run can pass.
    class_.assert_counts(1, 0, _checks(0, 0, 1, 1, 0, 1, 0), "one run")
    assert_true(charge.age0() >= 10240 * MIB)
    assert_true(charge.age0() < FLAT)
    var later = charge.remaining_max(30_000)
    assert_true(later >= GIB)
    assert_true(later < charge.age0())

    class_.learns_runs(22, _falling())
    assert_true(Bool(class_.charge()))
    assert_false(Bool(class_.curve()))
    class_.learns(_falling())
    assert_true(_same_curve(class_.curve(), class_.charge()))
    class_.assert_counts(1, 0, _every(1), "24 runs")


# Asserts that one run charges its own values, not the flat booking: a class of one run peaking
# at 10 GiB is charged the same age-0 figure whether its flat booking is 32 GiB or 64 GiB, and
# at most 2 GiB (exactly) when its flat booking is 2 GiB. Catches a one-run charge that reads as
# the flat booking, and one that is not capped at it.
def test_a_one_run_charge_is_its_own_values_and_never_above_the_flat_booking() raises:
    var class_ = _Class("link", Curves.On)
    class_.learns(_rising())
    var own_charge = memory_charge_of(class_.sizes, class_.key, FLAT, _now())
    assert_true(Bool(own_charge), "one run charges")
    var own = own_charge.value().age0()
    assert_true(own >= 10240 * MIB)
    assert_true(own < FLAT)
    var doubled = memory_charge_of(class_.sizes, class_.key, 2 * FLAT, _now())
    assert_true(Bool(doubled), "one run charges")
    assert_equal(doubled.value().age0(), own)
    var small = memory_charge_of(class_.sizes, class_.key, 2 * GIB, _now())
    assert_true(Bool(small), "one run charges")
    assert_equal(small.value().age0(), 2 * GIB)
    assert_equal(small.value().remaining_max(59_000), 2 * GIB)


# Asserts that a run whose series rises above the remaining maximum its class was charged from
# 20 s on (5 GiB where the class held 1 GiB) moves only the held-out count, from 1 to 0 (and
# with it the count of classes passing all six): the class keeps its charge and the counts of
# curve and flat classes, and its memory curve stays for the shadow (the kill gate is not
# touched). Catches a check that gates the charge, a series above the remaining maximum taken as
# held, and a miss that moves another check's count.
def test_a_run_rising_above_the_remaining_maximum_moves_only_the_held_out_count() raises:
    var class_ = _Class("fall", Curves.On)
    class_.learns_runs(24, _falling())
    assert_true(Bool(class_.charge()))
    class_.assert_counts(1, 0, _every(1), "24 runs")

    class_.learns(_falling_then_rising())
    assert_true(Bool(class_.charge()))
    assert_true(Bool(class_.curve()))
    # Every check passes but held_out, and with it all.
    class_.assert_counts(1, 0, _checks(1, 1, 0, 1, 1, 1, 0), "the rising run")


# Asserts that a run whose exact peak is 1 byte over the age-0 charge of its class moves only
# the exact-peak count (and the count passing all six), and one whose peak is exactly the age-0
# charge moves none, whether the over run records no series or a partial one (so only the exact
# peak is held to the charge); the class keeps its charge in each. Catches the peak compared
# with less than, against the flat booking instead of the age-0 charge, and a check that gates
# the charge.
def test_a_peak_one_byte_over_the_age_0_charge_moves_only_the_exact_peak_count() raises:
    var curve = _passing().curve()
    assert_true(Bool(curve), "the class has a curve")
    var age0 = curve.value().age0()
    assert_true(age0 < FLAT)

    var exact = _passing()
    exact.learns_bare(age0)
    assert_true(Bool(exact.charge()))
    exact.assert_counts(1, 0, _every(1), "a peak at the charge")

    # Every check passes but exact_peak, and with it all.
    var over_peak = _checks(1, 1, 1, 0, 1, 1, 0)
    var over = _passing()
    over.learns_bare(age0 + 1)
    assert_true(Bool(over.charge()))
    over.assert_counts(1, 0, over_peak, "a peak one byte over")

    var partial = _passing()
    partial.learns_partial(age0 + 1)
    assert_true(Bool(partial.charge()))
    partial.assert_counts(1, 0, over_peak, "a partial series over")


# Asserts the whole-series boundary of the last 16 runs: after 24 whole runs, four more with a
# partial series or none (12 of 16 whole) move no count, and a fifth (11 of 16) moves only the
# whole-series count (and the count passing all six); the class keeps its charge and its memory
# curve. Catches a boundary of 11 or 13, a run with a partial series or none counted as whole,
# and a check that gates the charge.
def test_a_class_needs_12_whole_series_in_its_last_16_runs_to_pass_that_check() raises:
    var twelve = _passing()
    twelve.learns_partial(GIB)
    twelve.learns_partial(GIB)
    twelve.learns_bare(GIB)
    twelve.learns_bare(GIB)
    assert_true(Bool(twelve.charge()))
    twelve.assert_counts(1, 0, _every(1), "12 of 16 whole")

    var eleven = _passing()
    eleven.learns_partial(GIB)
    eleven.learns_partial(GIB)
    eleven.learns_partial(GIB)
    eleven.learns_bare(GIB)
    eleven.learns_bare(GIB)
    assert_true(Bool(eleven.charge()))
    assert_true(Bool(eleven.curve()))
    # Every check passes but series_whole, and with it all.
    eleven.assert_counts(1, 0, _checks(1, 1, 1, 1, 0, 1, 0), "11 of 16 whole")


# Asserts that a run that failed is a run with no whole series even when it recorded one: four
# failed runs after 24 whole ones (12 of 16 whole) move no count, a fifth moves only the
# whole-series count and the class keeps its charge; and a failed run of a class with no run
# starts no class. Catches a failed run counted as whole, a failed run held against the curve,
# and a failure that makes a class.
def test_a_failed_run_pushes_a_series_that_is_not_whole() raises:
    var class_ = _passing()
    for _ in range(4):
        class_.ends(1, Optional[MemorySeries](_whole(_rising())), 10240 * MIB)
    assert_true(Bool(class_.charge()))
    class_.assert_counts(1, 0, _every(1), "four failed runs")
    class_.ends(1, Optional[MemorySeries](_whole(_rising())), 10240 * MIB)
    assert_true(Bool(class_.charge()))
    # Every check passes but series_whole, and with it all.
    class_.assert_counts(1, 0, _checks(1, 1, 1, 1, 0, 1, 0), "five failed runs")

    var none = _Class("never-ran", Curves.On)
    none.ends(1, Optional[MemorySeries](_whole(_rising())), GIB)
    assert_false(Bool(none.curve()))
    none.assert_counts(0, 0, _none(), "a failed first run")


# The 24 runs of the spread test: two whose last second holds `hi` MiB (the peak of the class's
# runs apart from its other 22), then 22 that peak at 5 GiB.
def _spread_class(hi: UInt32) raises -> _Class:
    var base = _stepped(512, 40, 5120)
    var spiked = base.copy()
    spiked[59] = hi
    var class_ = _Class("spread", Curves.On)
    class_.learns_runs(2, spiked)
    class_.learns_runs(22, base)
    return class_^


# Asserts the spread boundary: of 24 kept runs, 22 peaking at 5 GiB and two at 10 GiB (the 95th
# percentile exactly twice the median) pass, and two at 10 GiB and 1 MiB fail and move only the
# spread count (and the count passing all six); both are charged. Catches a bound of less than
# twice the median, of more, a spread read from the mean instead of the percentile, and a check
# that gates the charge.
def test_a_spread_of_exactly_twice_the_median_passes_and_above_it_moves_only_the_spread_count() raises:
    var exact = _spread_class(10240)
    assert_true(Bool(exact.charge()))
    exact.assert_counts(1, 0, _every(1), "twice the median")

    var above = _spread_class(10241)
    assert_true(Bool(above.curve()))
    assert_true(Bool(above.charge()))
    # Every check passes but spread, and with it all.
    above.assert_counts(1, 0, _checks(1, 1, 1, 1, 1, 0, 0), "above twice the median")


def main() raises:
    test_a_class_is_charged_from_its_first_kept_run_and_its_curve_waits_for_16_scored_runs()
    test_a_one_run_charge_is_its_own_values_and_never_above_the_flat_booking()
    test_a_run_rising_above_the_remaining_maximum_moves_only_the_held_out_count()
    test_a_peak_one_byte_over_the_age_0_charge_moves_only_the_exact_peak_count()
    test_a_class_needs_12_whole_series_in_its_last_16_runs_to_pass_that_check()
    test_a_failed_run_pushes_a_series_that_is_not_whole()
    test_a_spread_of_exactly_twice_the_median_passes_and_above_it_moves_only_the_spread_count()
    print("test_sizes_memory_checks: PASS")
