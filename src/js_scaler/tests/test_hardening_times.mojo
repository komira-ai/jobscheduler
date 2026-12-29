# =============================================================================
# test_hardening_times.mojo: a price of zero is no price, and the silent and
# missing times survive a restart.
#
# The port of the last nine tests of crates/js-scaler/tests/hardening.rs. The
# boot hold, the stale runs and the host with no known shape are in
# test_hardening_hold.mojo.
#
# Catches: an offer priced at zero that passes both spend caps, an orphan priced
# at zero that is not counted at the hourly cap, a silent time that is not
# saved, a hold that restarts do not add up to, downtime counted into a hold,
# and a count that does not start at the first step of a restarted scaler.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held, HostRef, HostStatus, Offer
from js_scaler import Blocked, Phase, launchable
from js_scaler.fixtures import (
    HOUR,
    MINUTE,
    SECOND,
    at,
    demand,
    offer,
    request,
    settings,
)
from js_scaler.input import Waiting
from js_scaler.testing import (
    Registered,
    Rig,
    acquires,
    count,
    kind_text,
    only_saves,
    registered,
    restart,
)
from js_types import HostState


# (ported)
def test_an_offer_priced_zero_is_not_launched() raises:
    var only = Rig(settings("gpu"))
    only.input.pools[0].offers = List[Offer]()
    only.input.pools[0].offers.append(offer("a10", 0))
    only.input.waiting = List[Waiting]()
    only.input.waiting.append(request("r1"))
    assert_equal(len(acquires(only.tick(at(0)))), 0)
    assert_false(launchable(only.state, only.input, at(0), demand()))
    assert_true(only.state.blocked.get("gpu").value() == Blocked.Unpriced)

    var beside = Rig(settings("gpu"))
    beside.input.pools[0].offers = List[Offer]()
    beside.input.pools[0].offers.append(offer("free", 0))
    beside.input.pools[0].offers.append(offer("a10", 60))
    beside.input.waiting = List[Waiting]()
    beside.input.waiting.append(request("r1"))
    var plans = acquires(beside.tick(at(0)))
    assert_equal(len(plans), 1)
    assert_equal(plans[0].offer.id, "a10")
    assert_equal(plans[0].offer.price_cents_per_hour.value(), 60)
    assert_equal(len(beside.state.blocked), 0)


