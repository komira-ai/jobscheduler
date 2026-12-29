# =============================================================================
# test_sizes_profile_curves.mojo: the series a class keeps beside its profiles
# (`ClassProfile`'s `cpu_curves` and `memory_curves`): learned with each run the
# profile learns, as the profile learns it, and counted in the class's bytes.
# The job tables on the in-memory fake, every clock the test's.
#
# Ported from crates/js-sched-placer/src/sizes_profile_curves_tests.rs
# All seven tests of that file are here.
#
# Differences from the Rust code:
#   - The tuple arguments of the rig helpers (`teach_both`, `series_run`,
#     `memory_run_at`) are flattened in order.
#   - `Profiles::settle_curves` is the free function `settle_curves`, a `Settled`
#     holds sorted lists of keys, and `ClassProfile::stored_curves` is the free
#     function `stored_curves`.
#   - The `tweak` closure of `run_with` is `run_output` changed in place and
#     given to `run_ended`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.sizes_base import key_of, millis
from js_placer.sizes_class import ClassProfile, Curves
from js_placer.sizes_observe_on import freed_run, observe
from js_placer.sizes_profile import Profiles
from js_placer.sizes_profile_bound import class_bytes
from js_placer.sizes_profile_curves import settle_curves, stored_curves
from js_placer.sizes_profile_demand_on import host_read
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run_at, queued_of, series_run, teach_both
from js_placer.testing_profile import (
    bk,
    class_of,
    cpu_series,
    run_ended,
    run_output,
    sizes_with,
)
from js_jobs import JobRecord, Output, ResourceUsage
from js_placer.sizes import JobSizes
from js_sched.ordered import OrderedMap
from js_sizing import ClassCurve, Key, RunCurves, StoredRunCurves, TailSpans
from js_types import CpuSeries, MemorySeries
from js_types.sched.usage import NodeLoad

# The cores of the host of the tests, in millicores.
comptime CORES: UInt64 = 88_000


def _u16s(value: UInt16, count: Int) -> List[UInt16]:
    var out = List[UInt16]()
    for _ in range(count):
        out.append(value)
    return out^


