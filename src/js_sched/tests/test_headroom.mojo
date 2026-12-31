# =============================================================================
# test_headroom.mojo: `MemoryPercent`, the share of a worker's memory
# capacity that admission books against.
#
# The port of the tests of crates/js-sched/tests/memory_percent.rs that read
# no scheduler: `the_cut_is_a_floor_and_cannot_overflow`,
# `a_percent_outside_one_to_a_hundred_is_refused_naming_the_key` and
# `a_request_is_runnable_on_another_schedulers_worker_only_within_the_cut`.
# The others run a scheduler and come with it. `of_capacity` and `FULL` have
# no Rust test of their own (the scheduler's capacity view reads them):
# `test_the_cut_capacity_changes_only_the_memory` and
# `test_full_and_the_default_are_a_hundred_percent` run them.
#
# Differences from the Rust tests: `MemoryPercent::new` returns `Err` in Rust
# and raises `PercentError` here; the message is asserted by equality, where
# Rust checks that it contains the key and the value; the wide product is
# `UInt128`.
#
# Catches: a percent that is not a floor in whole bytes, and one that
# overflows for the largest capacity; 0 and values above 100 accepted, and an
# error that does not name the key; a cut that touches another axis of the
# capacity; a worker judged by its raw memory.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import CapEntry, NodeCaps, node_caps_from_report
from js_sched.headroom import MEMORY_SCHEDULABLE_PERCENT, MemoryPercent, PercentError
from js_sched.input import Request
from js_types.sched import LeaseKind, Resources, WorkKey

comptime GIB: UInt64 = 1 << 30


def _p(n: UInt32) raises -> MemoryPercent:
    return MemoryPercent.new(n)


def _ninety() -> UInt64:
    """`floor(251 GiB * 90 / 100)`, computed wide so that it does not share
    the code under test."""
    return UInt64(UInt128(251 * GIB) * 90 // 100)


def _refused(percent: UInt32) -> Optional[PercentError]:
    try:
        _ = MemoryPercent.new(percent)
    except e:
        return Optional[PercentError](e)
    return Optional[PercentError]()


def _node() -> Resources:
    var r = Resources.new(96_000, 251 * GIB)
    r.leases = Optional[UInt64](UInt64(64))
    r.gpus = 2
    r.vms = 3
    r.disk_bytes = 40 * GIB
    return r^


def _caps(drivers: List[String]) raises -> NodeCaps:
    var entries = List[CapEntry]()
    entries.append(CapEntry(String("arch"), String("x86_64")))
    entries.append(CapEntry(String("os"), String("linux")))
    return node_caps_from_report(entries).with_drivers(drivers)


def _request(kind: LeaseKind, cpu: UInt64, memory: UInt64) -> Request:
    return Request.new(WorkKey.new("c", "d"), kind, Resources.new(cpu, memory))


def test_the_cut_is_a_floor_and_cannot_overflow() raises:
    assert_equal(_p(90).of_bytes(251 * GIB), _ninety())
    assert_equal(_p(1).of_bytes(199), UInt64(1))
    assert_equal(_p(1).of_bytes(99), UInt64(0))
    assert_equal(_p(100).of_bytes(UInt64.MAX), UInt64.MAX)
    var wide = UInt128(UInt64.MAX) * 99 // 100
    assert_equal(UInt128(_p(99).of_bytes(UInt64.MAX)), wide)
    assert_equal(MemoryPercent.clamped(0).get(), UInt8(1))
    assert_equal(MemoryPercent.clamped(101).get(), UInt8(100))
    assert_equal(MemoryPercent.clamped(70).get(), UInt8(70))
    assert_equal(MemoryPercent.clamped(100).get(), UInt8(100))
    assert_equal(MemoryPercent.clamped(1).get(), UInt8(1))
    assert_equal(MemoryPercent.clamped(UInt32.MAX).get(), UInt8(100))


def test_a_percent_outside_one_to_a_hundred_is_refused_naming_the_key() raises:
    var bad = List[UInt32]()
    bad.append(0)
    bad.append(101)
    bad.append(255)
    bad.append(256)
    bad.append(100_000)
    for value in bad:
        var err = _refused(value)
        assert_true(Bool(err))
        assert_equal(err.value().value, value)
        assert_equal(
            String(err.value()),
            String(MEMORY_SCHEDULABLE_PERCENT)
            + " must be an integer from 1 to 100, got "
            + String(value),
        )
    assert_equal(MEMORY_SCHEDULABLE_PERCENT, "memory_schedulable_percent")
    assert_equal(_p(1).get(), UInt8(1))
    assert_equal(_p(100).get(), UInt8(100))
    assert_false(Bool(_refused(1)))
    assert_false(Bool(_refused(100)))
    assert_true(PercentError(value=0) == PercentError(value=0))
    assert_true(PercentError(value=0) != PercentError(value=101))


def test_a_request_is_runnable_on_another_schedulers_worker_only_within_the_cut() raises:
    var ninety_percent = _p(90)
    var container = List[String]()
    container.append("container")
    container.append("vm")
    container.append("native-whole-machine")
    var caps = _caps(container)
    var fits = _request(LeaseKind.Action, 1_000, _ninety())
    var over = _request(LeaseKind.Action, 1_000, _ninety() + 1)
    assert_true(ninety_percent.runnable_on(fits, caps, _node()))
    assert_false(ninety_percent.runnable_on(over, caps, _node()))
    assert_true(MemoryPercent.FULL.runnable_on(over, caps, _node()))

    var vm = _request(LeaseKind.Vm, 1_000, GIB)
    var only_containers = List[String]()
    only_containers.append("container")
    var containers_only = _caps(only_containers)
    assert_true(MemoryPercent.FULL.runnable_on(vm, caps, _node()))
    assert_false(MemoryPercent.FULL.runnable_on(vm, containers_only, _node()))


def test_the_cut_capacity_changes_only_the_memory() raises:
    var cut = _p(50).of_capacity(_node())
    assert_equal(cut.memory_bytes, _p(50).of_bytes(251 * GIB))
    assert_equal(cut.cpu_millis, UInt64(96_000))
    assert_equal(cut.gpus, UInt64(2))
    assert_equal(cut.vms, UInt64(3))
    assert_equal(cut.disk_bytes, 40 * GIB)
    assert_true(cut.leases.value() == UInt64(64))
    assert_true(MemoryPercent.FULL.of_capacity(_node()) == _node())


def test_full_and_the_default_are_a_hundred_percent() raises:
    assert_equal(MemoryPercent.FULL.get(), UInt8(100))
    assert_true(MemoryPercent.default() == MemoryPercent.FULL)
    assert_true(MemoryPercent.default() == _p(100))
    assert_true(_p(90) != MemoryPercent.FULL)


def main() raises:
    test_the_cut_is_a_floor_and_cannot_overflow()
    test_a_percent_outside_one_to_a_hundred_is_refused_naming_the_key()
    test_a_request_is_runnable_on_another_schedulers_worker_only_within_the_cut()
    test_the_cut_capacity_changes_only_the_memory()
    test_full_and_the_default_are_a_hundred_percent()
    print("test_headroom: PASS")
