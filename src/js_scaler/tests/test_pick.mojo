# =============================================================================
# test_pick.mojo: the offer a launch takes is pass 2's (`js_sched.acquire.pick`),
# not the scaler's own choice; the caps, the share of the pool's provider and its
# `provider_limits` still bound it; and a request is asked about only when no
# free host and no machine on its way can serve it (`needs_acquire`).
#
# The port of crates/js-scaler/tests/pick.rs: all six tests.
#
# Catches: a scaler that still runs a choice of its own beside the pick, a picked
# offer that skips the caps, caps checked against an offer other than the one
# picked, any machine on its way holding back every acquire (or none), a gate
# that counts the hosts of one provider only or a free host that cannot serve the
# request, a share that is not read, compared with the wrong operator or counted
# only over earlier steps, and a second choice in `launchable` that reads none of
# the pool's limits.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_scaler import Blocked, Phase, Record, Settings, launchable
from js_scaler.fixtures import (
    GIB,
    SECOND,
    accel,
    at,
    demand,
    host,
    offer,
    record,
    request,
    settings,
)
from js_scaler.input import HostFacts, Waiting
from js_scaler.state import Action
from js_scaler.testing import Rig, acquires, kind_text, registered, shape, strings, with_shape
from js_types import AcceleratorNeed, Resources


def _allowing(allowed: List[String]) -> Settings:
    """Live settings of the pool "gpu" that may launch only the instance types
    `allowed`."""
    var made = settings("gpu")
    made.allowed_instance_types = Optional[List[String]](allowed.copy())
    return made^


def _acquired(actions: List[Action]) -> String:
    """The ids of the offers `actions` acquire, in order, joined with commas."""
    var ids = List[String]()
    for plan in acquires(actions):
        ids.append(plan.offer.id.copy())
    return String(",").join(ids)


def _counted(phase: Phase) raises -> Record:
    """A record of the pool "gpu" in `phase` whose machine is too small for any
    request, so it covers none and only counts."""
    var each = record(phase, 60, 0)
    each.offer.cpu_millis = 1000
    return each^


