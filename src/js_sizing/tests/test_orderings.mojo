# =============================================================================
# test_orderings.mojo: every ordering and equality operator of the small value
# types of the package answers both ways: a smaller, an equal and a larger
# value against each of `<`, `<=`, `>`, `>=`, `==` and `!=`, and two values that
# differ in any one field are unequal. Also the text each variant type writes
# (the Rust `Debug` name) and the variants built at run time from their number.
#
# Tests of the Mojo port with no Rust test of their own: Rust derives `Eq`,
# `Ord` and `Debug` for these types, and the sorted tables and the stored forms
# the Rust tests round-trip rely on them. Catches an operator that answers one
# way for every pair (an `<=` that is `<`, a `>=` that is `>`), an `!=` that
# ignores a field, and a variant that writes another variant's name.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    Basis,
    Bounds,
    Cfg,
    Checks,
    Clamp,
    Combine,
    CpuCounts,
    CpuSample,
    CPU_UNIT,
    Day,
    Discard,
    Estimate,
    Fallback,
    HeldOut,
    HeldOutWindow,
    Hint,
    Instance,
    Key,
    KillFloor,
    Level,
    MEMORY_UNIT,
    MemoryChecks,
    Outcome,
    PlatformClass,
    PointSpan,
    Profile,
    Run,
    RunSeries,
    SeriesWindow,
    Shape,
    SlotSpan,
    StoredClass,
    StoredMemoryChecks,
    StoredTailSpans,
    TailSpans,
    Window,
)
from js_sizing.host_sum import _Ruled, _TotalStep
from js_sizing.store import Stamp, _InstanceStamp
from js_sizing._tree import GrowMap


def _order[T: Comparable & Copyable](small: T, same: T, same_too: T, large: T) raises:
    """`small` is before `large`, `same` and `same_too` tie, under every
    operator."""
    assert_true(small < large)
    assert_true(small <= large)
    assert_false(small > large)
    assert_false(small >= large)
    assert_true(small != large)
    assert_false(small == large)
    assert_false(large < small)
    assert_false(large <= small)
    assert_true(large > small)
    assert_true(large >= small)
    assert_true(large != small)
    assert_false(large == small)
    assert_false(same < same_too)
    assert_true(same <= same_too)
    assert_false(same > same_too)
    assert_true(same >= same_too)
    assert_false(same != same_too)
    assert_true(same == same_too)


def _equal[T: Equatable & Copyable](a: T, same: T, other: T) raises:
    """`a` equals `same` and differs from `other`, under `==` and `!=`."""
    assert_true(a == same)
    assert_false(a != same)
    assert_true(a != other)
    assert_false(a == other)


def _key(
    instance: String,
    platform: String,
    basis: Basis,
    shape: UInt64,
    cfg: Optional[Cfg],
) -> Key:
    return Key(Instance(instance), PlatformClass(platform), basis, Shape(shape), cfg)


def test_an_instance_sorts_by_its_name() raises:
    _order(Instance("a"), Instance("b"), Instance("b"), Instance("c"))
    _order(Instance("a"), Instance("a"), Instance("a"), Instance("ab"))


def test_a_platform_class_sorts_by_its_name() raises:
    _order(PlatformClass("arm64"), PlatformClass("x86"), PlatformClass("x86"), PlatformClass("z"))


def test_a_basis_sorts_cgroup_before_the_mac_footprint() raises:
    _order(Basis(0), Basis(1), Basis(1), Basis(2))
    assert_true(Basis.Cgroup < Basis.MacFootprint)
    assert_equal(String(Basis(0)), "Cgroup")
    assert_equal(String(Basis(1)), "MacFootprint")


def test_a_shape_a_cfg_and_a_day_sort_by_their_number() raises:
    _order(Shape(1), Shape(2), Shape(2), Shape(3))
    _order(Cfg(1), Cfg(2), Cfg(2), Cfg(3))
    _order(Day(1), Day(2), Day(2), Day(3))
    assert_equal(Day().value, 0)
    assert_equal(Day(7).value, 7)


def test_a_level_is_equal_only_to_the_same_level() raises:
    _equal(Level(0), Level(0), Level(1))
    _equal(Level(1), Level(1), Level(0))
    assert_equal(String(Level(0)), "L1")
    assert_equal(String(Level(1)), "L2")
    assert_true(Level.L1 == Level(0))
    assert_true(Level.L2 == Level(1))