def _u32s(value: UInt32, count: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(count):
        out.append(value)
    return out^


def _u64s(value: UInt64, count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _assert_values(got: List[UInt64], want: List[UInt64]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def _assert_keys(got: List[Key], want: List[Key]) raises:
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_true(got[i] == want[i])


# Asserts the curve of `class_`'s CPU runs at age 0, as the host sum reads it: its period in
# seconds and its points in millicores.
def _assert_cpu_curve(class_: ClassProfile, period_secs: UInt16, want: List[UInt64]) raises:
    var spans = TailSpans()
    var curve = ClassCurve.of(class_.cpu, class_.cpu_curves, spans, 0)
    assert_true(Bool(curve), "a kept run")
    assert_equal(curve.value().period_secs(), period_secs)
    var at_zero = curve.value().at(0)
    assert_true(Bool(at_zero))
    _assert_values(at_zero.value().values(), want)


def _assert_memory_curve(class_: ClassProfile, period_secs: UInt16, want: List[UInt64]) raises:
    var curve = ClassCurve.of(class_.memory, class_.memory_curves, class_.memory_spans, 0)
    assert_true(Bool(curve))
    assert_equal(curve.value().period_secs(), period_secs)
    var at_zero = curve.value().at(0)
    assert_true(Bool(at_zero))
    _assert_values(at_zero.value().values(), want)


def _load(seq: UInt64, mono_usec: UInt64, cpu_usage_usec: UInt64, waited: UInt64) -> NodeLoad:
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = mono_usec
    load.cpu_usage_usec = cpu_usage_usec
    load.cpu_pressure_some_total_usec = waited
    return load^


def _bare_curves(mut class_: ClassProfile):
    class_.cpu_curves = RunCurves()
    class_.memory_curves = RunCurves()


# Asserts that a class keeps the series of each run its profiles learn, for both resources, in
# step with them: three runs of 20 s that used a core and 1 GiB leave three CPU series and three
# memory series beside three runs of each profile, and the class's curves read them as the agent
# sent them: CPU in two-second points (the agent's granularity) of 1000 millicores, ten of them,
# and memory in one-second points of 1 GiB, twenty. Catches a class that keeps no series, one
# that keeps them for one resource only, and a curve read at another period than its runs'.
def test_a_class_keeps_the_series_of_each_run_its_profiles_learn() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    teach_both(sizes, tables, "both", 3, 16, 1024, 20)
    var class_ = class_of(sizes, queued_of(tables, "next", "both"))
    assert_equal(class_.cpu.runs(), 3)
    assert_equal(class_.cpu_curves.len(), 3)
    assert_equal(class_.memory.runs(), 3)
    assert_equal(class_.memory_curves.len(), 3)
    _assert_cpu_curve(class_, 2, _u64s(1_000, 10))
    _assert_memory_curve(class_, 1, _u64s(1 << 30, 20))


def _contended(mut output: Output):
    var usage = output.usage.value().copy()
    usage.cpu_pressure_some_ns = Optional[UInt64](5_000_000_000)
    output.usage = Optional[ResourceUsage](usage^)


def _cpu_run(
    mut tables: Tables, id: String, points: List[UInt16], contended: Bool
) raises -> JobRecord:
    var output = run_output(0, Optional[CpuSeries](cpu_series(points, False)), Optional[MemorySeries]())
    if contended:
        _contended(output)
    return run_ended(tables, id, "c", 0, output^)


def _counts(sizes: JobSizes, job: JobRecord, runs: Int, series: Int) raises:
    var class_ = class_of(sizes, job)
    assert_equal(class_.cpu.runs(), runs)
    assert_equal(class_.cpu_curves.len(), series)


# Asserts that a run the CPU profile does not learn leaves no series either, and one it learns
# leaves its own: three steady runs of a core, then a run slowed by contention that used less
# (not learned: a slowed run may only raise its class), then one that used more (learned). The
# class has three, three, then four series, as many as its profile has runs. Catches a series
# kept for a run the profile dropped, which would put a run in the class's curve that its
# profile does not weigh.
def test_a_run_the_profile_does_not_learn_leaves_no_series() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var steady = List[JobRecord]()
    for n in range(3):
        steady.append(_cpu_run(tables, "c" + String(n), _u16s(16, 10), False))
    for i in range(len(steady)):
        freed_run(sizes, steady[i].copy(), bk())
    _counts(sizes, steady[0], 3, 3)
    var slow = _cpu_run(tables, "c3", _u16s(8, 10), True)
    freed_run(sizes, slow^, bk())
    _counts(sizes, steady[0], 3, 3)
    var high = _cpu_run(tables, "c4", _u16s(32, 10), True)
    freed_run(sizes, high^, bk())
    _counts(sizes, steady[0], 4, 4)


# Asserts that a class keeps the series its profile learned, the one of the run as it would
# have run with room for it, when its host squeezed the run: a run of 600 s at 8 cores (128
# sixteenths, 75 points of 8 s) on a host whose readings show 110 cores demanded of its 88 (88
# busy, some task waiting a quarter of the time) is kept as 10 cores for 480 s (60 points of
# 8 s), and the same run on a host the server never heard as it recorded: 75 points of 8 cores.
# Catches a series kept as the host recorded it beside a profile that learned another, and a
# squeeze taken out of the profile alone.
def test_a_run_its_host_squeezed_leaves_the_series_its_profile_learned() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    var squeezed = series_run(tables, "r", "squeezed", _u16s(128, 75), 8)
    var end = millis(squeezed.result.value().timing.ended_at.ns)
    var over_ms: UInt64 = 600_000
    host_read(sizes, host("a"), _load(1, 1_000_000, 0, 1_000), CORES, at(end - over_ms))
    var busy = CORES * over_ms
    var after = _load(2, 1_000_000 + over_ms * 1_000, busy, 1_000 + over_ms * 250)
    host_read(sizes, host("a"), after, CORES, at(end))
    freed_run(sizes, squeezed.copy(), bk())
    var unheard = series_run(tables, "q", "unheard", _u16s(128, 75), 8)
    freed_run(sizes, unheard.copy(), bk())
    _assert_cpu_curve(class_of(sizes, squeezed), 8, _u64s(10_000, 60))
    _assert_cpu_curve(class_of(sizes, unheard), 8, _u64s(8_000, 75))


# Asserts that the bytes a class counts include its series: a class that learned the same runs
# counts more bytes with their series than a class with the series dropped, by the series' own
# buffers (the runs' points by their capacity and the buffers of the runs), and a class's bytes
# are what its two profiles' and series' buffers sum to beside the rest. Catches a bound that
# leaves the series out, which would let the classes hold more than their bound.
def test_a_class_counts_the_bytes_of_its_series() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    teach_both(sizes, tables, "both", 3, 16, 1024, 20)
    var job = queued_of(tables, "next", "both")
    var held = class_of(sizes, job)
    var key = key_of(job)
    var bare = held.copy()
    _bare_curves(bare)
    var series = held.cpu_curves.heap_bytes() + held.memory_curves.heap_bytes()
    assert_true(series >= 3 * (10 + 20) * 4, String(series))
    assert_equal(class_bytes(key, held) - class_bytes(key, bare), series)


# Asserts that a load of the series a server kept completes each class from its profiles, once
# every row is read: a class given the series it kept keeps them; a class given none has its
# series converted from its profiles (its CPU as the agent sent it, its memory as the two-second
# slots its profile keeps: ten points of 1 GiB where the run recorded twenty); a row of a key that
# is no class's is left out and named. Catches a class left with no series, a row given to a class
# it is not of, and a conversion of a class that kept its series.
def test_settling_the_series_completes_each_class_and_names_the_rows_of_none() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    teach_both(sizes, tables, "kept", 3, 16, 1024, 20)
    teach_both(sizes, tables, "bare", 3, 16, 1024, 20)
    var kept_key = key_of(queued_of(tables, "k", "kept"))
    var bare_key = key_of(queued_of(tables, "b", "bare"))
    var held = stored_curves(class_of(sizes, queued_of(tables, "n", "kept")))
    # The profiles as a server loads them: no series kept yet.
    var profiles = sizes.profiles.value().copy()
    var both = List[Key]()
    both.append(kept_key.copy())
    both.append(bare_key.copy())
    for i in range(len(both)):
        var class_ = profiles.classes.take(both[i]).value().copy()
        _bare_curves(class_)
        profiles.classes.put(both[i].copy(), class_^)
    var orphan = key_of(queued_of(tables, "o", "orphan"))
    var rows = OrderedMap[Key, StoredRunCurves]()
    rows.insert(kept_key.copy(), held.copy())
    rows.insert(orphan.copy(), StoredRunCurves())
    var settled = settle_curves(profiles, rows^)
    var want_kept = List[Key]()
    want_kept.append(kept_key.copy())
    _assert_keys(settled.kept, want_kept)
    var want_converted = List[Key]()
    want_converted.append(bare_key.copy())
    _assert_keys(settled.converted, want_converted)
    var want_orphans = List[Key]()
    want_orphans.append(orphan.copy())
    _assert_keys(settled.orphans, want_orphans)
    var kept_class = profiles.get(kept_key).value().copy()
    assert_true(stored_curves(kept_class) == held)
    var bare = profiles.get(bare_key).value().copy()
    _assert_cpu_curve(bare, 2, _u64s(1_000, 10))
    assert_equal(bare.cpu_curves.len(), 3)
    _assert_memory_curve(bare, 2, _u64s(1 << 30, 10))


# Asserts that settling the series skips a class the bound drops while the others are put back:
# two classes that fill their bound, whose first in key order ended later than the second;
# settling gives the first its converted series, which no longer fit the bound, so the second,
# which ended earlier, is dropped before its turn. Catches a settle that fails on a class that is
# no longer held.
def test_settling_the_series_skips_a_class_the_bound_dropped() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    teach_both(sizes, tables, "a", 1, 16, 1024, 20)
    teach_both(sizes, tables, "b", 1, 16, 1024, 20)
    var profiles = sizes.profiles.value().copy()
    var keys = profiles.keys()
    assert_equal(len(keys), 2)
    var ends = List[UInt64]()
    ends.append(2)
    ends.append(1)
    for i in range(len(keys)):
        var class_ = profiles.classes.take(keys[i]).value().copy()
        _bare_curves(class_)
        class_.last_ended_ms = ends[i]
        profiles.classes.put(keys[i].copy(), class_^)
    profiles.classes.set_bound(profiles.classes.byte_count())
    var settled = settle_curves(profiles, OrderedMap[Key, StoredRunCurves]())
    var first = List[Key]()
    first.append(keys[0].copy())
    _assert_keys(settled.converted, first)
    _assert_keys(profiles.keys(), first)


# Teaches `sizes` the runs `from_run` up to `to_run` of the class `tail`, each of 200 s at two
# seconds a point: 1,024 MiB to the 128th second, 2,048 MiB to the 168th, then 4,096 MiB.
def _teach_tail(mut sizes: JobSizes, mut tables: Tables, from_run: Int, to_run: Int) raises:
    var points = _u32s(1_024, 64)
    points.extend(_u32s(2_048, 20))
    points.extend(_u32s(4_096, 16))
    for n in range(from_run, to_run):
        var id = "tail-" + String(n)
        var job = memory_run_at(tables, id, "tail", 2, points)
        assert_true(observe(sizes, job, bk()), id)


# The class `key` of `profiles`.
def _class_of_key(profiles: Profiles, key: Key) raises -> ClassProfile:
    var held = profiles.get(key)
    assert_true(Bool(held), "the class is held")
    return held.value().copy()


# Asserts that a row's series are completed run by run when it holds not the runs the profiles
# keep: a class of three memory runs of 200 s whose row holds the first two (as the agent
# recorded them, to the second) keeps those two, has the third converted (its part after 128 s
# read from the class's spans, not as the agent recorded it) and is named converted, and the
# series settle as they are when the row holds the three; and a row of three runs of a class whose
# profiles keep two has the third dropped, which is named converted too. Catches a run the row
# lacks that is left out of the class, every run of the class converted though the row held two,
# and a run the profiles dropped that stays in its series.
def test_settling_the_series_converts_only_the_runs_a_row_lacks_and_drops_those_the_profiles_lost() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    _teach_tail(sizes, tables, 0, 2)
    var next_job = queued_of(tables, "next", "tail")
    var key = key_of(next_job)
    var two = stored_curves(class_of(sizes, next_job))
    var of_two = sizes.profiles.value().copy()
    _teach_tail(sizes, tables, 2, 3)
    var full = stored_curves(class_of(sizes, next_job))
    assert_equal(two.memory.len(), 2)
    assert_equal(full.memory.len(), 3)
    var bare = sizes.profiles.value().copy()
    var bare_settled = settle_curves(bare, OrderedMap[Key, StoredRunCurves]())
    assert_equal(len(bare_settled.converted), 1)
    var all_converted = stored_curves(_class_of_key(bare, key))
    var profiles = sizes.profiles.value().copy()
    var rows = OrderedMap[Key, StoredRunCurves]()
    rows.insert(key.copy(), two.copy())
    var settled = settle_curves(profiles, rows^)
    var only = List[Key]()
    only.append(key.copy())
    _assert_keys(settled.kept, only)
    _assert_keys(settled.converted, only)
    var completed = stored_curves(_class_of_key(profiles, key))
    assert_equal(completed.memory.len(), 3)
    assert_false(completed.memory == full.memory, "the third is converted")
    assert_false(completed.memory == all_converted.memory, "the first two are kept")
    var rows_again = OrderedMap[Key, StoredRunCurves]()
    rows_again.insert(key.copy(), completed.copy())
    var again = settle_curves(profiles, rows_again^)
    assert_equal(len(again.kept), 1)
    assert_equal(len(again.converted), 0)
    var fewer = of_two.copy()
    var rows_of_three = OrderedMap[Key, StoredRunCurves]()
    rows_of_three.insert(key.copy(), full.copy())
    var fewer_settled = settle_curves(fewer, rows_of_three^)
    _assert_keys(fewer_settled.converted, only)
    var first_two = stored_curves(_class_of_key(of_two, key))
    assert_true(stored_curves(_class_of_key(fewer, key)) == first_two)


def main() raises:
    test_a_class_keeps_the_series_of_each_run_its_profiles_learn()
    test_a_run_the_profile_does_not_learn_leaves_no_series()
    test_a_run_its_host_squeezed_leaves_the_series_its_profile_learned()
    test_a_class_counts_the_bytes_of_its_series()
    test_settling_the_series_completes_each_class_and_names_the_rows_of_none()
    test_settling_the_series_skips_a_class_the_bound_dropped()
    test_settling_the_series_converts_only_the_runs_a_row_lacks_and_drops_those_the_profiles_lost()
    print("test_sizes_profile_curves: PASS")
