# =============================================================================
# test_brake_strikes.mojo: what counts as one strike of the failure brake,
# against the elastic fake on a manual clock: a wave of preemptions read in one
# step, refusals answered in one step, a host that says hello and dies, the ten
# minutes a host must be heard for, a reset in the step of a failure, and a trip
# and a reset that leave the pool's go alone.
#
# The port of the last six tests of crates/js-scaler/tests/brake.rs.
#
# Catches: a pool tripped by a single reclaim wave or a single bad step, a
# count that a hello alone resets, a threshold that is ignored in either
# direction, a reset applied after the step's failures, and a trip or a reset
# that ends or restarts the go.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import RefusalCode
from js_elastic_fake import Billing
from js_scaler import Brake, Millis, Phase
from js_scaler.fixtures import MINUTE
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


# (ported)
def test_a_wave_of_preemptions_in_one_step_is_one_strike() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    sim.waiting = 3
    sim.run(30)
    assert_equal(len(sim.fake.running()), 3)
    for id in sim.fake.running():
        sim.fake.preempt(id)
    _ = sim.tick()
    assert_equal(failures_of(sim), 1)
    assert_false(sim.rig.state.records.tripped(pool_name()))
    assert_equal(sim.acquires(), 4)


# (ported)
def test_refusals_answered_in_one_step_are_one_strike() raises:
    var pool = brake_pool(3, minutes(120))
    pool.max_step = 3
    var sim = refused(pool^, RefusalCode.Denied)
    sim.waiting = 3
    learn(sim, 3)
    assert_equal(failures_of(sim), 1)
    assert_false(sim.rig.state.records.tripped(pool_name()))
    learn(sim, 6)
    assert_equal(failures_of(sim), 2)
    learn(sim, 9)
    assert_true(sim.rig.state.records.tripped(pool_name()))


# (ported)
def test_hello_then_die_cycles_trip_the_pool() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    sim.waiting = 1
    for _ in range(3):
        for _ in range(20):
            _ = sim.tick()
            if sim.last_phase_is(Phase.Registered):
                break
        assert_true(sim.last_phase_is(Phase.Registered))
        var id = sim.fake.running()[0].copy()
        sim.fake.preempt(id)
        _ = sim.tick()
    assert_true(sim.rig.state.records.tripped(pool_name()))
    assert_equal(sim.acquires(), 3)


# (ported)
def test_a_host_heard_for_ten_minutes_ends_the_count() raises:
    var sim = Sim(brake_pool(3, minutes(120)), Billing.Lambda)
    sim.waiting = 1
    _ = sim.tick()
    sim.rig.state.records.brake.insert(
        pool_name(), Brake(failures=2, tripped_at=Optional[Millis]())
    )
    sim.run(6)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    assert_equal(failures_of(sim), 2)
    sim.run(14)
    assert_false(Bool(brake_of(sim)))


# (ported)
def test_a_reset_in_the_step_of_a_failure_counts_the_failure_from_one() raises:
    var sim = refused(brake_pool(3, minutes(120)), RefusalCode.Denied)
    learn(sim, 2)
    assert_equal(failures_of(sim), 2)
    while sim.acquires() < 3:
        _ = sim.tick()
    reset_now(sim)
    assert_equal(failures_of(sim), 1)
    assert_false(sim.rig.state.records.tripped(pool_name()))
    var wait = remaining(sim)
    assert_true(9 * MINUTE <= wait and wait <= 10 * MINUTE)
    assert_equal(sim.acquires(), 3)


# (ported)
def test_a_trip_and_a_reset_keep_the_go() raises:
    var sim = Sim(brake_pool(1, minutes(120)), Billing.Lambda)
    sim.waiting = 1
    sim.run(6)
    var go = sim.rig.state.records.go.get(pool_name()).value()
    var first = sim.fake.running()[0].copy()
    sim.fake.preempt(first)
    sim.run(60)
    assert_true(sim.rig.state.records.tripped(pool_name()))
    assert_true(sim.rig.state.records.go.get(pool_name()).value() == go)
    reset_now(sim)
    sim.run(10)
    assert_false(sim.rig.state.records.tripped(pool_name()))
    var kept = sim.rig.state.records.go.get(pool_name()).value()
    assert_true(kept.at == go.at)
    assert_true(kept.settled >= go.settled)


def main() raises:
    test_a_wave_of_preemptions_in_one_step_is_one_strike()
    print("test_a_wave_of_preemptions_in_one_step_is_one_strike: PASS")
    test_refusals_answered_in_one_step_are_one_strike()
    print("test_refusals_answered_in_one_step_are_one_strike: PASS")
    test_hello_then_die_cycles_trip_the_pool()
    print("test_hello_then_die_cycles_trip_the_pool: PASS")
    test_a_host_heard_for_ten_minutes_ends_the_count()
    print("test_a_host_heard_for_ten_minutes_ends_the_count: PASS")
    test_a_reset_in_the_step_of_a_failure_counts_the_failure_from_one()
    print("test_a_reset_in_the_step_of_a_failure_counts_the_failure_from_one: PASS")
    test_a_trip_and_a_reset_keep_the_go()
    print("test_a_trip_and_a_reset_keep_the_go: PASS")