# (ported)
def test_a_request_that_fits_only_an_unpriced_offer_shows_the_pool_blocked() raises:
    var rig = Rig(settings("gpu"))
    var unpriced = offer("a10", 0)
    unpriced.price_cents_per_hour = Optional[UInt64]()
    rig.input.pools[0].offers = List[Offer]()
    rig.input.pools[0].offers.append(unpriced^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    assert_equal(len(acquires(rig.tick(at(0)))), 0)
    assert_true(rig.state.blocked.get("gpu").value() == Blocked.Unpriced)

    rig.input.pools[0].offers[0].available = False
    _ = rig.tick(at(SECOND))
    assert_equal(len(rig.state.blocked), 0)


# (ported)
def test_an_orphan_the_catalog_prices_at_zero_counts_at_the_hourly_cap() raises:
    var rig = Rig(settings("gpu"))
    rig.input.pools[0].offers = List[Offer]()
    rig.input.pools[0].offers.append(offer("a10", 0))
    var held = List[Held]()
    held.append(
        Held(
            id=HostRef("i-stray"),
            acquire=String("stray-launch"),
            name=Optional[String](),
            offer=String("a10"),
            zone=Optional[String]("z1"),
            status=HostStatus.Active(),
            ends_unix_seconds=Optional[UInt64](),
        )
    )
    rig.input.pools[0].held = Optional[List[Held]](held^)
    _ = rig.tick(at(0))
    assert_equal(rig.phase(0), Phase.Orphan)
    assert_equal(rig.record(0).price_cents_per_hour, 1000)


def _silent_registered() raises -> Registered:
    """A rig whose registered host is silent with its leases given up."""
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    made.rig.input.hosts[0].lease_given_up = True
    return made^


def _forgotten() raises -> Registered:
    """A rig whose registered host the registry then stops showing."""
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts.clear()
    return made^


# (ported)
def test_the_silent_time_is_saved_when_it_starts_and_when_it_ends() raises:
    var made = _silent_registered()
    var name = made.plan.name.copy()
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    assert_true(made.rig.state.records.silent_since.get(name).value() == at(3 * SECOND))
    assert_true(only_saves(made.rig.tick(at(10 * MINUTE))))
    assert_true(made.rig.state.records.silent_since.get(name).value() == at(3 * SECOND))

    made.rig.input.hosts[0].state = HostState.Live
    assert_equal(kind_text(made.rig.tick(at(20 * MINUTE))), "Save")
    assert_equal(len(made.rig.state.records.silent_since), 0)


def _write_at(mut rig: Rig, n: Int, now: UInt64) raises:
    """Makes the provider list a machine nobody launched, so that the step at
    `now` changes the records and writes them; the scaler's last write is then
    `now`. `n` tells the machines apart."""
    var held = Held(
        id=HostRef(String("stray-", n)),
        acquire=String(""),
        name=Optional[String](),
        offer=String("a10"),
        zone=Optional[String](),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )
    var all = rig.input.pools[0].held.value().copy()
    all.append(held^)
    rig.input.pools[0].held = Optional[List[Held]](all^)
    assert_equal(kind_text(rig.tick(at(now))), "Save")


# (ported)
def test_a_silent_host_is_released_when_the_time_seen_before_and_after_a_restart_adds_up() raises:
    var made = _silent_registered()
    var name = made.plan.name.copy()
    _ = made.rig.tick(at(3 * SECOND))
    _write_at(made.rig, 1, 14 * MINUTE)

    var second = restart(made.rig, settings("gpu"))
    var back = HOUR
    assert_equal(count(second.tick(at(back)), "Drain"), 0)
    var seen = 14 * MINUTE - 3 * SECOND
    var last = back + 30 * MINUTE - seen
    assert_true(second.state.silent.get(name).value() == at(back - seen))
    assert_true(only_saves(second.tick(at(last - 1))))
    var actions = second.tick(at(last))
    assert_equal(kind_text(actions), "Save,Drain,ReleaseHost")


# (ported)
def test_a_missing_host_is_released_when_the_time_seen_before_and_after_a_restart_adds_up() raises:
    var made = _forgotten()
    var name = made.plan.name.copy()
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    assert_true(made.rig.state.records.missing_since.get(name).value() == at(3 * SECOND))
    _write_at(made.rig, 1, 14 * MINUTE)

    var second = restart(made.rig, settings("gpu"))
    second.input.registry_complete = False
    var back = HOUR
    assert_equal(count(second.tick(at(back)), "Release"), 0)
    var seen = 14 * MINUTE - 3 * SECOND
    assert_true(second.state.records.missing_since.get(name).value() == at(back - seen))
    second.input.registry_complete = True
    var last = back + 30 * MINUTE - seen
    assert_equal(count(second.tick(at(last - 1)), "Release"), 0)
    var actions = second.tick(at(last))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(second.phase(0), Phase.Releasing)


# (ported)
def test_the_hold_is_reached_by_time_seen_across_several_restarts() raises:
    var made = _silent_registered()
    _ = made.rig.tick(at(3 * SECOND))
    _write_at(made.rig, 1, 10 * MINUTE)

    var second = restart(made.rig, settings("gpu"))
    assert_equal(count(second.tick(at(3 * HOUR)), "Drain"), 0)
    _write_at(second, 2, 3 * HOUR + 10 * MINUTE)

    var third = restart(second, settings("gpu"))
    assert_equal(count(third.tick(at(9 * HOUR)), "Drain"), 0)
    var seen = 2 * (10 * MINUTE) - 3 * SECOND
    var last = 9 * HOUR + 30 * MINUTE - seen
    assert_true(only_saves(third.tick(at(last - 1))))
    var actions = third.tick(at(last))
    assert_equal(kind_text(actions), "Save,Drain,ReleaseHost")


# (ported)
def test_downtime_alone_never_reaches_the_hold() raises:
    var made = _silent_registered()
    _ = made.rig.tick(at(3 * SECOND))
    var rig = restart(made.rig, settings("gpu"))
    for n in range(1, 11):
        var actions = rig.tick(at(3 * SECOND + UInt64(n) * 40 * MINUTE))
        assert_equal(count(actions, "Drain") + count(actions, "ReleaseHost"), 0)
        assert_equal(rig.phase(0), Phase.Registered)
        rig = restart(rig, settings("gpu"))


# (ported)
def test_a_host_first_seen_missing_after_a_restart_starts_its_count_there() raises:
    var made = _forgotten()
    var second = restart(made.rig, settings("gpu"))
    assert_equal(count(second.tick(at(2 * HOUR)), "Release"), 0)
    var actions = second.tick(at(2 * HOUR + 30 * MINUTE))
    assert_equal(count(actions, "Release"), 1)


def main() raises:
    test_an_offer_priced_zero_is_not_launched()
    print("test_an_offer_priced_zero_is_not_launched: PASS")
    test_a_request_that_fits_only_an_unpriced_offer_shows_the_pool_blocked()
    print("test_a_request_that_fits_only_an_unpriced_offer_shows_the_pool_blocked: PASS")
    test_an_orphan_the_catalog_prices_at_zero_counts_at_the_hourly_cap()
    print("test_an_orphan_the_catalog_prices_at_zero_counts_at_the_hourly_cap: PASS")
    test_the_silent_time_is_saved_when_it_starts_and_when_it_ends()
    print("test_the_silent_time_is_saved_when_it_starts_and_when_it_ends: PASS")
    test_a_silent_host_is_released_when_the_time_seen_before_and_after_a_restart_adds_up()
    print("test_a_silent_host_is_released_when_the_time_seen_before_and_after_a_restart_adds_up: PASS")
    test_a_missing_host_is_released_when_the_time_seen_before_and_after_a_restart_adds_up()
    print("test_a_missing_host_is_released_when_the_time_seen_before_and_after_a_restart_adds_up: PASS")
    test_the_hold_is_reached_by_time_seen_across_several_restarts()
    print("test_the_hold_is_reached_by_time_seen_across_several_restarts: PASS")
    test_downtime_alone_never_reaches_the_hold()
    print("test_downtime_alone_never_reaches_the_hold: PASS")
    test_a_host_first_seen_missing_after_a_restart_starts_its_count_there()
    print("test_a_host_first_seen_missing_after_a_restart_starts_its_count_there: PASS")
