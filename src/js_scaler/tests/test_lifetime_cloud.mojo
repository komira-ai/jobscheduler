# =============================================================================
# test_lifetime_cloud.mojo: the lifetime every launch carries for the cloud to
# enforce, and `min_host_lifetime`, which keeps a short `idle` from turning every
# billed boot into a launch for nothing.
#
# The port of six tests of crates/js-scaler/tests/lifetime.rs. The
# `Cloud` of the Rust file is a struct here that bills one machine on its own
# books: from its launch to the earliest of now, the machine's termination and
# the end of the lifetime it was launched with, per started minute at the hourly
# price rounded up. It reads nothing the scaler computes.
#
# Catches: a lifetime that omits a term or is made up when a term is missing, a
# retry that builds its call without the lifetime, a minimum that is not applied
# or restarts the quiet count, a bill the lifetime does not bound, and a retire
# that cuts work or comes after the lifetime.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_scaler import MINUTE_NS, NS_PER_MS, Phase, Settings
from js_scaler.fixtures import HOUR, MINUTE, SECOND, at, request, settings

from js_scaler.state import AcquirePlan, Action
from js_scaler.testing import Rig, acquires, answered, deferred, registered, restart
from js_scaler.testing_lifetime import bounded
from js_types import HostMark


# (ported)
def test_a_launch_carries_the_lifetime_the_cloud_is_to_enforce() raises:
    assert_equal(bounded().lifetime().value(), (60 + 30 + 10 + 30 + 10) * MINUTE_NS)
    var no_age = bounded()
    no_age.max_age = Optional[UInt64]()
    assert_false(Bool(no_age.lifetime()))
    var no_ceiling = bounded()
    no_ceiling.max_lease_wall = Optional[UInt64]()
    assert_false(Bool(no_ceiling.lifetime()))

    var rig = Rig(bounded())
    rig.input.waiting.append(request("r1"))
    var plan = acquires(rig.tick(at(0)))[0].copy()
    assert_equal(plan.lifetime.value(), 140 * MINUTE_NS)

    var plain = Rig(settings("gpu"))
    plain.input.waiting.append(request("r1"))
    assert_false(Bool(acquires(plain.tick(at(0)))[0].lifetime))


# (ported)
def test_every_wait_of_a_retire_is_in_the_lifetime() raises:
    var base = bounded().lifetime().value()
    var more = 1 * 1_000_000_000
    var age = bounded()
    age.max_age = Optional[UInt64](60 * MINUTE_NS + UInt64(more))
    assert_equal(age.lifetime().value(), base + UInt64(more))
    var ceiling = bounded()
    ceiling.max_lease_wall = Optional[UInt64](30 * MINUTE_NS + UInt64(more))
    assert_equal(ceiling.lifetime().value(), base + UInt64(more))
    var prepare = bounded()
    prepare.prepare_timeout = 10 * MINUTE_NS + UInt64(more)
    assert_equal(prepare.lifetime().value(), base + UInt64(more))
    var hold = bounded()
    hold.unknown_hold = 30 * MINUTE_NS + UInt64(more)
    assert_equal(hold.lifetime().value(), base + UInt64(more))
    var margin = bounded()
    margin.lifetime_margin = 10 * MINUTE_NS + UInt64(more)
    assert_equal(margin.lifetime().value(), base + UInt64(more))


# (ported)
def test_a_retried_launch_carries_the_lifetime_after_a_restart() raises:
    var rig = Rig(bounded())
    rig.input.waiting.append(request("r1"))
    var plan = acquires(rig.tick(at(0)))[0].copy()
    rig.input.acquired.append(answered(plan, deferred(600)))
    _ = rig.tick(at(SECOND))
    assert_equal(rig.phase(0), Phase.Planned)

    var again = restart(rig, bounded())
    var retry = acquires(again.tick(at(601 * SECOND)))[0].copy()
    assert_true(retry.acquire == plan.acquire)
    assert_equal(retry.attempt, 1)
    assert_equal(retry.lifetime.value(), 140 * MINUTE_NS)


# (ported)
def test_a_short_idle_waits_for_the_minimum_lifetime() raises:
    var short = settings("gpu")
    short.idle = 1 * MINUTE_NS
    short.min_host_lifetime = 10 * MINUTE_NS
    var made = registered(short^, "i-1", 2 * SECOND)
    assert_equal(len(made.rig.tick(at(2 * MINUTE))), 0)
    assert_equal(len(made.rig.tick(at(10 * MINUTE - 1))), 0)
    var actions = made.rig.tick(at(10 * MINUTE))
    assert_true(actions[1] == Action.Drain(made.plan.name))
    assert_equal(made.rig.phase(0), Phase.Draining)


