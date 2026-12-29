# Ported from crates/js-sched-placer/src/sizes_profile_ahead_tests.rs (the first eight of its sixteen tests).
# The other eight are in test_sizes_profile_ahead_more.mojo.
#
# What a job's class says of the job (`ahead_of`): its term of each resource, from the
# class's curve read at the job's own age, or its flat figure. Runs of the job tables on the
# in-memory fake, each with the series its host recorded; every clock is the test's.
#
# Differences from the Rust file: a `Duration` is nanoseconds; the `(resource, age_ms)` and
# `(age_ms, now)` tuples are separate arguments; the tests of both halves keep the helper
# block below (`_now`, `_sizes_in`, `_read`, `_ahead`, the list builders), because a test
# file imports no other test file.

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import ClassCurve, JobCurve, TailSpans
from js_types.sched import FarmTime, Resources as Capacity

from js_placer import Curves, JobSizes, KindCurves, bounds_of, observe, set_bounds
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_profile_ahead import (
    Ahead,
    CurveCache,
    FLAT_TERM_MS,
    Resource,
    followed_by,
)
from js_placer.sizes_profile_ahead_on import ahead_of, kind_curve_of
from js_placer.testing import Tables, at
from js_placer.testing_curves import (
    memory_run_at,
    memory_run_of,
    queued_of,
    queued_spec,
    series_run,
    series_run_of,
    spec_of_action,
    teach_both,
)
from js_placer.testing_profile import bk, sizes_with
from js_placer.testing_sizes import GIB, exited, ran_for


# The history key of the compile `test` of the target `target`.
def _action_key(target: String, test: String) -> String:
    return String("komira//src/", target, ":", target, " mojo_compile cov/tests/", test, "/", test)


# The farm time every curve is read at.
def _now() -> FarmTime:
    return at(5_000_000)


# A history in mode `curves` over one host of 88 cores and 256 GiB.
def _sizes_in(curves: Curves) -> JobSizes:
    var sizes = sizes_with(curves)
    var caps = List[Capacity]()
    caps.append(Capacity.new(88_000, 256 * GIB))
    set_bounds(sizes, bounds_of(caps))
    return sizes^


def _u16s(value: UInt16, n: Int) -> List[UInt16]:
    """`n` points of `value`."""
    var out = List[UInt16]()
    for _ in range(n):
        out.append(value)
    return out^


def _u32s(value: UInt32, n: Int) -> List[UInt32]:
    """`n` points of `value`."""
    var out = List[UInt32]()
    for _ in range(n):
        out.append(value)
    return out^


def _u64s(value: UInt64, n: Int) -> List[UInt64]:
    """`n` copies of `value`."""
    var out = List[UInt64]()
    for _ in range(n):
        out.append(value)
    return out^


def _v16(*values: UInt16) -> List[UInt16]:
    """The points `values` as a list."""
    var out = List[UInt16]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _v64(*values: UInt64) -> List[UInt64]:
    """The values `values` as a list."""
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _vmodes(*values: KindCurves) -> List[KindCurves]:
    """The kind-curve modes `values` as a list."""
    var out = List[KindCurves]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _cat16(a: List[UInt16], b: List[UInt16]) -> List[UInt16]:
    var out = a.copy()
    out.extend(b.copy())
    return out^


def _cat32(a: List[UInt32], b: List[UInt32]) -> List[UInt32]:
    var out = a.copy()
    out.extend(b.copy())
    return out^


# What the class `keys` name says of its `resource` at `age_ms`, with a cache of its own.
def _read(sizes: JobSizes, keys: MeanKeys, resource: Resource, age_ms: UInt64) raises -> Ahead:
    var cache = CurveCache()
    var answer = ahead_of(sizes, keys, resource, age_ms, _now(), cache)
    assert_true(Bool(answer), "bounds are known")
    return answer.value().copy()


# What the class of a queued job of `class_` says of its `resource` at `age_ms`.
def _ahead(
    sizes: JobSizes, mut tables: Tables, class_: String, resource: Resource, age_ms: UInt64
) raises -> Ahead:
    var of = String("mem")
    if resource == Resource.Cpu:
        of = String("cpu")
    var job = queued_of(tables, String("q-", class_, "-", of, "-", age_ms), class_)
    return _read(sizes, mean_keys_of(job), resource, age_ms)

def _tail_to(whole: List[UInt64], n: Int) -> List[UInt64]:
    """The first `n` elements of `whole`."""
    var out = List[UInt64]()
    for i in range(n):
        out.append(whole[i])
    return out^

