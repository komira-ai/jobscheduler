# =============================================================================
# test_sizes_lower_bound.mojo: the lower bound of a job's own class in its memory
# term (`at_least_bound`): the most a recent run of the class held before it was
# cancelled or lost raises a term whose largest figure is below it to that
# figure, flat, and leaves every other term as it is.
#
# The port of crates/js-sched-placer/src/sizes_lower_bound_tests.rs: all nine of
# its tests, under the names the Rust file gives them.
#
# Differences from Rust:
#
#   - The tuple arguments of the Rust helpers are separate arguments; `ahead_of`
#     is a free function.
#   - `read` is `_read`, `teach_held` is `_teach_held` and `teach_cancel` is
#     `_teach_cancel`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobRecord
from js_types.sched import FarmTime, Resources as Capacity

from js_placer import Curves, JobSizes, TermSource, bounds_of, observe, set_bounds
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_profile_ahead import Ahead, CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    cancelled_of,
    failed_of,
    memory_run_of,
    peak_run,
    queued_spec,
    spec_of_action,
)
from js_placer.testing_profile import bk, sizes_with
from js_placer.testing_sizes import GIB, MIB, needs, of_class

# The `size-class` label of the target's coverage compiles: their target, kind and `cov`.
comptime COV = "run-sql-tests.mojo-compile.cov.build"
# The `size-fallback` label of every compile: its kind.
comptime KIND = "mojo-compile.build.kind"


# The farm time every term is read at.
def _now() -> FarmTime:
    return at(5_000_000)


# A history in mode `curves` over one host of 88 cores and 256 GiB.
def _sizes_in(curves: Curves) -> JobSizes:
    var sizes = sizes_with(curves)
    var caps = List[Capacity]()
    caps.append(Capacity.new(88_000, 256 * GIB))
    set_bounds(sizes, bounds_of(caps))
    return sizes^


# The history key of the target's coverage compile of `test`.
def _action(test: String) -> String:
    return String("komira//src/sql_shell:run_sql_tests mojo_compile cov/tests/", test, "/", test)


# A queued compile of `test`, recorded in `tables` as `id`.
def _compile(mut tables: Tables, id: String, test: String) raises -> JobRecord:
    return queued_spec(tables, id, spec_of_action(_action(test), COV, KIND))


# What the classes of `job` say of its `resource` at `age_ms`, with a cache of its own.
def _read(sizes: JobSizes, job: JobRecord, resource: Resource, age_ms: UInt64) raises -> Ahead:
    var keys = mean_keys_of(job)
    var cache = CurveCache()
    var answer = ahead_of(sizes, keys, resource, age_ms, _now(), cache)
    assert_true(Bool(answer), "bounds are known")
    return answer.value().copy()