struct Cloud(Copyable, Movable):
    """What the cloud bills for one machine on its own books: from its launch
    to the earliest of now, the machine's termination and the end of the
    lifetime it was launched with, per started minute at the hourly price
    rounded up."""

    # When the machine was launched, in milliseconds.
    var launched: UInt64
    # The lifetime it was launched with, in milliseconds.
    var lifetime: Optional[UInt64]
    # When it was terminated, in milliseconds.
    var terminated: Optional[UInt64]
    # Its price in cents an hour.
    var price_per_hour: UInt64

    def __init__(out self, plan: AcquirePlan, at: UInt64):
        self.launched = at
        self.lifetime = Optional[UInt64]()
        if plan.lifetime:
            self.lifetime = Optional[UInt64](plan.lifetime.value() // NS_PER_MS)
        self.terminated = Optional[UInt64]()
        self.price_per_hour = plan.offer.price_cents_per_hour.value()

    def bill(self, until: UInt64) -> UInt64:
        var end = until
        if self.terminated and self.terminated.value() < end:
            end = self.terminated.value()
        if self.lifetime and self.launched + self.lifetime.value() < end:
            end = self.launched + self.lifetime.value()
        var minutes = (end - self.launched + MINUTE - 1) // MINUTE
        return (minutes * self.price_per_hour + 59) // 60


def _dead_server_bill(var limits: Settings, dead_hours: UInt64, mut life: Optional[UInt64]) raises -> UInt64:
    """Launches one machine, registers its host busy for good, lets the scaler
    take one step at ten minutes and then dies for `dead_hours` hours. Returns
    the cloud's bill at the end and sets `life` to the lifetime it enforced."""
    var made = registered(limits^, "i-1", 2 * SECOND)
    var cloud = Cloud(made.plan, 0)
    made.rig.input.hosts[0].busy = True
    _ = made.rig.tick(at(10 * MINUTE))
    life = cloud.lifetime
    return cloud.bill(10 * MINUTE + dead_hours * HOUR)


# (ported)
def test_a_cloud_that_enforces_the_lifetime_bills_a_dead_scaler_at_most_the_lifetime() raises:
    var life = Optional[UInt64]()
    var bill = _dead_server_bill(bounded(), 30, life)
    assert_equal(life.value(), 140 * MINUTE)
    assert_equal(bill, 140)

    var plain_life = Optional[UInt64]()
    var plain = _dead_server_bill(settings("gpu"), 30, plain_life)
    assert_false(Bool(plain_life))
    assert_true(plain > 1000, String(plain))


# (ported)
def test_a_retired_host_is_released_when_its_last_lease_ends_within_the_lifetime() raises:
    var made = registered(bounded(), "i-1", 2 * SECOND)
    var cloud = Cloud(made.plan, 0)
    var work_ends = 90 * MINUTE
    for minute in range(3, 151):
        var now = UInt64(minute) * MINUTE
        made.rig.input.hosts[0].busy = now < work_ends
        for action in made.rig.tick(at(now)):
            if action.is_kind(Action.RETIRE):
                made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
            elif action.is_kind(Action.RELEASE_HOST):
                made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
            elif action.is_kind(Action.RELEASE) and not cloud.terminated:
                cloud.terminated = Optional[UInt64](now)
    assert_true(Bool(cloud.terminated), "the host was released")
    var ended = cloud.terminated.value()
    assert_true(ended >= work_ends, String("released at ", ended, " before the work ended"))
    assert_true(ended <= 140 * MINUTE, String("released at ", ended, ", after the lifetime"))
    assert_true(cloud.bill(150 * MINUTE) <= 140)


def main() raises:
    test_a_launch_carries_the_lifetime_the_cloud_is_to_enforce()
    print("test_a_launch_carries_the_lifetime_the_cloud_is_to_enforce: PASS")
    test_every_wait_of_a_retire_is_in_the_lifetime()
    print("test_every_wait_of_a_retire_is_in_the_lifetime: PASS")
    test_a_retried_launch_carries_the_lifetime_after_a_restart()
    print("test_a_retried_launch_carries_the_lifetime_after_a_restart: PASS")
    test_a_short_idle_waits_for_the_minimum_lifetime()
    print("test_a_short_idle_waits_for_the_minimum_lifetime: PASS")
    test_a_cloud_that_enforces_the_lifetime_bills_a_dead_scaler_at_most_the_lifetime()
    print("test_a_cloud_that_enforces_the_lifetime_bills_a_dead_scaler_at_most_the_lifetime: PASS")
    test_a_retired_host_is_released_when_its_last_lease_ends_within_the_lifetime()
    print("test_a_retired_host_is_released_when_its_last_lease_ends_within_the_lifetime: PASS")
