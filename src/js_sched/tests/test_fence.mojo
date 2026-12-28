# =============================================================================
# test_fence.mojo: the worker's self-fence clock, and the lease timing the
# module re-exports from js_types.
#
# The ported test of crates/js-sched/src/fence.rs:
# `fence_runs_t_from_newest_acked_send`. Then tests of what the Rust test
# leaves unrun: a fence with no acknowledgement has no deadline, an
# acknowledgement at the same time keeps the deadline, the deadline saturates
# at the end of farm time, the equality Rust derives, and the re-exported
# constants are js_types' own.
#
# Catches: a fence that allows work before any acknowledgement, measures T
# from the acknowledgement's arrival instead of the heartbeat's send time, or
# lets a late, older acknowledgement shorten the deadline; `<=` for `<` at the
# deadline; a deadline that wraps past the end of farm time; a second copy of
# the lease timing that drifts from js_types'.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sched import SelfFence as RootSelfFence
from js_sched.fence import (
    HANDOVER_GRACE_NS,
    LEADER_LEASE_MARGIN_NS,
    LEASE_GRACE_NS,
    SELF_FENCE_NS,
    SESSION_SWITCH_GRACE_NS,
    START_GRACE_NS,
    START_VALIDITY_NS,
    SelfFence,
)
from js_types.sched import FarmTime
from js_types.sched.fence import HANDOVER_GRACE_NS as TYPES_HANDOVER_GRACE_NS
from js_types.sched.fence import LEADER_LEASE_MARGIN_NS as TYPES_LEADER_LEASE_MARGIN_NS
from js_types.sched.fence import LEASE_GRACE_NS as TYPES_LEASE_GRACE_NS
from js_types.sched.fence import SELF_FENCE_NS as TYPES_SELF_FENCE_NS
from js_types.sched.fence import SESSION_SWITCH_GRACE_NS as TYPES_SESSION_SWITCH_GRACE_NS
from js_types.sched.fence import START_GRACE_NS as TYPES_START_GRACE_NS
from js_types.sched.fence import START_VALIDITY_NS as TYPES_START_VALIDITY_NS


def _at(secs: UInt64) -> FarmTime:
    return FarmTime.from_millis(secs * 1_000)


def test_fence_runs_t_from_newest_acked_send() raises:
    var fence = SelfFence.new()
    assert_false(fence.allows(_at(0)))
    fence.acknowledged(_at(10))
    assert_true(fence.deadline().value() == _at(50))
    assert_true(fence.allows(_at(49)))
    assert_false(fence.allows(_at(50)))
    fence.acknowledged(_at(20))
    fence.acknowledged(_at(15))
    assert_true(fence.deadline().value() == _at(60))


def test_a_fence_with_no_acknowledgement_has_no_deadline_and_allows_nothing() raises:
    var fence = SelfFence()
    assert_false(Bool(fence.deadline()))
    assert_false(fence.allows(_at(0)))
    assert_false(fence.allows(FarmTime.from_millis(UInt64.MAX)))
    assert_true(fence == SelfFence.new())


def test_an_acknowledgement_of_the_same_send_keeps_the_deadline() raises:
    var fence = SelfFence.new()
    fence.acknowledged(_at(10))
    fence.acknowledged(_at(10))
    assert_true(fence.deadline().value() == _at(50))
    # The deadline is the send time plus T, to the millisecond.
    assert_true(fence.allows(FarmTime.from_millis(49_999)))
    assert_false(fence.allows(FarmTime.from_millis(50_000)))


def test_the_deadline_saturates_at_the_end_of_farm_time() raises:
    var fence = SelfFence.new()
    fence.acknowledged(FarmTime.from_millis(UInt64.MAX - 1_000))
    assert_true(fence.deadline().value() == FarmTime.from_millis(UInt64.MAX))
    assert_true(fence.allows(FarmTime.from_millis(UInt64.MAX - 1)))
    assert_false(fence.allows(FarmTime.from_millis(UInt64.MAX)))


def test_fences_equal_when_their_newest_acknowledgement_is_the_same() raises:
    var a = SelfFence.new()
    var b = SelfFence.new()
    a.acknowledged(_at(10))
    assert_false(a == b)
    assert_true(a != b)
    b.acknowledged(_at(5))
    assert_false(a == b)
    b.acknowledged(_at(10))
    assert_true(a == b)
    var c = a.copy()
    assert_true(c == a)
    c.acknowledged(_at(11))
    assert_false(c == a)


def test_the_lease_timing_is_the_one_js_types_defines() raises:
    assert_equal(LEASE_GRACE_NS, TYPES_LEASE_GRACE_NS)
    assert_equal(START_GRACE_NS, TYPES_START_GRACE_NS)
    assert_equal(SELF_FENCE_NS, TYPES_SELF_FENCE_NS)
    assert_equal(LEADER_LEASE_MARGIN_NS, TYPES_LEADER_LEASE_MARGIN_NS)
    assert_equal(HANDOVER_GRACE_NS, TYPES_HANDOVER_GRACE_NS)
    assert_equal(SESSION_SWITCH_GRACE_NS, TYPES_SESSION_SWITCH_GRACE_NS)
    assert_equal(START_VALIDITY_NS, TYPES_START_VALIDITY_NS)
    # The fence measures T: one acknowledgement at 0 stops self-fenced work
    # at SELF_FENCE_NS.
    var fence = RootSelfFence.new()
    fence.acknowledged(FarmTime.from_millis(0))
    assert_true(fence.deadline().value() == FarmTime.from_millis(0).saturating_add(SELF_FENCE_NS))


def main() raises:
    test_fence_runs_t_from_newest_acked_send()
    test_a_fence_with_no_acknowledgement_has_no_deadline_and_allows_nothing()
    test_an_acknowledgement_of_the_same_send_keeps_the_deadline()
    test_the_deadline_saturates_at_the_end_of_farm_time()
    test_fences_equal_when_their_newest_acknowledgement_is_the_same()
    test_the_lease_timing_is_the_one_js_types_defines()
    print("test_fence: PASS")
