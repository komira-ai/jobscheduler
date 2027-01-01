# =============================================================================
# test_headroom.mojo: `MemoryPercent`, the share of a worker's memory
# capacity that admission books against.
#
# The tests of `MemoryPercent` that read no scheduler. The Rust tests of
# crates/js-sched/tests/memory_percent.rs that exercise it
# (`the_cut_is_a_floor_and_cannot_overflow`,
# `a_percent_outside_one_to_a_hundred_is_refused_naming_the_key` and
# `a_request_is_runnable_on_another_schedulers_worker_only_within_the_cut`) are
# ported in test_memory_percent.mojo. `of_capacity` and `FULL` have no Rust test
# of their own (the scheduler's capacity view reads them):
# `test_the_cut_capacity_changes_only_the_memory` and
# `test_full_and_the_default_are_a_hundred_percent` run them.
#
# Catches: a cut that touches another axis of the capacity.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_sched.headroom import MemoryPercent
from js_types.sched import Resources

comptime GIB: UInt64 = 1 << 30


def _p(n: UInt32) raises -> MemoryPercent:
    return MemoryPercent.new(n)


def _node() -> Resources:
    var r = Resources.new(96_000, 251 * GIB)
    r.leases = Optional[UInt64](UInt64(64))
    r.gpus = 2
    r.vms = 3
    r.disk_bytes = 40 * GIB
    return r^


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
    test_the_cut_capacity_changes_only_the_memory()
    test_full_and_the_default_are_a_hundred_percent()
    print("test_headroom: PASS")