def _offers(var first: Offer, var second: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(first^)
    out.append(second^)
    return out^


def _waiting(*ids: String) raises -> List[Waiting]:
    var out = List[Waiting]()
    for id in ids:
        out.append(request(id))
    return out^


# (ported)
def test_the_scaler_no_longer_chooses() raises:
    var rig = Rig(settings("gpu"))
    var big = offer("a", 75)
    big.cpu_millis = 16000
    rig.input.pools[0].offers = _offers(big^, offer("b", 75))
    rig.input.waiting = _waiting("r1")
    assert_equal(_acquired(rig.tick(at(0))), "b")

    var dear = Rig(_allowing(strings("dear")))
    dear.input.pools[0].offers = _offers(offer("cheap", 60), offer("dear", 90))
    dear.input.waiting = _waiting("r1")
    var plan = acquires(dear.tick(at(0)))[0].copy()
    assert_equal(plan.offer.id, "dear")
    assert_equal(plan.offer.price_cents_per_hour.value(), 90)
    assert_equal(dear.record(0).price_cents_per_hour, 90)

    var none = Rig(_allowing(strings("elsewhere")))
    none.input.waiting = _waiting("r1")
    assert_equal(len(acquires(none.tick(at(0)))), 0)
    assert_equal(len(none.state.blocked), 0)
    assert_equal(len(none.state.records.instances), 0)
    assert_equal(len(acquires(none.tick(at(SECOND)))), 0)
    none.input.pools[0].settings.allowed_instance_types = Optional[List[String]](
        strings("a10")
    )
    assert_equal(_acquired(none.tick(at(2 * SECOND))), "a10")


# (ported)
def test_the_caps_still_apply_to_a_decided_offer() raises:
    var full_settings = _allowing(strings("dear"))
    full_settings.max_instances = 1
    var full = Rig(full_settings^)
    full.input.pools[0].offers = _offers(offer("cheap", 60), offer("dear", 90))
    full.state.records.instances = List[Record]()
    full.state.records.instances.append(_counted(Phase.Booting))
    full.input.waiting = _waiting("r1")
    assert_equal(len(acquires(full.tick(at(0)))), 0)
    assert_equal(full.state.blocked.get("gpu").value(), Blocked.MaxInstances)

    for which in range(2):
        var cap = UInt64(89 + which)
        var launched = which == 1
        var spend_settings = _allowing(strings("dear"))
        spend_settings.max_spend_per_hour = cap
        var rig = Rig(spend_settings^)
        rig.input.pools[0].offers = _offers(offer("cheap", 60), offer("dear", 90))
        rig.input.waiting = _waiting("r1")
        var actions = rig.tick(at(0))
        if launched:
            assert_equal(_acquired(actions), "dear", String("cap ", cap))
            assert_equal(len(rig.state.blocked), 0, String("cap ", cap))
        else:
            assert_equal(len(acquires(actions)), 0, String("cap ", cap))
            assert_equal(
                rig.state.blocked.get("gpu").value(),
                Blocked.MaxSpend,
                String("cap ", cap),
            )


# (ported)
def test_a_booting_machine_that_can_serve_suppresses_a_second_acquire() raises:
    var pair = offer("pair", 120)
    pair.accelerator = accel("nvidia-a10", 2)
    var arm = offer("arm", 60)
    arm.arch = String("aarch64")
    var limits = settings("gpu")
    limits.max_step = 5
    var rig = Rig(limits^)
    var catalog = List[Offer]()
    catalog.append(offer("a10", 60))
    catalog.append(pair^)
    catalog.append(arm^)
    rig.input.pools[0].offers = catalog^
    rig.input.waiting = _waiting("r1")
    assert_equal(_acquired(rig.tick(at(0))), "a10")
    assert_equal(len(acquires(rig.tick(at(SECOND)))), 0)
    assert_equal(len(acquires(rig.tick(at(2 * SECOND)))), 0)

    var two = request("r2")
    two.demand.resources = Resources.new(
        4000, 16 * GIB, 2, Optional[String]("nvidia-a10")
    )
    two.demand.accelerator = AcceleratorNeed.booked(two.demand.resources)
    var other_arch = request("r3")
    other_arch.demand.arch = Optional[String]("aarch64")
    var all = List[Waiting]()
    all.append(request("r1"))
    all.append(two^)
    all.append(other_arch^)
    rig.input.waiting = all^
    assert_equal(_acquired(rig.tick(at(3 * SECOND))), "pair,arm")
    assert_equal(rig.phase(0), Phase.Launching)


# (ported)
def test_a_free_machine_of_any_provider_suppresses_every_acquire() raises:
    for which in range(2):
        var busy = which == 1
        var rig = Rig(settings("gpu"))
        var catalog = List[Offer]()
        catalog.append(offer("cheap", 10))
        rig.input.pools[0].offers = catalog^
        var other = host("static-1", "gpu")
        other.busy = busy
        rig.input.hosts = List[HostFacts]()
        rig.input.hosts.append(other^)
        rig.input.waiting = _waiting("r1")
        var launched = _acquired(rig.tick(at(0)))
        if busy:
            assert_equal(launched, "cheap")
        else:
            assert_equal(launched, "")

    var rig = Rig(settings("gpu"))
    var catalog = List[Offer]()
    catalog.append(offer("cheap", 10))
    rig.input.pools[0].offers = catalog^
    var other_arch = host("static-2", "gpu")
    var changed = shape(other_arch)
    changed.arch = String("aarch64")
    with_shape(other_arch, changed^)
    rig.input.hosts = List[HostFacts]()
    rig.input.hosts.append(other_arch^)
    rig.input.waiting = _waiting("r1")
    assert_equal(_acquired(rig.tick(at(0))), "cheap")

    for which in range(2):
        var busy = which == 1
        var made = registered(settings("gpu"), "i-1", 2 * SECOND)
        made.rig.input.hosts[0].busy = busy
        made.rig.input.waiting = _waiting("r2")
        var launched = acquires(made.rig.tick(at(3 * SECOND)))
        assert_equal(len(launched), 1 if busy else 0, String("busy ", busy))
        assert_equal(made.rig.state.records.instances[0].name, made.plan.name)


# (ported)
def test_a_provider_at_its_share_launches_nothing() raises:
    var one = _shared(1)
    var rig = Rig(one^)
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(_counted(Phase.Booting))
    rig.input.waiting = _waiting("r1")
    assert_equal(len(acquires(rig.tick(at(0)))), 0)
    assert_equal(rig.state.blocked.get("gpu").value(), Blocked.MaxInstances)

    var two = Rig(_shared(2))
    two.state.records.instances = List[Record]()
    two.state.records.instances.append(_counted(Phase.Booting))
    two.input.waiting = _waiting("r1", "r2")
    var second_actions = two.tick(at(0))
    assert_equal(
        _acquired(second_actions),
        "a10",
        kind_text(second_actions),
    )
    assert_equal(two.state.blocked.get("gpu").value(), Blocked.MaxInstances)

    var three = Rig(_shared(2))
    three.input.waiting = _waiting("r1", "r2", "r3")
    assert_equal(_acquired(three.tick(at(0))), "a10,a10")
    assert_equal(three.state.blocked.get("gpu").value(), Blocked.MaxInstances)


def _shared(share: UInt32) -> Settings:
    var made = settings("gpu")
    made.provider_share = Optional[UInt32](share)
    made.max_step = 3
    return made^


def _can(rig: Rig) raises -> Bool:
    return launchable(rig.state, rig.input, at(3 * SECOND), demand())


# (ported)
def test_launchable_asks_the_same_pick() raises:
    assert_false(_can(Rig(_allowing(strings("elsewhere")))))
    assert_true(_can(Rig(_allowing(strings("a10")))))
    for which in range(2):
        var limit = UInt64(59 + which)
        var priced = settings("gpu")
        priced.max_price_cents_per_hour = Optional[UInt64](limit)
        assert_equal(_can(Rig(priced^)), which == 1, String("limit ", limit))

    var shared = settings("gpu")
    shared.provider_share = Optional[UInt32](1)
    var rig = Rig(shared.copy())
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(_counted(Phase.Booting))
    assert_false(_can(rig))
    var made = registered(shared^, "i-1", 2 * SECOND)
    assert_true(_can(made.rig))
    made.rig.input.hosts[0].busy = True
    assert_false(_can(made.rig))


def main() raises:
    test_the_scaler_no_longer_chooses()
    test_the_caps_still_apply_to_a_decided_offer()
    test_a_booting_machine_that_can_serve_suppresses_a_second_acquire()
    test_a_free_machine_of_any_provider_suppresses_every_acquire()
    test_a_provider_at_its_share_launches_nothing()
    test_launchable_asks_the_same_pick()
    print("test_pick: PASS")