def test_a_key_sorts_by_instance_platform_basis_shape_then_cfg() raises:
    var base = _key("i", "p", Basis.Cgroup, 5, Optional[Cfg](Cfg(7)))
    var same = _key("i", "p", Basis.Cgroup, 5, Optional[Cfg](Cfg(7)))
    _order(_key("a", "z", Basis.MacFootprint, 9, Optional[Cfg](Cfg(9))), _key("b", "a", Basis.Cgroup, 1, Optional[Cfg](Cfg(1))), _key("b", "a", Basis.Cgroup, 1, Optional[Cfg](Cfg(1))), _key("c", "a", Basis.Cgroup, 1, Optional[Cfg](Cfg(1))))
    _order(_key("i", "a", Basis.MacFootprint, 9, Optional[Cfg](Cfg(9))), base.copy(), same.copy(), _key("i", "q", Basis.Cgroup, 1, Optional[Cfg](Cfg(1))))
    _order(_key("i", "p", Basis.Cgroup, 9, Optional[Cfg](Cfg(9))), base.copy(), same.copy(), _key("i", "p", Basis.MacFootprint, 1, Optional[Cfg](Cfg(1))))
    _order(_key("i", "p", Basis.Cgroup, 4, Optional[Cfg](Cfg(9))), base.copy(), same.copy(), _key("i", "p", Basis.Cgroup, 6, Optional[Cfg](Cfg(1))))
    _order(_key("i", "p", Basis.Cgroup, 5, Optional[Cfg](Cfg(6))), base.copy(), same.copy(), _key("i", "p", Basis.Cgroup, 5, Optional[Cfg](Cfg(8))))
    _order(_key("i", "p", Basis.Cgroup, 5, Optional[Cfg]()), base.copy(), same.copy(), _key("i", "p", Basis.Cgroup, 5, Optional[Cfg](Cfg(8))))
    _order(_key("i", "p", Basis.Cgroup, 5, Optional[Cfg]()), _key("i", "p", Basis.Cgroup, 5, Optional[Cfg]()), _key("i", "p", Basis.Cgroup, 5, Optional[Cfg]()), base.copy())


def test_a_stamp_sorts_by_day_then_sequence() raises:
    _order(Stamp(Day(1), 9), Stamp(Day(2), 3), Stamp(Day(2), 3), Stamp(Day(3), 0))
    _order(Stamp(Day(2), 2), Stamp(Day(2), 3), Stamp(Day(2), 3), Stamp(Day(2), 4))


def test_an_instance_stamp_sorts_by_instance_then_stamp() raises:
    var low = _InstanceStamp(Instance("a"), Stamp(Day(9), 9))
    var mid = _InstanceStamp(Instance("b"), Stamp(Day(2), 3))
    var mid_too = _InstanceStamp(Instance("b"), Stamp(Day(2), 3))
    var high = _InstanceStamp(Instance("c"), Stamp(Day(1), 1))
    _order(low^, mid.copy(), mid_too^, high^)
    var older = _InstanceStamp(Instance("b"), Stamp(Day(1), 3))
    var newer = _InstanceStamp(Instance("b"), Stamp(Day(3), 3))
    _order(older^, mid^, _InstanceStamp(Instance("b"), Stamp(Day(2), 3)), newer^)


def test_a_ruled_range_sorts_by_lowest_then_past() raises:
    _order(_Ruled(1, 9), _Ruled(2, 5), _Ruled(2, 5), _Ruled(3, 1))
    _order(_Ruled(2, 4), _Ruled(2, 5), _Ruled(2, 5), _Ruled(2, 6))


def test_a_total_step_is_equal_only_to_the_same_offset_and_total() raises:
    _equal(_TotalStep(1, 2), _TotalStep(1, 2), _TotalStep(1, 3))
    assert_true(_TotalStep(1, 2) != _TotalStep(2, 2))
    assert_false(_TotalStep(1, 2) == _TotalStep(2, 2))


def test_a_grow_map_says_whether_it_holds_a_key() raises:
    var map = GrowMap[UInt64, Bool]()
    assert_false(map.contains(4))
    map.put(4, True)
    assert_true(map.contains(4))
    assert_false(map.contains(5))
    _ = map.take(4)
    assert_false(map.contains(4))


def test_a_check_set_differs_in_each_check() raises:
    var base = Checks(True, True, True, True)
    _equal(base, Checks(True, True, True, True), Checks(False, True, True, True))
    assert_true(base != Checks(True, False, True, True))
    assert_true(base != Checks(True, True, False, True))
    assert_true(base != Checks(True, True, True, False))
    assert_false(base != Checks(True, True, True, True))