# A CPU series of 75 points of 16 s (a run of 1,200 s, 20 minutes) at a quarter core but for
# two cores in the point of its 897th second to its 912th (the 57th), minute 15.
def _twenty_minutes() -> List[UInt16]:
    var points = _u16s(4, 75)
    points[56] = 32
    return points^


# Asserts that a class whose runs last 20 minutes has a period of 16 s (128 points of 16 s cover
# 2,048 s; 8 s would cover 1,024 s) and its burst at minute 15 where it happens: a new job's term
# is 75 points of 16 s, a quarter core (250 millicores) but for two cores (2,000) at the 57th;
# a job 14 minutes old (840 s, 8 s into its 53rd point) is 23 points, its burst the fifth, so its
# term is 2,000 at 56 s from now and 250 a millisecond before. Catches a curve of 2 s slots, which
# holds nothing of a burst at minute 15, and a job's term read from its start instead of its age.
def test_a_class_of_twenty_minute_runs_has_its_burst_at_minute_15_in_a_16_second_period() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    for n in range(3):
        var job = series_run(tables, String("long-", n), "long", _twenty_minutes(), 16)
        assert_true(observe(sizes, job, bk()))
    var new = _ahead(sizes, tables, "long", Resource.Cpu, 0)
    assert_true(Bool(new.curve), "a class with runs has a curve")
    var curve = new.curve.value().copy()
    var expected = _u64s(250, 75)
    expected[56] = 2_000
    assert_equal(curve.period_ms(), 16_000)
    assert_true(curve.values() == expected)
    assert_true(new.has_run)
    var old = _ahead(sizes, tables, "long", Resource.Cpu, 840_000)
    assert_true(Bool(old.curve), "a job inside its runs")
    var older = old.curve.value().copy()
    assert_equal(older.period_ms(), 16_000)
    assert_equal(older.into_first_ms(), 8_000)
    assert_equal(len(older.values()), 23)
    assert_equal(older.value_at(55_999), 250)
    assert_equal(older.value_at(56_000), 2_000)


# Asserts that a class whose runs last 3 s has a period of 1 s and three points, not a 2 s slot
# that smears them: a run of a core, two cores and a core in its three seconds is the term
# 1,000, 2,000, 1,000 of a new job, and a job 1.5 s old is 1.5 s into its second point, whose
# term is 2,000 for the next 500 ms. Catches a curve held to 2 s slots.
def test_a_class_of_three_second_runs_has_three_points_of_a_second() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var job = series_run(tables, "short-0", "short", _v16(16, 32, 16), 1)
    assert_true(observe(sizes, job, bk()))
    var new = _ahead(sizes, tables, "short", Resource.Cpu, 0).curve.value().copy()
    assert_equal(new.period_ms(), 1_000)
    assert_true(new.values() == _v64(1_000, 2_000, 1_000))
    var old = _ahead(sizes, tables, "short", Resource.Cpu, 1_500).curve.value().copy()
    assert_equal(old.into_first_ms(), 500)
    assert_true(old.values() == _v64(2_000, 1_000))
    assert_equal(old.value_at(499), 2_000)
    assert_equal(old.value_at(500), 1_000)


# Asserts a class's memory is read in bytes, at the period its runs give: runs of 20 s of 1 GiB
# at a point a second are twenty points of 1 GiB (1,073,741,824 bytes) and a job of 5 s is 15 of
# them. Catches a memory term in MiB.
def test_a_class_with_memory_runs_gives_its_term_in_bytes() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    teach_both(sizes, tables, "both", 3, 16, 1024, 20)
    var new = _ahead(sizes, tables, "both", Resource.Memory, 0).curve.value().copy()
    assert_equal(new.period_ms(), 1_000)
    assert_true(new.values() == _u64s(GIB, 20))
    var old = _ahead(sizes, tables, "both", Resource.Memory, 5_000).curve.value().copy()
    assert_true(old.values() == _u64s(GIB, 15))