# Teaches `sizes` `runs` runs of the coverage compile of `test` that each held `mib` for `secs`
# seconds, four seconds a point.
def _teach_held(
    mut sizes: JobSizes, mut tables: Tables, test: String, runs: Int, mib: UInt32, secs: UInt64
) raises:
    var points = List[UInt32]()
    for _ in range(Int(secs // 4)):
        points.append(mib)
    for at_ in range(runs):
        var spec = spec_of_action(_action(test), COV, KIND)
        var id = String(test, "-", at_)
        var job = memory_run_of(tables, id, spec^, 4, points.copy())
        assert_true(observe(sizes, job, bk()), id)


# Teaches `sizes` a run of the coverage compile of `test` that its client cancelled after 400 s,
# having held `peak` and swapped `swap`.
def _teach_cancel(
    mut sizes: JobSizes, mut tables: Tables, id: String, test: String, peak: UInt64, swap: Optional[UInt64]
) raises:
    var spec = spec_of_action(_action(test), COV, KIND)
    var job = cancelled_of(tables, id, spec^, peak, swap, 400)
    assert_false(observe(sizes, job, bk()), "a cancel is no sample")


def _ages(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


# Asserts a coverage compile whose own class ended one run, cancelled at 23,437 MiB, and kept no
# other, is charged that peak flat for its life (no curve: `TermSource.Flat`), where the same
# compile with no such run is charged its target's other coverage compiles' curve of 7,168 MiB
# for 300 s. Its CPU term does not change: a cancelled run teaches no CPU. Catches the cancelled
# run dropped as if the class had never run (the kin's curve, 16 GiB short of what the run held
# at once), a margin on the bound, and a cancel taught to the class's CPU.
def test_a_class_whose_only_run_was_cancelled_is_charged_its_peak_not_its_kin_s_curve() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_held(sizes, tables, "sibling", 4, 7_168, 300)
    var job = _compile(tables, "q", "multifile")
    var before = _read(sizes, job, Resource.Memory, 0)
    assert_true(before.source == TermSource.Target)
    var kin = before.curve.value().copy().values()
    var most = UInt64(0)
    for i in range(len(kin)):
        if kin[i] > most:
            most = kin[i]
    assert_equal(most, 7_168 * MIB)
    var cpu = _read(sizes, job, Resource.Cpu, 0)
    _teach_cancel(sizes, tables, "cancel", "multifile", 23_437 * MIB, Optional[UInt64]())
    for age_ms in _ages(0, 200_000, 3 * 3_600_000):
        var after = _read(sizes, job, Resource.Memory, age_ms)
        assert_false(Bool(after.curve), String(age_ms, " ms"))
        assert_equal(after.flat, 23_437 * MIB, String(age_ms, " ms"))
        assert_true(after.source == TermSource.Flat, String(age_ms, " ms"))
    assert_true(_read(sizes, job, Resource.Cpu, 0) == cpu)


# Asserts a class whose only runs were cancelled ends the memory chain as a class the profiles
# dropped does: a coverage compile whose own class ended one run, cancelled at 20 GiB, is charged
# that bound flat for its life, and not its target's other compiles' curve of 30,720 MiB for
# 300 s, which it was charged before the cancel. Catches a class whose runs measured its memory
# read by another class's curve because none of its runs gave a sample.
def test_a_class_whose_only_runs_were_cancelled_ends_the_chain_at_its_bound() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_held(sizes, tables, "sibling", 4, 30_720, 300)
    var job = _compile(tables, "q", "multifile")
    var before = _read(sizes, job, Resource.Memory, 0)
    assert_true(before.source == TermSource.Target)
    _teach_cancel(sizes, tables, "cancel", "multifile", 20 * GIB, Optional[UInt64]())
    for age_ms in _ages(0, 200_000, 3 * 3_600_000):
        var after = _read(sizes, job, Resource.Memory, age_ms)
        assert_false(Bool(after.curve), String(age_ms, " ms"))
        assert_equal(after.flat, 20 * GIB, String(age_ms, " ms"))
        assert_true(after.source == TermSource.Flat, String(age_ms, " ms"))


# Asserts a class whose own curve reaches its bound keeps its curve and flat figure exactly: two
# runs of 10,240 MiB for 100 s and a cancel at 8 GiB read as the two runs alone, at age 0 and at
# 50 s. Catches the bound charged flat whatever the class's own runs held (a term of 8 GiB for
# life in place of a 100 s curve), and the bound raising points below it inside a curve above it.
def test_a_class_whose_curve_reaches_its_bound_keeps_its_curve() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_held(sizes, tables, "joins", 2, 10_240, 100)
    var job = _compile(tables, "q", "joins")
    var before = List[Ahead]()
    for age in _ages(0, 50_000):
        before.append(_read(sizes, job, Resource.Memory, age))
    assert_true(before[0].source == TermSource.Class)
    _teach_cancel(sizes, tables, "cancel", "joins", 8 * GIB, Optional[UInt64]())
    for n in range(2):
        var age = UInt64(0)
        if n == 1:
            age = 50_000
        var after = _read(sizes, job, Resource.Memory, age)
        assert_true(after == before[n], String(age, " ms"))


# Asserts a class whose own curve stays below its bound is charged the bound flat: two runs of
# 4,096 MiB for 100 s and a cancel at 12 GiB read as 12 GiB with no curve, for a new job and for
# one that has outlived both runs, whose flat figure would be their 4 GiB mean. Catches the curve
# kept below what a cancelled run held, and the bound left out of the flat figure past the runs.
def test_a_class_whose_curve_stays_below_its_bound_is_charged_the_bound_flat() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_held(sizes, tables, "iceberg", 2, 4_096, 100)
    _teach_cancel(sizes, tables, "cancel", "iceberg", 12 * GIB, Optional[UInt64]())
    var job = _compile(tables, "q", "iceberg")
    for age_ms in _ages(0, 200_000):
        var after = _read(sizes, job, Resource.Memory, age_ms)
        assert_false(Bool(after.curve), String(age_ms, " ms"))
        assert_equal(after.flat, 12 * GIB, String(age_ms, " ms"))
        assert_true(after.source == TermSource.Flat)


# Asserts a flat figure (a class with peaks and no series, so no curve) is raised to a bound above
# it and kept above a bound below it: peaks of 2 GiB with a cancel at 9 GiB read 9 GiB; peaks of
# 6 GiB with a cancel at 4 GiB read their 6 GiB mean. Catches the bound in place of a larger
# figure (charging less than the class's runs used) and the bound left out of the flat figure.
def test_a_flat_figure_is_raised_to_a_bound_above_it_and_kept_above_one_below_it() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var classes: List[String] = ["light", "heavy"]
    var peaks: List[UInt64] = [2 * GIB, 6 * GIB]
    var cancels: List[UInt64] = [9 * GIB, 4 * GIB]
    for c in range(2):
        for at_ in range(2):
            var job = peak_run(tables, String(classes[c], "-", at_), classes[c], peaks[c])
            assert_true(observe(sizes, job, bk()))
        var spec = of_class(classes[c], needs(0, 0))
        var job = cancelled_of(tables, String(classes[c], "-x"), spec^, cancels[c], Optional[UInt64](), 400)
        assert_false(observe(sizes, job, bk()))
    var light = _read(
        sizes, queued_spec(tables, "q-light", of_class("light", needs(0, 0))), Resource.Memory, 0
    )
    assert_false(Bool(light.curve))
    assert_equal(light.flat, 9 * GIB)
    var heavy = _read(
        sizes, queued_spec(tables, "q-heavy", of_class("heavy", needs(0, 0))), Resource.Memory, 0
    )
    assert_false(Bool(heavy.curve))
    assert_equal(heavy.flat, 6 * GIB)


# Asserts the bound is the cancelled run's peak plus its swap peak: a cancel that held 20 GiB and
# swapped 3 GiB charges 23 GiB. Catches the swap left out, which a run whose memory was pushed out
# held too.
def test_the_bound_adds_the_cancelled_run_s_swap_peak() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_cancel(sizes, tables, "cancel", "spill", 20 * GIB, Optional[UInt64](3 * GIB))
    var after = _read(sizes, _compile(tables, "q", "spill"), Resource.Memory, 0)
    assert_false(Bool(after.curve))
    assert_equal(after.flat, 23 * GIB)


# Asserts a cancel that measured no memory (a peak of 0) and a failed run whatever it held give
# no bound: the compile is charged as a compile of a class that never ran. Catches a cancel with
# no measurement read as a bound of 0 or more, and failed runs taken as bounds.
def test_a_cancel_that_measured_nothing_or_a_failed_run_raises_nothing() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_held(sizes, tables, "sibling", 4, 7_168, 300)
    var never = _read(sizes, _compile(tables, "q-never", "never"), Resource.Memory, 0)
    _teach_cancel(sizes, tables, "cancel", "empty", 0, Optional[UInt64](GIB))
    var spec = spec_of_action(_action("broken"), COV, KIND)
    assert_false(observe(sizes, failed_of(tables, "failed", spec^), bk()))
    var tests: List[String] = ["empty", "broken"]
    for test in tests:
        var job = _compile(tables, String("q-", test), test)
        assert_true(_read(sizes, job, Resource.Memory, 0) == never, test)


# Asserts a job is raised by its own class's bound alone: a cancel of one compile at 30 GiB,
# which its target class and target kind class are taught too, leaves another compile of the
# target, read by its target's curve, as it was. Catches a bound read from a stand-in class, which
# would charge every new action of a target what one of its actions held.
def test_a_bound_raises_its_own_class_alone() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_held(sizes, tables, "sibling", 4, 7_168, 300)
    var other = _compile(tables, "q", "q6")
    var before = _read(sizes, other, Resource.Memory, 0)
    _teach_cancel(sizes, tables, "cancel", "s3", 30 * GIB, Optional[UInt64]())
    assert_true(_read(sizes, other, Resource.Memory, 0) == before)


# Asserts a bound is held at the most memory a host has, as the class's own figure is: a cancel
# at 200 GiB on a farm of 256 GiB hosts charges 200 GiB, and 64 GiB once the largest host has
# 64 GiB. Catches a bound charged above every host, which no host could ever take.
def test_a_bound_is_held_at_the_most_memory_a_host_has() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    _teach_cancel(sizes, tables, "cancel", "huge", 200 * GIB, Optional[UInt64]())
    var job = _compile(tables, "q", "huge")
    assert_equal(_read(sizes, job, Resource.Memory, 0).flat, 200 * GIB)
    var caps = List[Capacity]()
    caps.append(Capacity.new(88_000, 64 * GIB))
    set_bounds(sizes, bounds_of(caps))
    assert_equal(_read(sizes, job, Resource.Memory, 0).flat, 64 * GIB)


def main() raises:
    test_a_class_whose_only_run_was_cancelled_is_charged_its_peak_not_its_kin_s_curve()
    test_a_class_whose_only_runs_were_cancelled_ends_the_chain_at_its_bound()
    test_a_class_whose_curve_reaches_its_bound_keeps_its_curve()
    test_a_class_whose_curve_stays_below_its_bound_is_charged_the_bound_flat()
    test_a_flat_figure_is_raised_to_a_bound_above_it_and_kept_above_one_below_it()
    test_the_bound_adds_the_cancelled_run_s_swap_peak()
    test_a_cancel_that_measured_nothing_or_a_failed_run_raises_nothing()
    test_a_bound_raises_its_own_class_alone()
    test_a_bound_is_held_at_the_most_memory_a_host_has()
    print("test_sizes_lower_bound: PASS")
