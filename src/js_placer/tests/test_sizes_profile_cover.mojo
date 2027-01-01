# =============================================================================
# test_sizes_profile_cover.mojo: the edges of the profile's reading that the
# other profile tests leave: the memory basis of a class with a curve, a CPU
# unit past what a `u64` holds, the empty cache, a job read past its target's
# runs, a flat CPU under a held teaching and a cold CPU of an operating system,
# a point held at the largest `u32`, and the jobs whose squeeze is none.
# Covers js_placer/sizes_profile_on.mojo, sizes_profile_part.mojo,
# sizes_profile_ahead.mojo, sizes_profile_ahead_on.mojo and
# sizes_profile_demand.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched.ordered import OrderedMap
from js_sizing import Bounds, Day, GIB
from js_types import MemoryBasis

from js_placer import (
    ColdCpuOn,
    Curves,
    JobSizes,
    KindCurves,
    key_of,
    observe,
    set_bounds,
)
from js_placer.sizes_mean import mean_keys_of
from js_placer.sizes_profile_ahead import CurveCache, Resource
from js_placer.sizes_profile_ahead_on import ahead_of, flat_cpu_of
from js_placer.sizes_profile_demand import MOST_PERMILLE, Squeeze, Squeezes, Window
from js_placer.sizes_profile_on import memory_basis
from js_placer.sizes_profile_part import millicores
from js_placer.sizes_profile_read import Read
from js_placer.sizes_teach import Held
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import (
    memory_run_of,
    queued_spec,
    spec_of_action,
    teach_memory,
)
from js_placer.testing_profile import bk, sizes_with
from js_placer.testing_sizes import bounds, exited, of_class, needs, queued, ran
from js_types.sched.usage import NodeLoad


def _u32s(value: UInt32, n: Int) -> List[UInt32]:
    var out = List[UInt32]()
    for _ in range(n):
        out.append(value)
    return out^


def _gib(count: UInt64, n: Int) -> List[UInt64]:
    """`n` figures of `count` GiB, in bytes."""
    var out = List[UInt64]()
    for _ in range(n):
        out.append(count * UInt64(GIB))
    return out^


# Asserts that a class with a memory curve is predicted by it, in MiB per slot rounded up: 24
# runs of 20 s that held 2 GiB, for a job whose flat booking is 4 GiB, give 2,586 MiB (the 2 GiB
# and a fifth of it and 128 MiB, held to the flat booking) for the ten two-second slots the runs
# reached and the flat 4,096 MiB for the 55 after them. Catches a prediction in bytes, one
# rounded down, and a slot no run reached read as 0 instead of the flat booking.
def test_a_class_with_a_memory_curve_is_predicted_by_it_in_mib_per_slot() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.Shadow)
    set_bounds(sizes, Optional[Bounds](bounds()))
    teach_memory(sizes, tables, "short", 24, _u32s(2048, 20))
    var key = key_of(queued("probe", of_class("short", needs(0, 0))))
    var basis = memory_basis(sizes, key, 4 * GIB, at(0))
    assert_true(basis.is_curve(), "a class with a curve")
    var slots = basis.curve.as_slice()
    assert_equal(len(slots), 65)
    for slot in range(65):
        if slot < 10:
            assert_equal(slots[slot], UInt64(2586), String("slot ", slot))
        else:
            assert_equal(slots[slot], UInt64(4096), String("slot ", slot))