# Asserts what a class that has kept no run is charged: its flat figure (for CPU, 62 s and nothing
# after; a memory figure is held by the host's memory sum for as long as the job runs, not by
# `Ahead.term`). A class never seen is charged the cold figures of the server (two cores, 4
# GiB), its term `FLAT_TERM_MS` long; a class with runs but a job older than every one of them
# has the median of its runs' mean CPU as sampled (999 millicores: the CPU time over the wall time
# the job records hold) and of their memory samples (1 GiB) the same way, and a job as old as its
# longest run has an empty term, not a flat one. Catches a flat term that is not the history's,
# one that lasts past the fade, and a job that has outlived its runs read as ended.
def test_a_class_with_no_curve_is_charged_its_flat_figure_for_62_seconds() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var cold = _ahead(sizes, tables, "never", Resource.Cpu, 0)
    assert_false(Bool(cold.curve))
    assert_false(cold.has_run)
    assert_equal(cold.flat, 2_000)
    assert_true(cold.term() == JobCurve.held(2_000, FLAT_TERM_MS))
    cold = _ahead(sizes, tables, "never", Resource.Memory, 0)
    assert_false(Bool(cold.curve))
    assert_false(cold.has_run)
    assert_equal(cold.flat, 4 * GIB)
    teach_both(sizes, tables, "both", 3, 16, 1024, 20)
    var past = _ahead(sizes, tables, "both", Resource.Cpu, 30_000)
    assert_false(Bool(past.curve))
    assert_true(past.has_run)
    assert_equal(past.flat, 999)
    var term = past.term()
    assert_equal(term.period_ms(), 62_000)
    assert_true(term.values() == _v64(999))
    past = _ahead(sizes, tables, "both", Resource.Memory, 30_000)
    assert_false(Bool(past.curve))
    assert_true(past.has_run)
    assert_equal(past.flat, GIB)
    var ended = _ahead(sizes, tables, "both", Resource.Cpu, 20_000)
    assert_true(Bool(ended.curve) and ended.curve.value().is_empty())
    assert_true(ended.term().is_empty())


# Asserts that nothing is read while no host's bounds are known (a job's flat figure is held to
# the hosts'). Catches an answer from a history that has no host to hold its figures to.
def test_nothing_is_read_while_no_host_is_known() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.On)
    var keys = mean_keys_of(queued_of(tables, "q", "never"))
    var cache = CurveCache()
    assert_false(Bool(ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache)))


# Asserts that a history that keeps no profiles (curves off) reads every job flat: a class that
# ran has no curve and is charged what its summaries learned (999 millicores of CPU). Catches a curve read
# from profiles a history does not keep.
def test_a_history_that_keeps_no_profiles_reads_every_job_flat() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.Off)
    var job = series_run(tables, "c-0", "c", _u16s(16, 10), 2)
    assert_true(observe(sizes, job, bk()))
    var cpu = _ahead(sizes, tables, "c", Resource.Cpu, 0)
    assert_false(Bool(cpu.curve))
    assert_false(cpu.has_run)
    assert_equal(cpu.flat, 999)
    var memory = _ahead(sizes, tables, "c", Resource.Memory, 0)
    assert_false(Bool(memory.curve))
    assert_false(memory.has_run)


# Asserts that a curve is read once for a cache and again after it is cleared: a class's curve
# is held in the cache, so a run learned since is not seen by it, and is by the next walk's.
# Catches a cache that never forgets.
def test_a_cleared_cache_reads_the_runs_learned_since() raises:
    var tables = Tables()
    var sizes = _sizes_in(Curves.On)
    var job = series_run(tables, "c-0", "c", _u16s(16, 10), 2)
    assert_true(observe(sizes, job, bk()))
    var keys = mean_keys_of(queued_of(tables, "q", "c"))
    var cache = CurveCache()
    var first = ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache).value().copy()
    assert_true(first.curve.value().values() == _u64s(1_000, 10))
    var second_job = series_run(tables, "c-1", "c", _u16s(32, 10), 2)
    assert_true(observe(sizes, second_job, bk()))
    var held = ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache).value().copy()
    assert_true(held.curve.value().values() == _u64s(1_000, 10))
    cache.clear()
    var read = ahead_of(sizes, keys, Resource.Cpu, 0, _now(), cache).value().copy()
    var curve = read.curve.value().copy()
    # The two runs weigh as the class weighs them at the farm time, the newer one more.
    var class_ = sizes.profiles.value().get(keys.own).value().copy()
    var spans = TailSpans()
    var weighed = ClassCurve.of(class_.cpu, class_.cpu_curves, spans, 5_000_000)
    assert_true(Bool(weighed))
    assert_true(Optional[JobCurve](curve.copy()) == weighed.value().at(0))
    var values = curve.values()
    assert_equal(len(values), 10)
    for i in range(len(values)):
        assert_true(UInt64(1_001) <= values[i] and values[i] <= 1_999, String(values[i]))


