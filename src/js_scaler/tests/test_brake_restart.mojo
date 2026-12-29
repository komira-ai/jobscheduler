# =============================================================================
# test_brake_restart.mojo: the failure brake across a restart and an operator's
# reset, against the elastic fake on a manual clock: the count and the cooldown
# that survive a restart, the trip that survives one, the reset that ends a
# trip, a reset with nothing to reset, a reset of a pool in plan, a success that
# ends the count and not the trip, the names the status shows, and a brake
# written by a newer release.
#
# The port of the next eight tests of crates/js-scaler/tests/brake.rs.
#
# Catches: a count that restarts at zero, a cooldown that restarts with the
# process, a trip held in memory only, a reset that leaves the cooldown, is not
# written, is undone by a restart or writes on every ask, a reset that makes a
# plan pool launch, a success that lifts a trip, a trip shown as a cap, and a
# restart that refuses a file with an unknown field.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import RefusalCode
from js_elastic_fake import Billing, Call, Step
from js_scaler import (
    Blocked,
    Brake,
    LaunchMode,
    Millis,
    Phase,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import MINUTE, at, has, replace_once, request, settings
from js_scaler.input import Waiting
from js_scaler.testing import Rig, count, strings
from js_scaler.testing_brake import (
    brake_of,
    brake_pool,
    failures_of,
    learn,
    refused,
    remaining,
    reset_now,
)
from js_scaler.testing_cloud import Sim, minutes, phase_text, pool_name


def _through_the_file(mut sim: Sim) raises:
    sim.saved = decode_records(encode_records(sim.saved))


# (ported)
def test_the_count_and_the_cooldown_survive_a_restart() raises:
    var sim = refused(brake_pool(100, minutes(120)), RefusalCode.Denied)
    learn(sim, 2)
    assert_equal(failures_of(sim), 2)
    _through_the_file(sim)
    sim.restart()
    assert_equal(failures_of(sim), 2)
    learn(sim, 3)
    assert_equal(failures_of(sim), 3)
    var wait = remaining(sim)
    assert_true(38 * MINUTE <= wait and wait <= 40 * MINUTE)

    sim.clock.advance(180 * MINUTE)
    _through_the_file(sim)
    sim.restart()
    learn(sim, 4)
    assert_equal(failures_of(sim), 4)
    wait = remaining(sim)
    assert_true(78 * MINUTE <= wait and wait <= 80 * MINUTE)


# (ported)
def test_the_trip_survives_a_restart() raises:
    var sim = refused(brake_pool(3, minutes(120)), RefusalCode.Denied)
    learn(sim, 3)
    assert_true(sim.rig.state.records.tripped(pool_name()))
    _through_the_file(sim)
    sim.restart()
    assert_true(sim.rig.state.records.tripped(pool_name()))
    sim.run(2 * 24 * 60)
    assert_equal(sim.acquires(), 3)
    assert_true(sim.is_blocked(Blocked.Tripped))
    sim.restart()
    sim.run(60)
    assert_equal(sim.acquires(), 3)


# (ported)
def test_a_reset_ends_the_trip_and_the_end_survives_a_restart() raises:
    var sim = refused(brake_pool(3, minutes(120)), RefusalCode.Denied)
    learn(sim, 3)
    sim.run(2 * 24 * 60)
    assert_true(sim.rig.state.records.tripped(pool_name()))
    sim.fake.script_forever(Call.Acquire, Step.Pass())

    var saves = sim.saves
    reset_now(sim)
    assert_equal(sim.saves, saves + 1)
    assert_equal(sim.acquires(), 4)
    assert_false(Bool(brake_of(sim)))
    assert_equal(len(sim.rig.state.records.cooldowns), 0)

    _through_the_file(sim)
    sim.restart()
    sim.run(10)
    assert_false(sim.rig.state.records.tripped(pool_name()))
    assert_true(sim.last_phase_is(Phase.Registered))


# (ported)
def test_a_reset_with_nothing_to_reset_writes_nothing() raises:
    var rig = Rig(settings(pool_name()))
    rig.input.waiting = List[Waiting]()
    _ = rig.tick(at(0))
    var before = rig.state.records.copy()
    rig.input.brake_resets = strings(pool_name(), "elsewhere")
    var actions = rig.tick(at(MINUTE))
    assert_equal(count(actions, "Save"), 0)
    assert_true(rig.state.records == before)


# (ported)
def test_a_reset_does_not_make_a_plan_pool_launch() raises:
    var plan = brake_pool(3, minutes(120))
    plan.launch = LaunchMode.Plan
    var rig = Rig(plan^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    rig.state.records.brake.insert(
        pool_name(), Brake(failures=3, tripped_at=Optional[Millis](at(0)))
    )
    rig.input.brake_resets = strings(pool_name())
    var actions = rig.tick(at(MINUTE))
    assert_equal(count(actions, "Acquire"), 0)
    assert_equal(len(rig.state.records.brake), 0)
    assert_true(rig.state.blocked.get(pool_name()).value() == Blocked.Plan)


# (ported)
def test_a_success_ends_the_count_but_not_the_trip() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    sim.waiting = 1
    _ = sim.tick()
    assert_equal(sim.acquires(), 1)
    var now = sim.now()
    sim.rig.state.records.brake.insert(
        pool_name(), Brake(failures=3, tripped_at=Optional[Millis](now))
    )
    sim.run(8)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    assert_equal(failures_of(sim), 3)
    sim.run(10)
    var after = brake_of(sim).value()
    assert_equal(after.failures, 0)
    assert_true(after.tripped_at.value() == now)
    sim.waiting = 2
    sim.run(60)
    assert_equal(sim.acquires(), 1)


# (ported)
def test_the_status_names_a_trip_and_a_cap_and_nothing_else() raises:
    assert_equal(Blocked.Tripped.shown_name().value(), "brake")
    assert_equal(Blocked.MaxSpendDay.shown_name().value(), "max_spend_day")
    assert_equal(Blocked.MaxInstances.shown_name().value(), "max_instances")
    assert_false(Bool(Blocked.Plan.shown_name()))
    assert_false(Bool(Blocked.Tripped.cap_name()))


# (ported)
def test_a_scaler_starts_from_a_brake_with_an_unknown_field() raises:
    var sim = refused(brake_pool(3, minutes(120)), RefusalCode.Denied)
    learn(sim, 3)
    assert_true(sim.rig.state.records.tripped(pool_name()))
    var text = encode_records(sim.saved)
    assert_true(has(text, '"failures": 3'))
    var newer = replace_once(text, '"failures": 3', '"future": 7')
    sim.saved = decode_records(newer)
    sim.restart()
    sim.run(2 * 60)
    assert_true(sim.rig.state.records.tripped(pool_name()))
    assert_equal(sim.acquires(), 3)
    assert_true(sim.is_blocked(Blocked.Tripped))


def main() raises:
    test_the_count_and_the_cooldown_survive_a_restart()
    print("test_the_count_and_the_cooldown_survive_a_restart: PASS")
    test_the_trip_survives_a_restart()
    print("test_the_trip_survives_a_restart: PASS")
    test_a_reset_ends_the_trip_and_the_end_survives_a_restart()
    print("test_a_reset_ends_the_trip_and_the_end_survives_a_restart: PASS")
    test_a_reset_with_nothing_to_reset_writes_nothing()
    print("test_a_reset_with_nothing_to_reset_writes_nothing: PASS")
    test_a_reset_does_not_make_a_plan_pool_launch()
    print("test_a_reset_does_not_make_a_plan_pool_launch: PASS")
    test_a_success_ends_the_count_but_not_the_trip()
    print("test_a_success_ends_the_count_but_not_the_trip: PASS")
    test_the_status_names_a_trip_and_a_cap_and_nothing_else()
    print("test_the_status_names_a_trip_and_a_cap_and_nothing_else: PASS")
    test_a_scaler_starts_from_a_brake_with_an_unknown_field()
    print("test_a_scaler_starts_from_a_brake_with_an_unknown_field: PASS")