def test_a_clamp_is_equal_only_to_the_same_bounds() raises:
    _equal(Clamp(250, 64000), Clamp(250, 64000), Clamp(251, 64000))
    assert_true(Clamp(250, 64000) != Clamp(250, 64001))
    assert_false(Clamp(250, 64000) == Clamp(250, 64001))


def test_a_memory_check_set_differs_in_each_check() raises:
    var base = MemoryChecks(True, True, True, True, True, True)
    _equal(base, MemoryChecks(True, True, True, True, True, True), MemoryChecks(False, True, True, True, True, True))
    assert_true(base != MemoryChecks(True, False, True, True, True, True))
    assert_true(base != MemoryChecks(True, True, False, True, True, True))
    assert_true(base != MemoryChecks(True, True, True, False, True, True))
    assert_true(base != MemoryChecks(True, True, True, True, False, True))
    assert_true(base != MemoryChecks(True, True, True, True, True, False))


def test_a_combine_names_its_variant() raises:
    _equal(Combine(0), Combine(0), Combine(1))
    assert_equal(String(Combine(0)), "Mean")
    assert_equal(String(Combine(1)), "Max")
    assert_true(Combine.Mean == Combine(0))
    assert_true(Combine.Max == Combine(1))


def test_a_point_span_is_equal_only_to_the_same_start_secs_and_value() raises:
    _equal(PointSpan(1, 2, 3), PointSpan(1, 2, 3), PointSpan(9, 2, 3))
    assert_true(PointSpan(1, 2, 3) != PointSpan(1, 9, 3))
    assert_true(PointSpan(1, 2, 3) != PointSpan(1, 2, 9))
    assert_false(PointSpan(1, 2, 3) != PointSpan(1, 2, 3))


def test_a_check_window_is_equal_only_to_the_same_runs_and_errors() raises:
    _equal(Window(1, 2, 3), Window(1, 2, 3), Window(9, 2, 3))
    assert_true(Window(1, 2, 3) != Window(1, 9, 3))
    assert_true(Window(1, 2, 3) != Window(1, 2, 9))
    assert_false(Window(1, 2, 3) != Window(1, 2, 3))


def test_an_outcome_names_its_variant() raises:
    _equal(Outcome(0), Outcome(0), Outcome(1))
    assert_equal(String(Outcome(0)), "Success")
    assert_equal(String(Outcome(1)), "OwnLimitKill")
    assert_equal(String(Outcome(2)), "NodePressureKill")
    assert_equal(String(Outcome(3)), "Failed")
    assert_equal(String(Outcome(4)), "Lost")
    assert_equal(String(Outcome(5)), "Cancelled")
    assert_true(Outcome.Cancelled == Outcome(5))


def _run() -> Run:
    return Run(
        Outcome.Success,
        1000000,
        Optional[UInt64](100),
        200,
        Optional[UInt64](300),
        1,
        2,
        3,
        Optional[UInt32](4),
        Optional[UInt16](5),
        False,
    )


def test_a_run_is_equal_only_to_the_same_fields() raises:
    var base = _run()
    assert_true(base == _run())
    assert_false(base != _run())
    var outcome = _run()
    outcome.outcome = Outcome.Failed
    var wall = _run()
    wall.wall_us += 1
    var peak = _run()
    peak.peak_memory_bytes = Optional[UInt64](101)
    var no_peak = _run()
    no_peak.peak_memory_bytes = None
    var booked = _run()
    booked.booked_memory_bytes += 1
    var raised = _run()
    raised.raised_memory_bytes = Optional[UInt64](301)
    var no_raised = _run()
    no_raised.raised_memory_bytes = None
    var hits = _run()
    hits.limit_hits += 1
    var swap = _run()
    swap.swap_peak_bytes += 1
    var usage = _run()
    usage.cpu_usage_us += 1
    var cpu_peak = _run()
    cpu_peak.cpu_peak_millis = Optional[UInt32](5)
    var no_cpu_peak = _run()
    no_cpu_peak.cpu_peak_millis = None
    var pressure = _run()
    pressure.node_cpu_pressure_permille = Optional[UInt16](6)
    var no_pressure = _run()
    no_pressure.node_cpu_pressure_permille = None
    var held = _run()
    held.cpu_held = True
    assert_true(base != outcome)
    assert_true(base != wall)
    assert_true(base != peak)
    assert_true(base != no_peak)
    assert_true(base != booked)
    assert_true(base != raised)
    assert_true(base != no_raised)
    assert_true(base != hits)
    assert_true(base != swap)
    assert_true(base != usage)
    assert_true(base != cpu_peak)
    assert_true(base != no_cpu_peak)
    assert_true(base != pressure)
    assert_true(base != no_pressure)
    assert_true(base != held)
    assert_false(base == no_peak)
    assert_true(no_peak == no_peak.copy())
    assert_true(no_cpu_peak == no_cpu_peak.copy())
    assert_true(no_pressure == no_pressure.copy())


