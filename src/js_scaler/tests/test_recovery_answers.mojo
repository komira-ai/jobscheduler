# =============================================================================
# test_recovery_answers.mojo: acquires that get no answer, a refusal or a delay,
# and answers the state machine has no transition for.
#
# The port of eleven tests of crates/js-scaler/tests/recovery.rs: the answers
# and the refusals. The restarts and the orphans are in test_recovery_lists.mojo.
#
# Catches: a refused record that is kept, a retry sent in the step that read the
# refusal, a denial or a shape refusal that blocks for the wrong time, a
# deferral that is not retried with the same id, a retry that skips the pool's
# health, an answer with no transition that changes the records, and an unknown
# answer that is given up on from the launch and not from the answer.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Acquired, Held, HostStatus, Offer, Reason, Refusal, RefusalCode, Released
from js_scaler import (
    AcquirePlan,
    Blocked,
    Health,
    Millis,
    Phase,
    ReleaseResult,
    Settings,
)
from js_scaler.fixtures import MINUTE, SECOND, at, offer, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import (
    Rig,
    accepted,
    acquires,
    answered,
    booting,
    count,
    kind_text,
    listed,
    stranger,
)


def refusal(code: RefusalCode) -> Acquired:
    return Acquired.Refused(Refusal(code=code, reason=Reason.DryRun()))


