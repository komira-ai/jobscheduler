# =============================================================================
# test_demand.mojo: which waiting requests get a machine: what covers a request,
# what does not, the choice among offers, and the refusal of an offer of another
# platform.
#
# The port of crates/js-scaler/tests/demand.rs: all eighteen tests. The tables of
# changes to a host or a stored offer, whose Rust rows hold a function, are
# numbered changes here; `State`'s equality, which the first test uses, is
# defined by `State.__eq__`.
#
# Catches: an acquire not preceded by its records, a step that reads anything
# but its arguments, a second machine for one request, a cap checked against the
# records of earlier steps only, repeated acquire ids or names, a machine bought
# for a request that already has a host coming, a launch for a request a free
# host can serve, a free host counted that cannot serve, a machine credited to a
# request it cannot serve, a wrong choice among offers, a lost ISA level, a
# nearest miss that leaves the ISA level out of its order, answers matched to the
# wrong pool's record, a panic on a pool name that is not an id, and a plan pool
# that launches.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Dimension, Held, Offer
from js_scaler import (
    AcquireResult,
    Action,
    Blocked,
    Health,
    LaunchMode,
    Phase,
    Record,
    Settings,
    State,
    StoredOffer,
    step,
)
from js_scaler.fixtures import (
    GIB,
    SECOND,
    accel,
    at,
    draw,
    draw_text,
    host,
    offer,
    pool,
    request,
    reserved,
    settings,
)
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import (
    Rig,
    accepted,
    acquires,
    answered,
    kind_text,
    shape,
    stranger,
    with_shape,
)
from js_types import AcceleratorNeed, ExecMode, HostMark, HostState, IsaLevel, RequestId, Resources


def _id(text: String) raises -> RequestId:
    return RequestId.new(text)


def _waiting(*ids: String) raises -> List[Waiting]:
    var out = List[Waiting]()
    for id in ids:
        out.append(request(id))
    return out^


def _offers(*all: Offer) -> List[Offer]:
    var out = List[Offer]()
    for each in all:
        out.append(each.copy())
    return out^


def _hosts(var one: HostFacts) -> List[HostFacts]:
    var out = List[HostFacts]()
    out.append(one^)
    return out^


def _miss(rig: Rig, name: String) raises -> Optional[Dimension]:
    return rig.state.no_offer.get(_id(name))


# (ported)
def test_one_waiting_request_gets_one_launch_in_the_order_record_acquire() raises:
    var rig = Rig(settings("gpu"))
    rig.input.waiting = _waiting("r1")
    rig.input.entropy = List[List[UInt8]]()
    rig.input.entropy.append(draw(1))
    var again = step(State(), rig.input, at(0))
    var actions = rig.tick(at(0))
    assert_true(actions == again.actions)
    assert_true(rig.state == again.state)
    assert_equal(kind_text(actions), "Save,Acquire")
    var plan = acquires(actions)[0].copy()
    assert_equal(plan.pool, "gpu")
    assert_equal(plan.offer.id, "a10")
    assert_equal(plan.offer.price_cents_per_hour.value(), 60)
    assert_true(actions[0] == Action.Save(rig.state.records.copy()))
    assert_equal(plan.acquire.as_str(), String("gpu-", draw_text(1)))
    assert_equal(rig.phase(0), Phase.Launching)
    assert_equal(rig.record(0).price_cents_per_hour, 60)
    assert_true(rig.record(0).launched_at == at(0))
    assert_false(Bool(rig.record(0).token_expires))


# (ported)
def test_a_repeated_step_does_not_launch_again() raises:
    var rig = Rig(settings("gpu"))
    rig.input.waiting = _waiting("r1")
    _ = rig.tick(at(0))
    for step_at in range(5, 20, 5):
        assert_equal(len(rig.tick(at(UInt64(step_at) * SECOND))), 0)
    assert_equal(len(rig.state.records.instances), 1)
    assert_equal(rig.state.refused, 0)


