# =============================================================================
# test_acquire_limits.mojo: what `pick` leaves out and why: offers with no
# price, the share of a provider and the total of the pool, the flags that bar
# a provider, and the limits of the pool on instance types and price.
#
# The port of the tests of crates/js-sched/tests/acquire.rs that read the
# limits (`an_unpriced_offer_is_dropped`, `max_machines_share_is_respected`,
# `a_disabled_cooling_or_braked_provider_is_passed_over`,
# `pool_limits_filter_offers`), and a test of the pass-over of an offer that
# could not have served.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Demand, Offer, PriceUnit, Purchase
from js_sched.acquire import (
    AcquireDecision,
    AcquireInput,
    Picked,
    ProviderView,
    Skip,
    SkipReason,
    Waiting,
    pick,
)
from js_types import (
    Accelerator,
    AcceleratorNeed,
    ExecMode,
    JobNetwork,
    Model,
    ProviderId,
    Resources,
    accelerator_of,
)

comptime GIB: UInt64 = 1 << 30


def _demand() raises -> Demand:
    """A demand for four cores and 16 GiB, with no accelerator."""
    return Demand(
        resources=Resources.new(UInt64(4000), UInt64(16) * GIB, UInt64(0), None),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _asking(name: String, count: UInt32) raises -> Demand:
    """A demand for `count` accelerators of the model `name`."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse(name))
    need.count = count
    var wanted = _demand()
    wanted.accelerator = Optional[AcceleratorNeed](need^)
    return wanted^


def _offer(id: String, price: Optional[UInt64]) -> Offer:
    """An available Linux offer `id` in `zone-a` of eight cores, 32 GiB and 100
    GiB of disk, with no accelerator and no purchase option, at `price` cents an
    hour."""
    return Offer(
        id=id,
        zone=Optional[String]("zone-a"),
        cpu_millis=UInt64(8000),
        memory_bytes=UInt64(32) * GIB,
        disk_bytes=UInt64(100) * GIB,
        accelerator=None,
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=price,
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _p(cents: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](cents)


def _with_accelerators(
    var offer: Offer, spelling: String, count: UInt32
) raises -> Offer:
    """`offer` with `count` accelerators spelt `spelling`."""
    offer.accelerator = Optional[Accelerator](
        accelerator_of(Model.parse(spelling), count, Optional[UInt64]())
    )
    return offer^


def _spot(var offer: Offer) -> Offer:
    offer.purchase = Optional[Purchase](Purchase.Spot())
    return offer^


def _on_demand(var offer: Offer) -> Offer:
    offer.purchase = Optional[Purchase](Purchase.OnDemand())
    return offer^


def _in_zone(var offer: Offer, zone: String) -> Offer:
    offer.zone = Optional[String](zone)
    return offer^


def _id(name: String) raises -> ProviderId:
    return ProviderId.new(name)


def _one(var a: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(a^)
    return out^


def _two(var a: Offer, var b: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(a^)
    out.append(b^)
    return out^


def _three(var a: Offer, var b: Offer, var c: Offer) -> List[Offer]:
    var out = List[Offer]()
    out.append(a^)
    out.append(b^)
    out.append(c^)
    return out^


def _provider(name: String, offers: List[Offer]) raises -> ProviderView:
    """The provider `name` with `offers`: enabled, not cooling down, not braked,
    holding no machine, with no share of its own and no purchase order."""
    return ProviderView(_id(name), offers.copy())


def _views(var a: ProviderView) -> List[ProviderView]:
    var out = List[ProviderView]()
    out.append(a^)
    return out^


def _views2(var a: ProviderView, var b: ProviderView) -> List[ProviderView]:
    var out = List[ProviderView]()
    out.append(a^)
    out.append(b^)
    return out^


def _input(demand: Demand, var providers: List[ProviderView]) -> AcquireInput:
    """The input for `demand` over `providers`, with no pool limit and no
    machine held."""
    return AcquireInput(demand.copy(), providers^)


def _got(picked: Picked) -> String:
    """The provider, the offer id and the zone `picked` acquires from, or
    `wait`."""
    if not picked.decision.is_acquire():
        return String("wait")
    var zone = String("-")
    if picked.decision.offer.value().zone:
        zone = picked.decision.offer.value().zone.value()
    return String(
        picked.decision.provider.value(),
        "/",
        picked.decision.offer.value().id,
        "/",
        zone,
    )


def _skip(name: String, why: SkipReason) raises -> Skip:
    """The skip of the provider `name` for `why`."""
    return Skip(_id(name), why)


def _show(skips: List[Skip]) -> String:
    var out = String("[")
    for each in skips:
        out += String(each, ";")
    return out + "]"


def _check_skips(got: List[Skip], *expected: Skip) raises:
    """Asserts `got` is exactly `expected`, in order."""
    var want = List[Skip]()
    for each in expected:
        want.append(each.copy())
    assert_equal(_show(got), _show(want))


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


def _check_wait(picked: Picked, waiting: Waiting) raises:
    assert_true(picked.decision == AcquireDecision.Wait(waiting))


def test_an_unpriced_offer_is_dropped() raises:
    """(ported) An offer with no price and one with a price of zero, both fitting and available, are never acquired although they would be the cheapest; when they are a provider's only fitting offers the decision is `Wait(Unpriced)` (also when a later provider has no offer at all), while a later provider's priced offer is still acquired; and an unpriced offer that would not serve anyway (it does not fit, or is unavailable), or that belongs to a provider passed over before its offers are looked at, leaves the decision `Wait(NoOffer)`. Catches a missing price sorted as zero, and a `Wait(Unpriced)` reported for an offer that could not have served."""
    var job = _demand()
    var unpriced = _two(_offer("no-price", _none()), _offer("zero-price", _p(0)))
    var catalog = unpriced.copy()
    catalog.append(_offer("priced", _p(500)))
    var providers = _views(_provider("cloud", catalog))
    assert_equal(_got(pick(_input(job, providers^))), "cloud/priced/zone-a")

    var both = _views2(
        _provider("cloud", unpriced), _provider("empty", List[Offer]())
    )
    var picked = pick(_input(job, both^))
    _check_wait(picked, Waiting.Unpriced)
    _check_skips(
        picked.skips,
        _skip("cloud", SkipReason.NoUsableOffer),
        _skip("empty", SkipReason.NoUsableOffer),
    )

    var later = _views2(
        _provider("cloud", unpriced),
        _provider("later", _one(_offer("later", _p(700)))),
    )
    var after = pick(_input(job, later^))
    assert_equal(_got(after), "later/later/zone-a")
    _check_skips(after.skips, _skip("cloud", SkipReason.NoUsableOffer))

    var too_small = _offer("too-small", _none())
    too_small.cpu_millis = 1000
    var gone = _offer("gone", _none())
    gone.available = False
    var catalogs = _two(too_small^, gone^)
    for index in range(2):
        var only = _views(_provider("cloud", _one(catalogs[index].copy())))
        var wait = pick(_input(job, only^))
        _check_wait(wait, Waiting.NoOffer)
        _check_skips(wait.skips, _skip("cloud", SkipReason.NoUsableOffer))
    var braked = _views(
        ProviderView(_id("cloud"), unpriced.copy(), braked=True)
    )
    _check_wait(pick(_input(job, braked^)), Waiting.NoOffer)


def _a(machines: UInt32, share: UInt32) raises -> ProviderView:
    return ProviderView(
        _id("a"),
        _one(_offer("a-offer", _p(10))),
        max_machines=Optional[UInt32](share),
        machines=machines,
    )


def _b() raises -> ProviderView:
    return ProviderView(
        _id("b"),
        _one(_offer("b-offer", _p(90))),
        max_machines=Optional[UInt32](UInt32(10)),
        machines=UInt32(3),
    )


def test_max_machines_share_is_respected() raises:
    """(ported) Provider A at its share is passed over with `OverShare` and provider B is acquired from, and A one below its share is acquired from; A's share is held against A's own machines, not the pool's (A holds none of the pool's five and is acquired from); at the pool's `max_machines` the decision is `Wait(PoolFull)` although both providers have room in their shares, and one below it an acquire; and a provider passed over before the pool total is looked at keeps its skip. Catches a share checked against the pool's total, a pool total ignored, and either limit compared with the wrong operator."""
    var job = _demand()

    var first = AcquireInput(
        job.copy(),
        _views2(_a(2, 2), _b()),
        machines=5,
        max_machines=Optional[UInt32](UInt32(20)),
    )
    var picked = pick(first)
    assert_equal(_got(picked), "b/b-offer/zone-a")
    _check_skips(picked.skips, _skip("a", SkipReason.OverShare))

    var below = pick(_input(job, _views2(_a(2, 3), _b())))
    assert_equal(_got(below), "a/a-offer/zone-a")
    assert_equal(len(below.skips), 0)

    var own = AcquireInput(job.copy(), _views2(_a(0, 2), _b()), machines=5)
    assert_equal(_got(pick(own)), "a/a-offer/zone-a")

    var full = AcquireInput(
        job.copy(),
        _views2(_a(1, 4), _b()),
        machines=5,
        max_machines=Optional[UInt32](UInt32(5)),
    )
    var stopped = pick(full)
    _check_wait(stopped, Waiting.PoolFull)
    assert_equal(len(stopped.skips), 0)
    var room = AcquireInput(
        job.copy(),
        _views2(_a(1, 4), _b()),
        machines=4,
        max_machines=Optional[UInt32](UInt32(5)),
    )
    assert_equal(_got(pick(room)), "a/a-offer/zone-a")

    var disabled = ProviderView(
        _id("off"), _one(_offer("a-offer", _p(10))), enabled=False
    )
    var behind = AcquireInput(
        job.copy(),
        _views2(disabled^, _b()),
        machines=5,
        max_machines=Optional[UInt32](UInt32(5)),
    )
    var kept = pick(behind)
    _check_wait(kept, Waiting.PoolFull)
    _check_skips(kept.skips, _skip("off", SkipReason.Disabled))


def test_a_disabled_cooling_or_braked_provider_is_passed_over() raises:
    """(ported) Three providers ahead of a usable fourth, each with a cheaper usable offer, are passed over as not enabled, cooling down and braked in turn, the fourth is acquired from, and the three skips name their reasons in provider order; and a provider with several of the flags is skipped once, for the first in that order. Catches a flag that is ignored, a reason reported for the wrong flag, and skips out of provider order."""
    var job = _demand()
    var cheap = _one(_offer("cheap", _p(10)))
    var providers = List[ProviderView]()
    providers.append(ProviderView(_id("disabled"), cheap.copy(), enabled=False))
    providers.append(
        ProviderView(_id("cooling"), cheap.copy(), cooling_down=True)
    )
    providers.append(ProviderView(_id("braked"), cheap.copy(), braked=True))
    providers.append(_provider("fourth", _one(_offer("usable", _p(90)))))
    var picked = pick(_input(job, providers^))
    assert_equal(_got(picked), "fourth/usable/zone-a")
    _check_skips(
        picked.skips,
        _skip("disabled", SkipReason.Disabled),
        _skip("cooling", SkipReason.CoolingDown),
        _skip("braked", SkipReason.Braked),
    )

    var every = _views(
        ProviderView(
            _id("every"),
            cheap.copy(),
            enabled=False,
            cooling_down=True,
            braked=True,
        )
    )
    var first = pick(_input(job, every^))
    _check_wait(first, Waiting.NoOffer)
    _check_skips(first.skips, _skip("every", SkipReason.Disabled))
    var both = _views(
        ProviderView(
            _id("every"), cheap.copy(), cooling_down=True, braked=True
        )
    )
    var second = pick(_input(job, both^))
    _check_wait(second, Waiting.NoOffer)
    _check_skips(second.skips, _skip("every", SkipReason.CoolingDown))


def _limited(
    allowed: List[String], var providers: List[ProviderView]
) raises -> AcquireInput:
    return AcquireInput(
        _demand(),
        providers^,
        allowed_instance_types=Optional[List[String]](allowed.copy()),
        max_price_cents_per_hour=Optional[UInt64](UInt64(300)),
    )


def test_pool_limits_filter_offers() raises:
    """(ported) An offer outside `allowed_instance_types`, one over `max_price_cents_per_hour` and one that is unavailable are not acquired, though each fits and is cheaper than the offer exactly at the price limit, which is kept and acquired; with that offer gone the provider has no usable offer; with the limits unset the cheapest available offer is acquired; and an unpriced offer of a type not allowed leaves the decision `Wait(NoOffer)`. Catches a limit compared with the wrong operator, a limit ignored, and availability ignored."""
    var job = _demand()
    var gone = _offer("gone", _p(5))
    gone.available = False
    var catalog = List[Offer]()
    catalog.append(_offer("not-allowed", _p(10)))
    catalog.append(gone^)
    catalog.append(_offer("over", _p(301)))
    catalog.append(_offer("at-limit", _p(300)))
    var allowed = List[String]()
    allowed.append("gone")
    allowed.append("over")
    allowed.append("at-limit")

    var picked = pick(_limited(allowed, _views(_provider("cloud", catalog))))
    assert_equal(_got(picked), "cloud/at-limit/zone-a")

    var without = List[Offer]()
    for index in range(3):
        without.append(catalog[index].copy())
    var empty = pick(_limited(allowed, _views(_provider("cloud", without))))
    _check_wait(empty, Waiting.NoOffer)
    _check_skips(empty.skips, _skip("cloud", SkipReason.NoUsableOffer))

    var open = _views(_provider("cloud", catalog))
    assert_equal(_got(pick(_input(job, open^))), "cloud/not-allowed/zone-a")

    var unpriced = _views(_provider("cloud", _one(_offer("not-allowed", _none()))))
    _check_wait(pick(_limited(allowed, unpriced^)), Waiting.NoOffer)


def test_a_provider_with_no_price_limit_set_takes_any_price() raises:
    """With no price limit and no allowed types an offer at any price is acquired, and a limit of zero leaves nothing to acquire. Catches a missing limit read as zero, and a limit of zero read as none."""
    var job = _demand()
    var providers = _views(_provider("cloud", _one(_offer("dear", _p(1_000_000)))))
    assert_equal(_got(pick(_input(job, providers^))), "cloud/dear/zone-a")
    var capped = AcquireInput(
        job.copy(),
        _views(_provider("cloud", _one(_offer("dear", _p(1))))),
        max_price_cents_per_hour=Optional[UInt64](UInt64(0)),
    )
    var picked = pick(capped)
    _check_wait(picked, Waiting.NoOffer)
    _check_skips(picked.skips, _skip("cloud", SkipReason.NoUsableOffer))


def main() raises:
    test_an_unpriced_offer_is_dropped()
    test_max_machines_share_is_respected()
    test_a_disabled_cooling_or_braked_provider_is_passed_over()
    test_pool_limits_filter_offers()
    test_a_provider_with_no_price_limit_set_takes_any_price()
    print("test_acquire_limits: PASS")
