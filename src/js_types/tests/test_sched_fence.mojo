# =============================================================================
# test_sched_fence.mojo: the lease-timing constants and the safety
# conditions between them.
#
# crates/js-types/src/sched/fence.rs has no test function: it states its
# conditions as compile-time assertions (`T + 5 s < G` and the three that
# follow). Here each is a test over the nanosecond constants, together with
# the value of every constant.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types.sched.fence import (
    HANDOVER_GRACE_NS,
    LEADER_LEASE_MARGIN_NS,
    LEASE_GRACE_NS,
    SELF_FENCE_NS,
    SESSION_SWITCH_GRACE_NS,
    START_GRACE_NS,
    START_VALIDITY_NS,
)

comptime SEC: UInt64 = 1_000_000_000


def test_each_constant_has_its_documented_value() raises:
    assert_equal(LEASE_GRACE_NS, 60 * SEC)
    assert_equal(START_GRACE_NS, 60 * SEC)
    assert_equal(SELF_FENCE_NS, 40 * SEC)
    assert_equal(LEADER_LEASE_MARGIN_NS, 5 * SEC)
    assert_equal(HANDOVER_GRACE_NS, 45 * SEC)
    assert_equal(SESSION_SWITCH_GRACE_NS, 600 * SEC)
    assert_equal(START_VALIDITY_NS, 14 * SEC)


def test_the_start_grace_is_the_lease_grace() raises:
    assert_equal(START_GRACE_NS, LEASE_GRACE_NS)


def test_the_self_fence_and_the_margin_fit_inside_the_lease_grace() raises:
    assert_true(SELF_FENCE_NS + LEADER_LEASE_MARGIN_NS < LEASE_GRACE_NS)


def test_the_handover_grace_is_the_self_fence_plus_the_margin() raises:
    assert_equal(HANDOVER_GRACE_NS, SELF_FENCE_NS + LEADER_LEASE_MARGIN_NS)
    assert_true(HANDOVER_GRACE_NS < LEASE_GRACE_NS)


def test_a_session_switch_outlasts_the_lease_grace() raises:
    assert_true(SESSION_SWITCH_GRACE_NS > LEASE_GRACE_NS)


def test_a_late_start_cannot_run_beside_its_retry() raises:
    assert_true(
        START_VALIDITY_NS + SELF_FENCE_NS + LEADER_LEASE_MARGIN_NS
        < START_GRACE_NS
    )


def main() raises:
    test_each_constant_has_its_documented_value()
    test_the_start_grace_is_the_lease_grace()
    test_the_self_fence_and_the_margin_fit_inside_the_lease_grace()
    test_the_handover_grace_is_the_self_fence_plus_the_margin()
    test_a_session_switch_outlasts_the_lease_grace()
    test_a_late_start_cannot_run_beside_its_retry()
    print("test_sched_fence: PASS")