def test_bounds_are_equal_only_to_the_same_sizes() raises:
    var base = Bounds(1, 2, 3)
    _equal(base, Bounds(1, 2, 3), Bounds(9, 2, 3))
    assert_true(base != Bounds(1, 9, 3))
    assert_true(base != Bounds(1, 2, 9))
    assert_false(base == Bounds(1, 2, 9))
    assert_true(Bounds.default() == Bounds(4 * 1073741824, 64 * 1073741824, 64000))


def test_a_hint_is_equal_only_to_the_same_asks() raises:
    var base = Hint(Optional[UInt64](1), Optional[UInt32](2))
    _equal(base.copy(), Hint(Optional[UInt64](1), Optional[UInt32](2)), Hint(Optional[UInt64](9), Optional[UInt32](2)))
    assert_true(base != Hint(Optional[UInt64](1), Optional[UInt32](9)))
    assert_true(base != Hint(Optional[UInt64](1), None))
    assert_true(base != Hint(None, Optional[UInt32](2)))
    assert_true(Hint() == Hint(None, None))
    assert_false(Hint() != Hint(None, None))


def test_a_discard_names_its_variant() raises:
    _equal(Discard(0), Discard(0), Discard(1))
    assert_equal(String(Discard(0)), "NotASample")
    assert_equal(String(Discard(1)), "Untrusted")
    assert_equal(String(Discard(2)), "OverCap")


def test_a_cpu_sample_names_its_variant_and_says_whether_it_entered() raises:
    _equal(CpuSample(0), CpuSample(0), CpuSample(1))
    assert_equal(String(CpuSample(0)), "Kept")
    assert_equal(String(CpuSample(1)), "Raised")
    assert_equal(String(CpuSample(2)), "Dropped")
    assert_equal(String(CpuSample(3)), "Skipped")
    assert_true(CpuSample(0).entered())
    assert_true(CpuSample(1).entered())
    assert_false(CpuSample(2).entered())
    assert_false(CpuSample(3).entered())


def test_a_fallback_names_its_variant() raises:
    _equal(Fallback(0), Fallback(0), Fallback(1))
    assert_equal(String(Fallback(0)), "Missing")
    assert_equal(String(Fallback(1)), "Stale")
    assert_equal(String(Fallback(2)), "Cold")
    assert_equal(String(Fallback(3)), "Corrupt")
    assert_equal(String(Fallback(4)), "OverCap")


def test_an_estimate_is_equal_only_to_the_same_sizes() raises:
    var base = Estimate(1, 2, Level.L1, 3)
    _equal(base, Estimate(1, 2, Level.L1, 3), Estimate(9, 2, Level.L1, 3))
    assert_true(base != Estimate(1, 9, Level.L1, 3))
    assert_true(base != Estimate(1, 2, Level.L2, 3))
    assert_true(base != Estimate(1, 2, Level.L1, 9))
    assert_false(base == Estimate(1, 2, Level.L1, 9))


def test_cpu_counts_are_equal_only_to_the_same_counts() raises:
    var base = CpuCounts(1, 2, 3)
    _equal(base, CpuCounts(1, 2, 3), CpuCounts(9, 2, 3))
    assert_true(base != CpuCounts(1, 9, 3))
    assert_true(base != CpuCounts(1, 2, 9))
    assert_true(CpuCounts() == CpuCounts(0, 0, 0))
    assert_false(CpuCounts() != CpuCounts(0, 0, 0))


def test_a_kill_floor_is_equal_only_to_the_same_floor_and_flags() raises:
    var base = KillFloor(5, True, False)
    _equal(base, KillFloor(5, True, False), KillFloor(6, True, False))
    assert_true(base != KillFloor(5, False, False))
    assert_true(base != KillFloor(5, True, True))
    assert_false(base == KillFloor(5, True, True))


