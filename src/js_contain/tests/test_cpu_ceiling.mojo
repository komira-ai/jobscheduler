# =============================================================================
# test_cpu_ceiling.mojo: the `cpu.max` text of a CPU ceiling.
#
# Ports this test of crates/js-contain/src/cpu_ceiling.rs:
#   a_ceiling_is_the_cores_as_a_quota_per_period
# and covers `make.rs`'s `cpu_ceiling.and_then(|c| c.millis_of(spec.cpu_millis))`
# (`ceiling_millis`), which has no Rust unit test of its own (the lease test
# `an_operators_ceiling_holds_a_lease_beside_its_weight` of
# crates/js-contain/src/cgroup_lease_tests.rs computes it inline).
#
# Differences from the Rust tests: none in what is asserted; the saturation of
# the product is asserted too (the Rust `saturating_mul`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import CpuCeiling

from js_contain.cpu_ceiling import ceiling_millis, cpu_max, cpu_quota_us


def test_a_ceiling_is_the_cores_as_a_quota_per_period() raises:
    # Catches a `cpu.max` that is not the cores as a quota per 100 ms period,
    # one below the kernel's least quota, and one written for 0.
    assert_equal(cpu_max(1500).value(), "150000 100000")
    assert_equal(cpu_max(1).value(), "1000 100000", "the least quota")
    assert_false(Bool(cpu_max(0)), "nothing for 0")
    assert_equal(cpu_max(10).value(), "1000 100000", "the floor is also the quota")
    assert_equal(cpu_max(11).value(), "1100 100000")


def test_the_quota_saturates_instead_of_wrapping() raises:
    # Catches a product that wraps round for a huge booking, which would give a
    # tiny quota and hold the lease to nothing.
    assert_equal(cpu_quota_us(UInt64.MAX).value(), UInt64.MAX)
    assert_equal(cpu_quota_us(UInt64.MAX // 100).value(), (UInt64.MAX // 100) * 100)
    assert_equal(cpu_quota_us(UInt64.MAX // 100 + 1).value(), UInt64.MAX)


def test_a_booking_times_the_operators_multiple_is_what_the_lease_is_held_to() raises:
    # Catches a ceiling that is applied without a booking (a cpu.max for a run
    # that booked nothing), one that is not rounded up, and no ceiling that
    # still writes a limit.
    var two = CpuCeiling.parse("2")
    assert_equal(ceiling_millis(Optional[CpuCeiling](two), 500), UInt64(1000))
    assert_equal(ceiling_millis(Optional[CpuCeiling](two), 0), UInt64(0))
    assert_equal(ceiling_millis(None, 500), UInt64(0))
    var one_and_a_half = CpuCeiling.parse("1.5")
    assert_equal(ceiling_millis(Optional[CpuCeiling](one_and_a_half), 1), UInt64(2))
    assert_equal(
        cpu_max(ceiling_millis(Optional[CpuCeiling](two), 500)).value(),
        "100000 100000",
    )


def main() raises:
    test_a_ceiling_is_the_cores_as_a_quota_per_period()
    test_the_quota_saturates_instead_of_wrapping()
    test_a_booking_times_the_operators_multiple_is_what_the_lease_is_held_to()
    print("test_cpu_ceiling: PASS")