# (ported)
def test_a_hundred_requests_never_exceed_the_instance_cap() raises:
    for which in range(2):
        var max_step = 100 if which == 0 else 1
        var limits = settings("gpu")
        limits.max_instances = 3
        limits.max_step = max_step
        var rig = Rig(limits^)
        rig.input.waiting = List[Waiting]()
        for n in range(100):
            rig.input.waiting.append(request(String("r", n)))
        var launched = 0
        for step_at in range(8):
            launched += len(acquires(rig.tick(at(UInt64(step_at) * 5 * SECOND))))
        assert_equal(launched, 3, String("max_step ", max_step))
        assert_equal(len(rig.state.records.instances), 3)
        assert_equal(rig.state.blocked.get("gpu").value(), Blocked.MaxInstances)


# (ported)
def test_every_launch_has_its_own_acquire_id_and_name() raises:
    var limits = settings("gpu")
    limits.max_step = 3
    var rig = Rig(limits^)
    rig.input.waiting = _waiting("r1", "r2", "r3")
    var plans = acquires(rig.tick(at(0)))
    assert_equal(len(plans), 3)
    for i in range(3):
        assert_true(plans[i].acquire.as_str().startswith("gpu-"))
        for j in range(i + 1, 3):
            assert_true(plans[i].acquire != plans[j].acquire)
            assert_true(plans[i].name != plans[j].name)


