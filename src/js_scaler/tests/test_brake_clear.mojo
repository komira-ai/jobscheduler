# =============================================================================
# test_brake_clear.mojo: how a failure count ends: a host heard from at every
# step for `boot_fail_reset_after` starts the count again and leaves a trip in
# place, an operator's reset clears the count, the trip and the cooldown, and a
# record nobody waits for any more is dropped unless the provider holds an
# unresolved call for its acquire.
#
# These are tests of the Mojo port from crates/js-scaler/tests/brake.rs (the
# success that starts the count again, the operator's reset), run on the rig
# of the step and not on the elastic fake, which the Mojo port has not got yet:
# the ported tests of that file wait for the fake.
#
# Catches: a count that is not started again by a healthy host, a trip that a
# success ends, a reset that leaves the cooldown, and a planned record kept for
# nobody (or dropped while the provider holds a call for it).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Acquired, Reason, Refusal, RefusalCode
from js_scaler import (
    AcquirePlan,
    Brake,
    Cooldown,
    CooldownReason,
    Millis,
    Phase,
)
from js_scaler.fixtures import MINUTE, SECOND, at, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import Registered, Rig, acquires, answered, count, registered, strings


def _heard_for_ten_minutes(mut made: Registered, var brake: Brake) raises:
    made.rig.state.records.brake.insert(String("gpu"), brake^)
    for minute in range(1, 13):
        _ = made.rig.tick(at(2 * SECOND + UInt64(minute) * MINUTE))


# (new)
def test_a_host_heard_from_long_enough_starts_the_count_again() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    _heard_for_ten_minutes(made, Brake(failures=2, tripped_at=Optional[Millis]()))
    assert_true(not made.rig.state.records.brake.get("gpu"))


# (new)
def test_a_success_leaves_a_trip_in_place() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    _heard_for_ten_minutes(made, Brake(failures=3, tripped_at=Optional[Millis](at(1))))
    var left = made.rig.state.records.brake.get("gpu").value()
    assert_equal(left.failures, 0)
    assert_true(Bool(left.tripped_at))


# (new)
def test_an_operator_reset_clears_the_count_the_trip_and_the_cooldown() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.state.records.brake.insert(
        String("gpu"), Brake(failures=3, tripped_at=Optional[Millis](at(1)))
    )
    made.rig.state.records.cooldowns.insert(
        String("gpu"), Cooldown(until=at(60 * MINUTE), reason=CooldownReason.BootFailed)
    )
    made.rig.input.brake_resets = strings("gpu")
    _ = made.rig.tick(at(3 * SECOND))
    assert_true(not made.rig.state.records.brake.get("gpu"))
    assert_true(not made.rig.state.records.cooldowns.get("gpu"))

    made.rig.input.brake_resets = strings("gpu")
    _ = made.rig.tick(at(4 * SECOND))
    assert_true(not made.rig.state.records.brake.get("gpu"))


def _deferred_rig(mut plans: List[AcquirePlan]) raises -> Rig:
    var rig = Rig(settings("gpu"))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    plans.append(acquires(rig.tick(at(0)))[0].copy())
    rig.input.acquired.append(answered(plans[0], Acquired.Deferred(60000)))
    _ = rig.tick(at(SECOND))
    assert_equal(rig.phase(0), Phase.Planned)
    return rig^


# (new)
def test_a_planned_record_nobody_waits_for_is_dropped() raises:
    var plans = List[AcquirePlan]()
    var rig = _deferred_rig(plans)
    rig.input.waiting = List[Waiting]()
    var actions = rig.tick(at(2 * SECOND))
    assert_equal(count(actions, "ForgetNetwork"), 1)
    assert_equal(len(rig.state.records.instances), 0)


# (new)
def test_a_planned_record_the_provider_holds_a_call_for_is_kept() raises:
    var plans = List[AcquirePlan]()
    var rig = _deferred_rig(plans)
    rig.input.waiting = List[Waiting]()
    rig.input.pools[0].unresolved.append(plans[0].acquire.copy())
    _ = rig.tick(at(2 * SECOND))
    assert_equal(len(rig.state.records.instances), 1)
    assert_equal(rig.phase(0), Phase.Planned)


# (new)
def test_a_longer_running_cooldown_is_kept_by_a_new_refusal() raises:
    var plans = List[AcquirePlan]()
    var rig = Rig(settings("gpu"))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    plans.append(acquires(rig.tick(at(0)))[0].copy())
    var far = at(1000 * MINUTE)
    rig.state.records.cooldowns.insert(
        String("gpu"), Cooldown(until=far, reason=CooldownReason.Denied)
    )
    rig.input.acquired.append(
        answered(
            plans[0],
            Acquired.Refused(Refusal(code=RefusalCode.Denied, reason=Reason.DryRun())),
        )
    )
    _ = rig.tick(at(SECOND))
    assert_true(rig.state.records.cooldowns.get("gpu").value().until == far)


def main() raises:
    test_a_host_heard_from_long_enough_starts_the_count_again()
    test_a_success_leaves_a_trip_in_place()
    test_an_operator_reset_clears_the_count_the_trip_and_the_cooldown()
    test_a_planned_record_nobody_waits_for_is_dropped()
    test_a_planned_record_the_provider_holds_a_call_for_is_kept()
    test_a_longer_running_cooldown_is_kept_by_a_new_refusal()
    print("test_brake_clear: PASS")
