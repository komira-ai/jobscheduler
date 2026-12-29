# =============================================================================
# test_cloud_refusals.mojo: what the scaler does with a cloud that says no or
# takes a machine back, against the elastic fake: a refusal for denial or a
# request that fits nothing starts the pool's cooldown and costs nothing; a
# refusal for capacity starts none and the request is asked again after
# `acquire_retry`; a preempted machine stops billing when it is taken and is
# replaced.
#
# The port of crates/js-scaler/tests/cloud_refusals.rs.
#
# Catches: a refusal that does not hold the pool back, one that holds it for
# ever, one that bills, a capacity refusal treated like a denial or retried in
# the very tick that read it, and a preempted machine that goes on being billed,
# is treated as a failed boot or is never released.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import RefusalCode
from js_elastic_fake import Bill, Billing, Call, Step
from js_scaler import Blocked, Phase, Settings
from js_scaler.fixtures import settings
from js_scaler.testing_cloud import PRICE, Sim, minutes, phase_text, pool_name


def _pool() -> Settings:
    var made = settings(pool_name())
    made.idle = minutes(5)
    return made^


def _held_for_the_cooldown(code: RefusalCode, blocked: Blocked) raises:
    var sim = Sim(_pool(), Billing.Lambda)
    var steps = List[Step]()
    steps.append(Step.Refuse(code))
    sim.fake.script(Call.Acquire, steps)
    sim.waiting = 1
    sim.run(2)
    assert_true(sim.is_blocked(blocked))
    assert_equal(sim.instances(), 0)
    sim.run(8)
    assert_true(sim.is_blocked(blocked))
    assert_equal(sim.acquires(), 1)
    assert_equal(sim.fake.launched(), 0)
    assert_true(sim.fake.bill() == Bill())
    sim.run(3)
    assert_equal(sim.acquires(), 2)
    assert_equal(sim.fake.launched(), 1)


# (ported)
def test_a_denial_or_shape_refusal_holds_the_pool_for_the_cooldown_and_bills_nothing() raises:
    _held_for_the_cooldown(RefusalCode.Denied, Blocked.Denied)
    _held_for_the_cooldown(RefusalCode.Shape, Blocked.Shape)


# (ported)
def test_a_capacity_refusal_is_retried_after_the_acquire_retry_interval() raises:
    var sim = Sim(_pool(), Billing.Lambda)
    var steps = List[Step]()
    steps.append(Step.Refuse(RefusalCode.Capacity))
    sim.fake.script(Call.Acquire, steps)
    sim.waiting = 1
    sim.run(2)
    assert_equal(sim.acquires(), 1)
    assert_true(not Bool(sim.blocked()))
    sim.run(2)
    assert_equal(sim.acquires(), 2)
    assert_equal(sim.fake.launched(), 1)
    assert_equal(sim.phase_text(), phase_text(Phase.Booting))


# (ported)
def test_a_preempted_machine_stops_billing_at_once_and_is_replaced() raises:
    var sim = Sim(_pool(), Billing.Lambda)
    sim.waiting = 1
    sim.run(6)
    assert_equal(sim.phase_text(), phase_text(Phase.Registered))
    var first = sim.fake.running()[0].copy()
    sim.fake.preempt(first)

    sim.run(4)
    assert_equal(sim.fake.launched(), 2)
    assert_equal(len(sim.fake.running()), 1)
    assert_true(sim.phase_at(0) == Phase.Gone)
    assert_equal(len(sim.gone_but_running()), 0)
    sim.run(120)
    var six_minutes = Bill(UInt128(PRICE) * 360000)
    assert_true(sim.fake.bill_of(first) == six_minutes)
    assert_true(sim.phase_at(1) == Phase.Registered)
    assert_equal(len(sim.unrecorded()), 0)


def main() raises:
    test_a_denial_or_shape_refusal_holds_the_pool_for_the_cooldown_and_bills_nothing()
    print("test_a_denial_or_shape_refusal_holds_the_pool_for_the_cooldown_and_bills_nothing: PASS")
    test_a_capacity_refusal_is_retried_after_the_acquire_retry_interval()
    print("test_a_capacity_refusal_is_retried_after_the_acquire_retry_interval: PASS")
    test_a_preempted_machine_stops_billing_at_once_and_is_replaced()
    print("test_a_preempted_machine_stops_billing_at_once_and_is_replaced: PASS")