# (ported)
def test_a_reserved_request_is_covered_until_the_reservation_is_given_up() raises:
    var rig = Rig(settings("gpu"))
    var busy = host("h1", "gpu")
    busy.busy = True
    busy.mark = Optional[HostMark](HostMark.Reserved)
    rig.input.hosts = _hosts(busy^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(reserved("r1", "h1"))
    assert_equal(len(acquires(rig.tick(at(0)))), 0)

    rig.input.hosts[0].mark = Optional[HostMark]()
    rig.input.waiting = _waiting("r1")
    assert_equal(len(acquires(rig.tick(at(5 * SECOND)))), 1)

    var limits = settings("gpu")
    limits.max_step = 5
    var two = Rig(limits^)
    two.input.waiting = List[Waiting]()
    two.input.waiting.append(reserved("r1", "h1"))
    two.input.waiting.append(request("r2"))
    assert_equal(len(acquires(two.tick(at(0)))), 1)


# (ported)
def test_a_free_host_covers_one_request() raises:
    var limits = settings("gpu")
    limits.max_step = 5
    var rig = Rig(limits^)
    rig.input.hosts = _hosts(host("h1", "gpu"))
    rig.input.waiting = _waiting("r1")
    assert_equal(len(acquires(rig.tick(at(0)))), 0)

    rig.input.waiting = _waiting("r1", "r2")
    assert_equal(len(acquires(rig.tick(at(5 * SECOND)))), 1)

    var assigned = host("h2", "gpu")
    assigned.mark = Optional[HostMark](HostMark.Reserved)
    rig.input.hosts = _hosts(assigned^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(reserved("r3", "h2"))
    assert_equal(len(acquires(rig.tick(at(10 * SECOND)))), 0)


def _break_host(mut broken: HostFacts, code: Int) raises:
    """The change `code` to a host: 0 busy, 1 marked held, 2 lost, 3 of another
    pool, 4 too small, 5 of another operating system, 6 of another
    architecture."""
    var made = shape(broken)
    if code == 0:
        broken.busy = True
    elif code == 1:
        broken.mark = Optional[HostMark](HostMark.Held)
    elif code == 2:
        broken.state = HostState.Lost
    elif code == 3:
        broken.pool = String("other")
    elif code == 4:
        made.cpu_millis = 1000
    elif code == 5:
        made.os = String("macos")
    else:
        made.arch = String("aarch64")
    with_shape(broken, made^)


# (ported)
def test_a_host_that_cannot_serve_does_not_cover() raises:
    for code in range(7):
        var rig = Rig(settings("gpu"))
        var broken = host("h1", "gpu")
        _break_host(broken, code)
        rig.input.hosts = _hosts(broken^)
        rig.input.waiting = _waiting("r1")
        assert_equal(len(acquires(rig.tick(at(0)))), 1, String("code ", code))


def _big_request(id: String) raises -> Waiting:
    var big = request(id)
    big.demand.resources = Resources.new(
        4000, 16 * GIB, 2, Optional[String]("nvidia-a10")
    )
    big.demand.accelerator = AcceleratorNeed.booked(big.demand.resources)
    return big^


# (ported)
def test_a_machine_on_its_way_covers_one_request_that_fits() raises:
    var limits = settings("gpu")
    limits.max_step = 5
    var rig = Rig(limits^)
    rig.input.waiting = _waiting("r1")
    _ = rig.tick(at(0))
    rig.input.waiting = _waiting("r1", "r2")
    assert_equal(len(acquires(rig.tick(at(5 * SECOND)))), 1)

    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(_big_request("r3"))
    assert_equal(len(acquires(rig.tick(at(10 * SECOND)))), 0)
    assert_true(_miss(rig, "r3").value() == Dimension.AcceleratorCount)


# (ported)
def test_a_machine_on_its_way_of_another_platform_does_not_cover() raises:
    for code in range(2):
        var rig = Rig(settings("gpu"))
        rig.input.waiting = _waiting("r1")
        assert_equal(len(acquires(rig.tick(at(0)))), 1)
        if code == 0:
            rig.state.records.instances[0].offer.os = String("macos")
        else:
            rig.state.records.instances[0].offer.arch = String("aarch64")
        assert_equal(len(acquires(rig.tick(at(5 * SECOND)))), 1)


def _in_zone(zone: String, var made: Offer) -> Offer:
    made.zone = Optional[String](zone.copy())
    return made^


# (ported)
def test_the_cheapest_fitting_offer_is_chosen_then_gpus_id_and_zone() raises:
    var two_gpus = offer("a", 75)
    two_gpus.accelerator = accel("nvidia-a10", 2)
    var gone = offer("gone", 10)
    gone.available = False
    var free = offer("free", 10)
    free.price_cents_per_hour = Optional[UInt64]()
    var catalogs = List[List[Offer]]()
    catalogs.append(_offers(offer("pricey", 90), offer("cheap", 60)))
    catalogs.append(_offers(two_gpus, offer("z", 75)))
    catalogs.append(_offers(offer("b", 75), offer("a", 75)))
    catalogs.append(_offers(_in_zone("z2", offer("a", 75)), _in_zone("z1", offer("a", 75))))
    catalogs.append(_offers(gone, free, offer("real", 90)))
    var expected = List[String]()
    expected.append("cheap")
    expected.append("z")
    expected.append("a")
    expected.append("a")
    expected.append("real")
    for which in range(5):
        var rig = Rig(settings("gpu"))
        rig.input.pools[0].offers = catalogs[which].copy()
        rig.input.waiting = _waiting("r1")
        var plan = acquires(rig.tick(at(0)))[0].copy()
        assert_equal(plan.offer.id, expected[which])
        assert_equal(plan.offer.zone.value(), "z1")


# (ported)
def test_offers_that_fit_but_cannot_be_chosen_leave_the_request_waiting() raises:
    var rig = Rig(settings("gpu"))
    var gone = offer("gone", 10)
    gone.available = False
    var free = offer("free", 10)
    free.price_cents_per_hour = Optional[UInt64]()
    rig.input.pools[0].offers = _offers(gone, free)
    rig.input.waiting = _waiting("r1")
    assert_equal(len(rig.tick(at(0))), 0)
    assert_equal(len(rig.state.no_offer), 0)
    assert_equal(rig.state.blocked.get("gpu").value(), Blocked.Unpriced)


# (ported)
def test_an_offer_of_another_platform_is_refused_and_the_miss_is_named() raises:
    var macos = offer("m", 60)
    macos.os = String("macos")
    var arm = offer("arm", 60)
    arm.arch = String("aarch64")
    var sandbox = offer("sb", 60)
    sandbox.exec = ExecMode.SandboxExec
    var catalogs = List[List[Offer]]()
    catalogs.append(_offers(macos))
    catalogs.append(_offers(arm))
    catalogs.append(_offers(macos, arm))
    catalogs.append(_offers(sandbox))
    catalogs.append(List[Offer]())
    var misses = List[Optional[Dimension]]()
    misses.append(Optional[Dimension](Dimension.Os))
    misses.append(Optional[Dimension](Dimension.Arch))
    misses.append(Optional[Dimension](Dimension.Arch))
    misses.append(Optional[Dimension](Dimension.Exec))
    misses.append(Optional[Dimension]())
    for which in range(5):
        var rig = Rig(settings("gpu"))
        rig.input.pools[0].offers = catalogs[which].copy()
        rig.input.waiting = _waiting("r1")
        assert_equal(len(rig.tick(at(0))), 0)
        var found = _miss(rig, "r1")
        if misses[which]:
            assert_true(Bool(found) and found.value() == misses[which].value())
        else:
            assert_false(Bool(found))
        assert_equal(len(rig.state.records.instances), 0)


# (ported)
def test_a_machine_on_its_way_with_a_stated_level_covers_its_request() raises:
    var level = IsaLevel.parse("x86-64-v3")
    var rig = Rig(settings("gpu"))
    var stated = offer("a10", 60)
    stated.isa_level = Optional[IsaLevel](level.copy())
    rig.input.pools[0].offers = _offers(stated)
    var wanting = request("r1")
    wanting.demand.isa_level = Optional[IsaLevel](level^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(wanting^)
    assert_equal(len(acquires(rig.tick(at(0)))), 1)
    for step_at in range(5, 20, 5):
        assert_equal(len(acquires(rig.tick(at(UInt64(step_at) * SECOND)))), 0)
    assert_equal(len(rig.state.records.instances), 1)
    assert_false(Bool(_miss(rig, "r1")))


# (ported)
def test_the_nearest_miss_counts_the_isa_level_after_the_architecture() raises:
    var low = offer("low", 60)
    low.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v2"))
    var arm = offer("arm", 60)
    arm.arch = String("arm64")
    arm.isa_level = Optional[IsaLevel](IsaLevel.parse("armv8.4-a"))
    var sandbox = offer("sb", 60)
    sandbox.exec = ExecMode.SandboxExec
    sandbox.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v4"))
    var catalogs = List[List[Offer]]()
    catalogs.append(_offers(low))
    catalogs.append(_offers(arm, low))
    catalogs.append(_offers(low, sandbox))
    var misses = List[Dimension]()
    misses.append(Dimension.IsaLevel)
    misses.append(Dimension.IsaLevel)
    misses.append(Dimension.Exec)
    for which in range(3):
        var rig = Rig(settings("gpu"))
        rig.input.pools[0].offers = catalogs[which].copy()
        var wanting = request("r1")
        wanting.demand.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v3"))
        rig.input.waiting = List[Waiting]()
        rig.input.waiting.append(wanting^)
        assert_equal(len(rig.tick(at(0))), 0)
        assert_true(_miss(rig, "r1").value() == misses[which])


def _two_pools(var first: Settings) raises -> Rig:
    var rig = Rig(first^)
    rig.input.pools.append(pool(settings("second")))
    return rig^


# (ported)
def test_a_request_falls_through_to_the_next_pool_and_answers_find_their_own_record() raises:
    var no_fit = _two_pools(settings("first"))
    var macos = offer("m", 60)
    macos.os = String("macos")
    no_fit.input.pools[0].offers = _offers(macos)
    no_fit.input.waiting = _waiting("r1")
    assert_equal(acquires(no_fit.tick(at(0)))[0].pool, "second")

    var failing = _two_pools(settings("first"))
    failing.input.pools[0].health = Health.Unavailable
    failing.input.waiting = _waiting("r1")
    assert_equal(acquires(failing.tick(at(0)))[0].pool, "second")
    assert_equal(failing.state.blocked.get("first").value(), Blocked.Unavailable)

    var zero = settings("first")
    zero.max_instances = 0
    var full = _two_pools(zero^)
    full.input.waiting = _waiting("r1")
    assert_equal(acquires(full.tick(at(0)))[0].pool, "second")
    assert_equal(full.state.blocked.get("first").value(), Blocked.MaxInstances)

    var both = _two_pools(settings("first"))
    both.input.waiting = _waiting("r1", "r2")
    var plans = acquires(both.tick(at(0)))
    assert_equal(len(plans), 2)
    both.input.acquired.append(accepted(plans[0], "i-first"))
    both.input.acquired.append(accepted(plans[1], "i-second"))
    both.input.acquired.append(answered(plans[0], Acquired.Unknown()))
    both.input.acquired.append(
        AcquireResult(
            acquire=stranger(), attempt=0, answer=Acquired.Unknown()
        )
    )
    _ = both.tick(at(SECOND))
    assert_equal(both.state.records.instances[0].cloud_id.value(), "i-first")
    assert_equal(both.state.records.instances[1].cloud_id.value(), "i-second")
    assert_equal(both.phase(0), Phase.Booting)
    assert_equal(both.phase(1), Phase.Booting)
    assert_equal(both.state.refused, 1)


# (ported)
def test_a_pool_name_that_is_not_an_id_launches_nothing() raises:
    var rig = Rig(settings("not a pool"))
    rig.input.waiting = _waiting("r1")
    assert_equal(len(rig.tick(at(0))), 0)
    assert_equal(rig.state.blocked.get("not a pool").value(), Blocked.PoolName)
    assert_equal(len(rig.state.records.instances), 0)


# (ported)
def test_a_plan_pool_shows_its_launches_and_makes_none() raises:
    var limits = settings("gpu")
    limits.launch = LaunchMode.Plan
    limits.max_instances = 1
    limits.max_step = 5
    var rig = Rig(limits^)
    rig.input.waiting = _waiting("r1", "r2")
    assert_equal(len(rig.tick(at(0))), 0)
    assert_equal(len(rig.state.records.instances), 0)
    assert_equal(rig.state.blocked.get("gpu").value(), Blocked.Plan)
    assert_equal(len(rig.state.plan), 1)
    assert_true(rig.state.plan[0].request == _id("r1"))
    assert_equal(rig.state.plan[0].offer, "a10")
    assert_equal(rig.state.plan[0].price_cents_per_hour, 60)
    assert_equal(rig.state.plan[0].pool, "gpu")
    assert_equal(rig.state.plan[0].zone.value(), "z1")


# (ported)
def test_a_pool_that_is_not_ready_launches_nothing() raises:
    var healths = List[Health]()
    healths.append(Health.Checking)
    healths.append(Health.Unavailable)
    healths.append(Health.Available)
    healths.append(Health.Unavailable)
    var listed_ok: List[Bool] = [True, True, False, False]
    var expected = List[Blocked]()
    expected.append(Blocked.Checking)
    expected.append(Blocked.Unavailable)
    expected.append(Blocked.ListFailed)
    expected.append(Blocked.Unavailable)
    for which in range(4):
        var rig = Rig(settings("gpu"))
        rig.input.pools[0].health = healths[which]
        if not listed_ok[which]:
            rig.input.pools[0].held = Optional[List[Held]]()
        rig.input.waiting = _waiting("r1")
        assert_equal(len(rig.tick(at(0))), 0)
        assert_equal(rig.state.blocked.get("gpu").value(), expected[which])


def main() raises:
    test_one_waiting_request_gets_one_launch_in_the_order_record_acquire()
    test_a_repeated_step_does_not_launch_again()
    test_a_hundred_requests_never_exceed_the_instance_cap()
    test_every_launch_has_its_own_acquire_id_and_name()
    test_a_reserved_request_is_covered_until_the_reservation_is_given_up()
    test_a_free_host_covers_one_request()
    test_a_host_that_cannot_serve_does_not_cover()
    test_a_machine_on_its_way_covers_one_request_that_fits()
    test_a_machine_on_its_way_of_another_platform_does_not_cover()
    test_the_cheapest_fitting_offer_is_chosen_then_gpus_id_and_zone()
    test_offers_that_fit_but_cannot_be_chosen_leave_the_request_waiting()
    test_an_offer_of_another_platform_is_refused_and_the_miss_is_named()
    test_a_machine_on_its_way_with_a_stated_level_covers_its_request()
    test_the_nearest_miss_counts_the_isa_level_after_the_architecture()
    test_a_request_falls_through_to_the_next_pool_and_answers_find_their_own_record()
    test_a_pool_name_that_is_not_an_id_launches_nothing()
    test_a_plan_pool_shows_its_launches_and_makes_none()
    test_a_pool_that_is_not_ready_launches_nothing()
    print("test_demand: PASS")