# Asserts that a CPU value in sixteenths of a core is a figure in millicores, and one too large
# for a `u64` of them is held at a sixteenth of the largest `u64`: 1,600 sixteenths are 100,000
# millicores, the largest `u64` of them is the largest `u64` over 16. Catches an overflow that
# wraps, which would learn a huge series as a tiny one.
def test_a_cpu_value_too_large_for_millicores_is_held() raises:
    assert_equal(millicores(1_600), UInt64(100_000))
    assert_equal(millicores(UInt64.MAX), UInt64.MAX // 16)


# Asserts that a cache holds nothing for a class it was never given a curve of: its `has_curve`
# and its `read_at` of a class and resource answer none, and `holds` says so too. Catches a lookup that raises or
# answers a curve for a key never put.
def test_an_empty_cache_has_no_curve_of_a_class() raises:
    var cache = CurveCache()
    var key = key_of(queued("probe", of_class("none", needs(0, 0))))
    assert_false(cache.holds(key, Resource.Cpu))
    assert_false(cache.has_curve(key, Resource.Cpu))
    assert_false(cache.has_curve(key, Resource.Memory))
    assert_false(Bool(cache.read_at(key, Resource.Cpu, 0, False)))
    assert_false(Bool(cache.read_at(key, Resource.Memory, 0, True)))


# Asserts that a job of a new action whose target class's runs it has outlived is read by its
# kind from there: the action `near` of the target `u` ran 20 s at 2 GiB and `far` of another
# target 30 s at 3 GiB (every action of one kind), and a new action of `u` 25 s old is charged
# the kind's 3 GiB for its last 5 s, not nothing and not the target's 2 GiB. Catches a target
# class that has ended read as the job's curve, and a kind never reached.
def test_a_new_action_past_its_target_class_s_runs_is_read_by_its_kind() raises:
    var tables = Tables()
    var sizes = sizes_with(Curves.On).with_kind_curves(KindCurves.On)
    set_bounds(sizes, Optional[Bounds](bounds()))
    var names: List[String] = ["near", "far"]
    var targets: List[String] = ["u", "v"]
    var secs: List[Int] = [20, 30]
    var mibs: List[UInt32] = [2_048, 3_072]
    for i in range(2):
        var spec = spec_of_action(names[i], targets[i], "kind")
        var run = memory_run_of(tables, names[i], spec^, 1, _u32s(mibs[i], secs[i]))
        assert_true(observe(sizes, run, bk()), names[i])
    var spec = spec_of_action("fresh", "u", "kind")
    var job = queued_spec(tables, "fresh-job", spec^)
    var cache = CurveCache()
    var answer = ahead_of(sizes, mean_keys_of(job), Resource.Memory, 25_000, at(5_000_000), cache)
    assert_true(Bool(answer), "bounds are known")
    var read = answer.value().copy()
    assert_true(read.has_run, "a class of the job's chain has run")
    assert_true(Bool(read.curve), "the kind has points at 25 s")
    assert_true(read.curve.value().values() == _gib(3, 5))


# Asserts the flat CPU of a job under a teaching that holds the history, with no sample: a job
# that names no operating system or names `linux` is charged the server's cold CPU, two cores,
# and one that names `macos` the cold CPU the server sets for it, one core. Catches a held
# history that hides the cold size, and an operating system's cold CPU that is not read.
def test_the_flat_cpu_under_a_held_teaching_is_the_cold_cpu_of_the_job_s_os() raises:
    var entries = OrderedMap[String, UInt64]()
    entries.insert("macos", 1000)
    var sizes = sizes_with(Curves.On).with_cold_cpu_on(ColdCpuOn.new(entries^))
    sizes.held = Optional[Held](Held.empty())
    var names: List[Optional[String]] = [
        Optional[String](), Optional[String]("linux"), Optional[String]("macos")
    ]
    var want: List[UInt64] = [2000, 2000, 1000]
    for i in range(3):
        var spec = of_class("cold", needs(0, 0))
        spec.constraints.os = names[i].copy()
        var keys = mean_keys_of(queued(String("cold-", i), spec^))
        assert_equal(flat_cpu_of(sizes, keys, Day(0), bounds()), want[i], String(i))


# Asserts that a point learned from a series stays within the largest `u32`: a run of one point of
# the largest `u32` on a host of unknown size (cores held at the largest `u64`) that was
# squeezed by 2 is learned as that point, not as the larger figure its work makes. Catches a
# point that wraps past the largest `u32`.
def test_a_point_over_the_largest_u32_is_held_at_it() raises:
    var windows = List[Window]()
    windows.append(Window(from_ms=0, to_ms=64_000, permille=UInt64(MOST_PERMILLE)))
    var sq = Squeeze(start_ms=0, cores=UInt64.MAX, windows=windows^)
    var rd = Read(
        granularity_secs=1, points=_u32s(UInt32.MAX, 1), run_usec=1_000_000, partial=False
    )
    var learned = sq.demand(rd)
    assert_true(Bool(learned), "squeezed")
    assert_true(learned.value().points == _u32s(UInt32.MAX, 1))
    assert_equal(learned.value().run_usec, UInt64(500_000))


# Asserts that a job whose squeeze cannot be read has none: a job with no host, a job on a host
# this server heard that has no result, and one whose result has no CPU series each answer none.
# Catches a squeeze made of a job whose run is not known.
def test_a_job_with_no_host_no_result_or_no_cpu_series_has_no_squeeze() raises:
    var squeezes = Squeezes()
    squeezes.heard(host("a"), NodeLoad.default(), 88_000, at(10_000))
    var no_host = queued("no-host", of_class("squeezed", needs(0, 0)))
    assert_false(Bool(squeezes.of(no_host)), "no host")
    var no_result = queued("no-result", of_class("squeezed", needs(0, 0)))
    no_result.host = Optional(host("a"))
    assert_false(Bool(squeezes.of(no_result)), "no result")
    var tables = Tables()
    var ended = ran(
        tables,
        "no-series",
        Optional[String](),
        of_class("squeezed", needs(0, 0)),
        bk(),
        exited(0, GIB, 10_000_000_000),
    )
    ended.host = Optional(host("a"))
    assert_true(Bool(ended.result), "the run has a result")
    assert_false(Bool(ended.result.value().cpu_series), "and no CPU series")
    assert_false(Bool(squeezes.of(ended)), "no CPU series")


def main() raises:
    test_a_class_with_a_memory_curve_is_predicted_by_it_in_mib_per_slot()
    test_a_cpu_value_too_large_for_millicores_is_held()
    test_an_empty_cache_has_no_curve_of_a_class()
    test_a_new_action_past_its_target_class_s_runs_is_read_by_its_kind()
    test_the_flat_cpu_under_a_held_teaching_is_the_cold_cpu_of_the_job_s_os()
    test_a_point_over_the_largest_u32_is_held_at_it()
    test_a_job_with_no_host_no_result_or_no_cpu_series_has_no_squeeze()
    print("test_sizes_profile_cover: PASS")