def launched(var limits: Settings, mut plan_out: List[AcquirePlan]) raises -> Rig:
    """A rig with one request waiting whose launch is made at the start; the
    plan of the acquire is appended to `plan_out`."""
    var rig = Rig(limits^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    var made = acquires(rig.tick(at(0)))
    plan_out.append(made[0].copy())
    return rig^


# (ported)
def test_an_unknown_answer_then_a_list_showing_the_machine_makes_it_booting() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(settings("gpu"), plans)
    rig.input.acquired.append(answered(plans[0], Acquired.Unknown()))
    assert_equal(kind_text(rig.tick(at(SECOND))), "Save")
    assert_equal(rig.phase(0), Phase.Unresolved)
    assert_equal(len(rig.tick(at(2 * SECOND))), 0)

    var all = List[Held]()
    all.append(listed(plans[0], "i-9", HostStatus.Booting()))
    rig.input.pools[0].held = Optional[List[Held]](all^)
    assert_equal(kind_text(rig.tick(at(3 * SECOND))), "Save")
    assert_equal(rig.phase(0), Phase.Booting)
    assert_equal(rig.record(0).cloud_id.value(), "i-9")


# (ported)
def test_an_unresolved_acquire_fails_after_the_hold_counted_from_the_answer() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(settings("gpu"), plans)
    rig.input.acquired.append(answered(plans[0], Acquired.Unknown()))
    _ = rig.tick(at(MINUTE))
    _ = rig.tick(at(MINUTE + 30 * MINUTE - 1))
    assert_equal(rig.phase(0), Phase.Unresolved)
    _ = rig.tick(at(MINUTE + 30 * MINUTE))
    assert_equal(rig.phase(0), Phase.Failed)


# (ported)
def test_a_late_acceptance_of_a_failed_acquire_is_released() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(settings("gpu"), plans)
    _ = rig.tick(at(30 * MINUTE))
    rig.input.acquired.append(accepted(plans[0], "i-late"))
    assert_equal(kind_text(rig.tick(at(31 * MINUTE))), "Save,Release")
    assert_equal(rig.phase(0), Phase.Releasing)
    assert_equal(rig.record(0).cloud_id.value(), "i-late")


# (ported)
def test_a_capacity_refusal_tries_the_next_offer() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(settings("gpu"), plans)
    rig.input.pools[0].offers = List[Offer]()
    rig.input.pools[0].offers.append(offer("a10", 60))
    rig.input.pools[0].offers.append(offer("b", 90))
    rig.input.acquired.append(answered(plans[0], refusal(RefusalCode.Capacity)))
    var actions = rig.tick(at(SECOND))
    assert_equal(kind_text(actions), "Save,ForgetNetwork,Acquire")
    assert_equal(len(rig.state.records.instances), 1)
    assert_equal(rig.phase(0), Phase.Launching)
    assert_equal(acquires(actions)[0].offer.id, "b")
    assert_equal(len(rig.state.blocked), 0)


# (ported)
def test_a_pool_refused_for_capacity_over_and_over_keeps_its_records_bounded() raises:
    var plans = List[AcquirePlan]()
    var rig = launched(settings("gpu"), plans)
    var plan = plans[0].copy()
    var launches = 1
    var now = UInt64(0)
    for _ in range(1, 51):
        rig.input.acquired.append(answered(plan, refusal(RefusalCode.Capacity)))
        now += SECOND
        assert_equal(kind_text(rig.tick(at(now))), "Save,ForgetNetwork")
        assert_equal(len(rig.state.records.instances), 0)
        now += MINUTE
        plan = acquires(rig.tick(at(now)))[0].copy()
        launches += 1
        assert_equal(len(rig.state.records.instances), 1)
    assert_equal(launches, 51)


def _blocked_for(code: RefusalCode, expected: Blocked) raises:
    var plans = List[AcquirePlan]()
    var rig = launched(settings("gpu"), plans)
    rig.input.acquired.append(answered(plans[0], refusal(code)))
    var first = 5 * SECOND
    assert_equal(kind_text(rig.tick(at(first))), "Save,ForgetNetwork")
    assert_true(rig.state.blocked.get("gpu").value() == expected)
    var early = rig.tick(at(first + 10 * MINUTE - 1))
    assert_equal(count(early, "Acquire"), 0)
    assert_true(rig.state.blocked.get("gpu").value() == expected)
    var on_time = rig.tick(at(first + 10 * MINUTE))
    assert_equal(count(on_time, "Acquire"), 1)
    assert_equal(len(rig.state.blocked), 0)


# (ported)
def test_denied_and_shape_block_the_pool_for_the_cooldown() raises:
    _blocked_for(RefusalCode.Denied, Blocked.Denied)
    _blocked_for(RefusalCode.Shape, Blocked.Shape)


def _deferred(mut plans: List[AcquirePlan]) raises -> Rig:
    var rig = launched(settings("gpu"), plans)
    rig.input.acquired.append(answered(plans[0], Acquired.Deferred(12000)))
    return rig^


# (ported)
def test_a_deferred_acquire_is_retried_with_the_same_id_when_its_time_comes() raises:
    var plans = List[AcquirePlan]()
    var rig = _deferred(plans)
    assert_equal(kind_text(rig.tick(at(SECOND))), "Save")
    assert_equal(rig.phase(0), Phase.Planned)
    assert_true(rig.record(0).retry_at.value() == at(13 * SECOND))
    assert_equal(len(rig.tick(at(13 * SECOND - 1))), 0)
    var actions = rig.tick(at(13 * SECOND))
    assert_equal(kind_text(actions), "Save,Acquire")
    assert_true(acquires(actions)[0].acquire == plans[0].acquire)
    assert_equal(acquires(actions)[0].name, plans[0].name)
    assert_equal(rig.phase(0), Phase.Launching)
    assert_true(rig.record(0).launched_at == at(13 * SECOND))
    assert_true(not rig.record(0).retry_at)
    assert_equal(len(rig.state.records.instances), 1)


# (ported)
def test_a_retry_uses_the_step_and_waits_for_a_healthy_pool() raises:
    var plans = List[AcquirePlan]()
    var rig = _deferred(plans)
    _ = rig.tick(at(SECOND))
    rig.input.pools[0].health = Health.Unavailable
    assert_equal(len(rig.tick(at(13 * SECOND))), 0)
    assert_equal(rig.phase(0), Phase.Planned)

    rig.input.pools[0].health = Health.Available
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.input.waiting.append(request("r2"))
    var actions = rig.tick(at(14 * SECOND))
    assert_equal(len(acquires(actions)), 1)
    assert_true(acquires(actions)[0].acquire == plans[0].acquire)
    assert_equal(len(acquires(rig.tick(at(15 * SECOND)))), 1)
    assert_equal(len(rig.state.records.instances), 2)


# (ported)
def test_an_answer_with_no_transition_is_counted_and_changes_nothing() raises:
    var made = booting(settings("gpu"), "i-1")
    var before = made.rig.state.records.copy()
    var plan = made.plan.copy()
    made.rig.input.acquired.append(accepted(plan, "i-1"))
    made.rig.input.acquired.append(answered(plan, Acquired.Unknown()))
    made.rig.input.acquired.append(answered(plan, Acquired.Deferred(1000)))
    made.rig.input.acquired.append(answered(plan, refusal(RefusalCode.Capacity)))
    var other = plan.copy()
    other.acquire = stranger()
    made.rig.input.acquired.append(answered(other, Acquired.Unknown()))
    made.rig.input.released.append(ReleaseResult(host=plan.name.copy(), answer=Released.Gone()))
    made.rig.input.released.append(ReleaseResult(host=String("nobody"), answer=Released.Gone()))
    assert_equal(len(made.rig.tick(at(made.last + SECOND))), 0)
    assert_equal(made.rig.state.refused, 5)
    assert_true(made.rig.state.records == before)

    var plans = List[AcquirePlan]()
    var again = launched(settings("gpu"), plans)
    again.input.acquired.append(answered(plans[0], Acquired.Unknown()))
    _ = again.tick(at(SECOND))
    again.input.acquired.append(answered(plans[0], refusal(RefusalCode.Quota)))
    _ = again.tick(at(2 * SECOND))
    assert_equal(again.state.refused, 1)
    assert_equal(again.phase(0), Phase.Unresolved)


def main() raises:
    test_an_unknown_answer_then_a_list_showing_the_machine_makes_it_booting()
    test_an_unresolved_acquire_fails_after_the_hold_counted_from_the_answer()
    test_a_late_acceptance_of_a_failed_acquire_is_released()
    test_a_capacity_refusal_tries_the_next_offer()
    test_a_pool_refused_for_capacity_over_and_over_keeps_its_records_bounded()
    test_denied_and_shape_block_the_pool_for_the_cooldown()
    test_a_deferred_acquire_is_retried_with_the_same_id_when_its_time_comes()
    test_a_retry_uses_the_step_and_waits_for_a_healthy_pool()
    test_an_answer_with_no_transition_is_counted_and_changes_nothing()
    print("test_recovery_answers: PASS")