def test_a_slot_span_is_equal_only_to_the_same_start_and_end() raises:
    var base = SlotSpan(1, Optional[UInt64](2))
    _equal(base, SlotSpan(1, Optional[UInt64](2)), SlotSpan(9, Optional[UInt64](2)))
    assert_true(base != SlotSpan(1, Optional[UInt64](3)))
    assert_true(base != SlotSpan(1, None))
    assert_true(SlotSpan(1, None) != base)
    assert_true(SlotSpan(1, None) == SlotSpan(1, None))
    assert_false(SlotSpan(1, None) != SlotSpan(1, None))


def _stored_class() -> StoredClass:
    return StoredClass(Profile(CPU_UNIT), SeriesWindow(), Profile(MEMORY_UNIT), HeldOut(), 5)


def test_a_stored_class_is_equal_only_to_the_same_parts() raises:
    var base = _stored_class()
    assert_true(base == _stored_class())
    assert_false(base != _stored_class())
    var cpu = _stored_class()
    cpu.cpu = Profile(MEMORY_UNIT)
    var series = _stored_class()
    series.series.push(True)
    var memory = _stored_class()
    memory.memory = Profile(CPU_UNIT)
    var held = _stored_class()
    held.held_out.push(True)
    var ended = _stored_class()
    ended.last_ended_ms += 1
    assert_true(base != cpu)
    assert_true(base != series)
    assert_true(base != memory)
    assert_true(base != held)
    assert_true(base != ended)
    assert_false(base == ended)


def test_stored_memory_checks_are_equal_only_to_the_same_windows() raises:
    var base = StoredMemoryChecks()
    assert_true(base == StoredMemoryChecks())
    assert_false(base != StoredMemoryChecks())
    var series = StoredMemoryChecks()
    series.series.push(True)
    var scored = StoredMemoryChecks()
    scored.scored.push(True, True)
    assert_true(base != series)
    assert_true(base != scored)
    assert_false(base == scored)


def test_stored_tail_spans_are_equal_only_to_the_same_spans() raises:
    var base = StoredTailSpans()
    assert_true(base == StoredTailSpans())
    assert_false(base != StoredTailSpans())
    var other = StoredTailSpans()
    var points = List[UInt32]()
    for _ in range(160):
        points.append(50)
    other.spans.learn(RunSeries(1, points^, 160000000), 1000)
    assert_true(base != other)
    assert_false(base == other)


def main() raises:
    test_an_instance_sorts_by_its_name()
    test_a_platform_class_sorts_by_its_name()
    test_a_basis_sorts_cgroup_before_the_mac_footprint()
    test_a_shape_a_cfg_and_a_day_sort_by_their_number()
    test_a_level_is_equal_only_to_the_same_level()
    test_a_key_sorts_by_instance_platform_basis_shape_then_cfg()
    test_a_stamp_sorts_by_day_then_sequence()
    test_an_instance_stamp_sorts_by_instance_then_stamp()
    test_a_ruled_range_sorts_by_lowest_then_past()
    test_a_total_step_is_equal_only_to_the_same_offset_and_total()
    test_a_grow_map_says_whether_it_holds_a_key()
    test_a_check_set_differs_in_each_check()
    test_a_clamp_is_equal_only_to_the_same_bounds()
    test_a_memory_check_set_differs_in_each_check()
    test_a_combine_names_its_variant()
    test_a_point_span_is_equal_only_to_the_same_start_secs_and_value()
    test_a_check_window_is_equal_only_to_the_same_runs_and_errors()
    test_an_outcome_names_its_variant()
    test_a_run_is_equal_only_to_the_same_fields()
    test_bounds_are_equal_only_to_the_same_sizes()
    test_a_hint_is_equal_only_to_the_same_asks()
    test_a_discard_names_its_variant()
    test_a_cpu_sample_names_its_variant_and_says_whether_it_entered()
    test_a_fallback_names_its_variant()
    test_an_estimate_is_equal_only_to_the_same_sizes()
    test_cpu_counts_are_equal_only_to_the_same_counts()
    test_a_kill_floor_is_equal_only_to_the_same_floor_and_flags()
    test_a_slot_span_is_equal_only_to_the_same_start_and_end()
    test_a_stored_class_is_equal_only_to_the_same_parts()
    test_stored_memory_checks_are_equal_only_to_the_same_windows()
    test_stored_tail_spans_are_equal_only_to_the_same_spans()
    print("test_orderings: PASS")