# Asserts the stand-ins of a class that has kept no run: its target class's curve for CPU and
# memory in every kind mode, and, for CPU, its kind's only when its target has no curve and the
# kind mode is on. The kind `lib.kind` has a run of `lib`'s compile `old` (10 s at a core, and
# 1 GiB) and one of `big`'s (10 s at 16 cores). A new compile of `lib` is read by its target, the
# `old` run: five points of 1,000 millicores, and ten of 1 GiB, under `on`, `shadow` and `off`,
# and it has no kind curve to record, its kind not being the one it is read by. A new compile of
# a target that has never run is read by the kind under `on`, the mean of the two runs, between
# a core and 16 (and has that kind curve to record), has no curve under `shadow` (but records
# the kind curve) and nothing under `off`. Catches a new action's CPU read from its kind while
# its target class has runs, a target read only under one kind mode, a kind curve recorded for a
# job its target reads, and a stand-in read when the mode does not book by it.
def test_a_class_with_no_run_is_read_by_its_target_and_by_its_kind_only_when_its_target_has_none() raises:
    var modes = _vmodes(KindCurves.On, KindCurves.Shadow, KindCurves.Off)
    for m in range(len(modes)):
        var kinds = modes[m]
        var why = kinds.as_str()
        var tables = Tables()
        var sizes = _sizes_in(Curves.On).with_kind_curves(kinds)
        var spec = spec_of_action(_action_key("lib", "old"), "lib.target", "lib.kind")
        var cpu_run = series_run_of(tables, "old-cpu", spec.copy(), _u16s(16, 5), 2)
        assert_true(observe(sizes, cpu_run, bk()))
        var memory_run = memory_run_of(tables, "old-mem", spec^, 1, _u32s(1024, 10))
        assert_true(observe(sizes, memory_run, bk()))
        var big = spec_of_action(_action_key("big", "old"), "big.target", "lib.kind")
        var big_run = series_run_of(tables, "big-cpu", big^, _u16s(256, 5), 2)
        assert_true(observe(sizes, big_run, bk()))
        var fresh = spec_of_action(_action_key("lib", "fresh"), "lib.target", "lib.kind")
        var keys = mean_keys_of(queued_spec(tables, "fresh", fresh^))
        var cpu = _read(sizes, keys, Resource.Cpu, 0)
        assert_true(cpu.has_run, why)
        assert_true(Bool(cpu.curve), why)
        assert_true(cpu.curve.value().values() == _u64s(1_000, 5), why)
        var cache = CurveCache()
        assert_false(Bool(kind_curve_of(sizes, keys, _now(), cache)), why)
        var memory = _read(sizes, keys, Resource.Memory, 0)
        assert_true(Bool(memory.curve), why)
        assert_true(memory.curve.value().values() == _u64s(GIB, 10), why)
        var stranger = spec_of_action(_action_key("new", "first"), "new.target", "lib.kind")
        keys = mean_keys_of(queued_spec(tables, "stranger", stranger^))
        cpu = _read(sizes, keys, Resource.Cpu, 0)
        var booked_values = Optional[List[UInt64]]()
        if cpu.curve:
            booked_values = Optional[List[UInt64]](cpu.curve.value().values())
        var cache2 = CurveCache()
        var recorded_curve = kind_curve_of(sizes, keys, _now(), cache2)
        var recorded = Optional[List[UInt64]]()
        if recorded_curve:
            recorded = Optional[List[UInt64]](recorded_curve.value().values())
        if kinds == KindCurves.On:
            assert_true(cpu.has_run)
            assert_true(Bool(booked_values), "the kind books it")
            var mixed = booked_values.value().copy()
            assert_equal(len(mixed), 5)
            for i in range(len(mixed)):
                assert_true(UInt64(1_001) <= mixed[i] and mixed[i] < UInt64(16_000), String(mixed[i]))
            assert_true(Bool(recorded) and recorded.value() == mixed)
        elif kinds == KindCurves.Shadow:
            assert_false(cpu.has_run)
            assert_false(Bool(booked_values))
            assert_true(Bool(recorded) and len(recorded.value()) == 5)
        else:
            assert_false(cpu.has_run)
            assert_false(Bool(booked_values))
            assert_false(Bool(recorded))


def main() raises:
    test_a_class_of_twenty_minute_runs_has_its_burst_at_minute_15_in_a_16_second_period()
    test_a_class_of_three_second_runs_has_three_points_of_a_second()
    test_a_class_with_memory_runs_gives_its_term_in_bytes()
    test_a_class_with_no_curve_is_charged_its_flat_figure_for_62_seconds()
    test_nothing_is_read_while_no_host_is_known()
    test_a_history_that_keeps_no_profiles_reads_every_job_flat()
    test_a_cleared_cache_reads_the_runs_learned_since()
    test_a_class_with_no_run_is_read_by_its_target_and_by_its_kind_only_when_its_target_has_none()
    print("test_sizes_profile_ahead: PASS")
