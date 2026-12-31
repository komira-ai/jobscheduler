# =============================================================================
# test_brake_growth.mojo: the failure brake against the elastic fake on a
# manual clock: the cooldown that doubles up to a ceiling, the trip to plan
# after enough failures in a row, the success that starts the count again, the
# preemption that counts, and a trip that tears nothing down. Nothing reads a
# real clock or waits.
#
# The port of the first eight tests of crates/js-scaler/tests/brake.rs.
#
# Catches: a cooldown that stays at ten minutes, one that doubles without end,
# a ceiling that is ignored, a refusal or a boot failure that does not count,
# a capacity refusal that feeds the brake, a counter that never resets or one
# that resets on a launch, a preemption that is not counted or delays its
# replacement, and a trip that tears down what runs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import RefusalCode
from js_elastic_fake import Billing, Call, Step
from js_scaler import Blocked, Brake, Millis, Phase
from js_scaler.fixtures import MINUTE
from js_scaler.testing_brake import (
    acquire_times,
    brake_of,
    brake_pool,
    failures_of,
    learn,
    refused,
)
from js_scaler.testing_cloud import Sim, TICK_MS, minutes, phase_text, pool_name


def _growth(ceiling_minutes: UInt64, waits: List[UInt64]) raises:
    var sim = refused(brake_pool(100, minutes(ceiling_minutes)), RefusalCode.Denied)
    var times = acquire_times(sim, 500)
    assert_true(len(times) > len(waits))
    for k in range(len(waits)):
        var gap = times[k + 1] - times[k]
        var low = waits[k] * MINUTE + TICK_MS
        var high = low + TICK_MS
        assert_true(low <= gap and gap <= high)
    assert_false(Bool(brake_of(sim).value().tripped_at))


# (ported)
def test_the_cooldown_doubles_from_ten_minutes_up_to_the_ceiling() raises:
    var long = List[UInt64]()
    for each in [10, 20, 40, 80, 120, 120]:
        long.append(UInt64(each))
    _growth(120, long)
    var short = List[UInt64]()
    for each in [10, 20, 30, 30]:
        short.append(UInt64(each))
    _growth(30, short)


def _trips(code: RefusalCode) raises:
    var sim = refused(brake_pool(3, minutes(120)), code)
    learn(sim, 3)
    assert_true(sim.is_blocked(Blocked.Tripped))
    assert_true(sim.rig.state.records.tripped(pool_name()))
    sim.run(60)
    var saves = sim.saves
    sim.run(3 * 24 * 60)
    assert_equal(sim.acquires(), 3)
    assert_equal(sim.fake.launched(), 0)
    assert_true(sim.is_blocked(Blocked.Tripped))
    assert_equal(sim.saves, saves)


# (ported)
def test_three_refusals_in_a_row_trip_the_pool_and_the_cloud_is_never_asked_again() raises:
    _trips(RefusalCode.Denied)
    _trips(RefusalCode.Shape)


# (ported)
def test_three_boots_that_never_say_hello_trip_the_pool() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    sim.mute = True
    sim.waiting = 1
    sim.run(4 * 60)
    assert_equal(sim.acquires(), 3)
    assert_true(sim.is_blocked(Blocked.Tripped))
    sim.run(24 * 60)
    assert_equal(sim.acquires(), 3)
    assert_equal(sim.fake.launched(), 3)
    assert_equal(len(sim.fake.running()), 0)
    assert_true(Bool(brake_of(sim).value().tripped_at))


# (ported)
def test_a_capacity_refusal_does_not_count() raises:
    var sim = refused(brake_pool(1, minutes(120)), RefusalCode.Capacity)
    sim.run(200)
    assert_true(sim.acquires() > 3)
    assert_false(Bool(brake_of(sim)))
    assert_equal(len(sim.rig.state.records.cooldowns), 0)


# (ported)
def test_a_machine_that_boots_ends_the_failures_in_a_row() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    var refuse = Step.Refuse(RefusalCode.Denied)
    var steps = List[Step]()
    steps.append(refuse)
    steps.append(refuse)
    steps.append(Step.Pass())
    steps.append(refuse)
    steps.append(refuse)
    steps.append(Step.Pass())
    sim.fake.script(Call.Acquire, steps)
    sim.waiting = 1
    learn(sim, 2)
    assert_equal(failures_of(sim), 2)
    sim.run(60)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    assert_false(Bool(brake_of(sim)))

    sim.waiting = 2
    sim.run(200)
    assert_equal(sim.acquires(), 6)
    assert_equal(sim.fake.launched(), 2)
    assert_false(sim.rig.state.records.tripped(pool_name()))


# (ported)
def test_a_preemption_counts_and_the_replacement_is_not_delayed() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    sim.waiting = 1
    sim.run(6)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    var first = sim.fake.running()[0].copy()
    sim.fake.preempt(first)
    _ = sim.tick()
    assert_equal(failures_of(sim), 1)
    assert_equal(len(sim.rig.state.records.cooldowns), 0)
    assert_equal(sim.acquires(), 2)
    sim.run(8)
    assert_equal(failures_of(sim), 1)
    sim.run(10)
    assert_false(Bool(brake_of(sim)))


# (ported)
def test_a_preemption_can_trip_the_pool() raises:
    var sim = Sim(brake_pool(1, minutes(120)), Billing.Lambda)
    sim.waiting = 1
    sim.run(6)
    var first = sim.fake.running()[0].copy()
    sim.fake.preempt(first)
    sim.run(2 * 60)
    assert_equal(sim.acquires(), 1)
    assert_true(sim.is_blocked(Blocked.Tripped))


# (ported)
def test_a_trip_drains_and_releases_nothing() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    sim.waiting = 1
    sim.run(6)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    var tripped = Brake(failures=3, tripped_at=Optional[Millis](sim.now()))
    sim.rig.state.records.brake.insert(pool_name(), tripped)
    sim.waiting = 2
    sim.run(120)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    assert_equal(sim.acquires(), 1)
    assert_equal(len(sim.fake.running()), 1)
    assert_equal(len(sim.released), 0)
    assert_true(sim.is_blocked(Blocked.Tripped))


def main() raises:
    test_the_cooldown_doubles_from_ten_minutes_up_to_the_ceiling()
    print("test_the_cooldown_doubles_from_ten_minutes_up_to_the_ceiling: PASS")
    test_three_refusals_in_a_row_trip_the_pool_and_the_cloud_is_never_asked_again()
    print("test_three_refusals_in_a_row_trip_the_pool_and_the_cloud_is_never_asked_again: PASS")
    test_three_boots_that_never_say_hello_trip_the_pool()
    print("test_three_boots_that_never_say_hello_trip_the_pool: PASS")
    test_a_capacity_refusal_does_not_count()
    print("test_a_capacity_refusal_does_not_count: PASS")
    test_a_machine_that_boots_ends_the_failures_in_a_row()
    print("test_a_machine_that_boots_ends_the_failures_in_a_row: PASS")
    test_a_preemption_counts_and_the_replacement_is_not_delayed()
    print("test_a_preemption_counts_and_the_replacement_is_not_delayed: PASS")
    test_a_preemption_can_trip_the_pool()
    print("test_a_preemption_can_trip_the_pool: PASS")
    test_a_trip_drains_and_releases_nothing()
    print("test_a_trip_drains_and_releases_nothing: PASS")
