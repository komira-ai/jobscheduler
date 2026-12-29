# =============================================================================
# test_acquire_policy.mojo: pass 2 of the placement walk (`pick`): which
# machine provider and which of its offers a job is acquired from, over offers
# built by one helper: the order of the policy, the canonical fit, the same
# decision in every order of the catalog, and a pool with no provider.
#
# The port of the tests of crates/js-sched/tests/acquire.rs that read the
# policy (`the_policy_order_is_provider_then_price_then_fewest_accelerators_
# then_spare_then_purchase_then_id`, `an_offer_is_chosen_by_the_canonical_fit_
# not_by_spelling`, `the_same_inputs_give_the_same_decision`,
# `a_pool_with_no_provider_waits_for_an_offer`). The limits are in
# test_acquire_limits.mojo.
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


def _pick_id(
    demand: Demand, listed: List[Offer], purchase: List[Purchase]
) raises -> String:
    """The id of the offer `listed` gives, with no provider skipped."""
    var providers = _views(
        ProviderView(_id("cloud"), listed.copy(), purchase=purchase.copy())
    )
    var picked = pick(_input(demand, providers^))
    assert_equal(len(picked.skips), 0)
    assert_true(picked.decision.is_acquire())
    return picked.decision.offer.value().id


def _winner(
    demand: Demand, offers: List[Offer], purchase: List[Purchase]
) raises -> String:
    """The id of the offer one provider with `offers` and `purchase` order is
    acquired from for `demand`, the same whether the catalog lists the offers in
    this order or reversed, and with no provider skipped."""
    var reversed = List[Offer]()
    for i in range(len(offers)):
        reversed.append(offers[len(offers) - 1 - i].copy())
    var forward = _pick_id(demand, offers, purchase)
    assert_equal(forward, _pick_id(demand, reversed, purchase))
    return forward


def _order() -> List[Purchase]:
    var order = List[Purchase]()
    order.append(Purchase.OnDemand())
    order.append(Purchase.Spot())
    return order^


def _big(var offer: Offer) -> Offer:
    offer.cpu_millis = 64_000
    offer.memory_bytes = UInt64(256) * GIB
    return offer^


def test_the_policy_order_is_provider_then_price_then_fewest_accelerators_then_spare_then_purchase_then_id() raises:
    """(ported) Each key of the policy in turn, every case over one provider and two offers that differ in exactly the key under test, the winner losing on every later key (and listed both first and last): the cheaper offer wins although it has more accelerators and more spare; at an equal price fewer accelerators win; at an equal price and count the smaller spare CPU wins; at an equal spare CPU the smaller spare memory wins; the purchase order decides, with a listed option before none and an unlisted one; then the lower id, then the lower zone; and provider order comes before every key. Catches a key dropped, two keys swapped, or a key applied before the order of the providers."""
    var job = _demand()
    var order = _order()

    # (1) Price.
    var cheap = _with_accelerators(
        _big(_offer("z-cheap", _p(100))), "nvidia-a10", 4
    )
    var dear = _with_accelerators(_offer("a-dear", _p(200)), "nvidia-a10", 1)
    assert_equal(_winner(job, _two(dear^, cheap^), order), "z-cheap")

    # (2) Fewest accelerators.
    var few = _with_accelerators(
        _big(_offer("z-few", _p(100))), "nvidia-a10", 1
    )
    var many = _with_accelerators(_offer("a-many", _p(100)), "nvidia-a10", 2)
    assert_equal(_winner(job, _two(many^, few^), order), "z-few")
    var none = _big(_offer("z-none", _p(100)))
    var one = _with_accelerators(_offer("a-one", _p(100)), "nvidia-a10", 1)
    assert_equal(_winner(job, _two(one^, none^), order), "z-none")

    # (3) Least spare CPU.
    var tight_cpu = _spot(_offer("z-tight-cpu", _p(100)))
    tight_cpu.memory_bytes = UInt64(256) * GIB
    var loose_cpu = _on_demand(_offer("a-loose-cpu", _p(100)))
    loose_cpu.cpu_millis = 16_000
    assert_equal(
        _winner(job, _two(loose_cpu^, tight_cpu^), order), "z-tight-cpu"
    )

    # (4) Least spare memory.
    var tight_memory = _spot(_offer("z-tight-memory", _p(100)))
    var loose_memory = _on_demand(_offer("a-loose-memory", _p(100)))
    loose_memory.memory_bytes = UInt64(64) * GIB
    assert_equal(
        _winner(job, _two(loose_memory^, tight_memory^), order),
        "z-tight-memory",
    )

    # (5) The provider's purchase order.
    var first = _on_demand(_offer("z-on-demand", _p(100)))
    var second = _spot(_offer("a-spot", _p(100)))
    assert_equal(_winner(job, _two(second^, first^), order), "z-on-demand")
    var unstated = _offer("a-unstated", _p(100))
    assert_equal(
        _winner(job, _two(unstated^, _spot(_offer("z-listed", _p(100)))), order),
        "z-listed",
    )
    var unlisted = _offer("a-unlisted", _p(100))
    unlisted.purchase = Optional[Purchase](Purchase.Other("savings-plan"))
    assert_equal(
        _winner(job, _two(unlisted^, _spot(_offer("z-listed", _p(100)))), order),
        "z-listed",
    )
    # With no order, the purchase option decides nothing and the id does.
    var spot_b = _spot(_offer("b-spot", _p(100)))
    var on_demand_c = _on_demand(_offer("c-on-demand", _p(100)))
    assert_equal(
        _winner(job, _two(on_demand_c^, spot_b^), List[Purchase]()), "b-spot"
    )

    # (6) The offer id, then the zone.
    var low_id = _in_zone(_offer("a-id", _p(100)), "zone-b")
    var high_id = _offer("b-id", _p(100))
    assert_equal(_winner(job, _two(high_id^, low_id^), order), "a-id")
    var zones = _two(_in_zone(_offer("same", _p(100)), "zone-b"), _offer("same", _p(100)))
    var zones_reversed = _two(zones[1].copy(), zones[0].copy())
    var forward = _views(_provider("cloud", zones))
    assert_equal(_got(pick(_input(job, forward^))), "cloud/same/zone-a")
    var backward = _views(_provider("cloud", zones_reversed))
    assert_equal(_got(pick(_input(job, backward^))), "cloud/same/zone-a")

    # Provider order comes before every key.
    var providers = _views2(
        _provider("first", _one(_offer("expensive", _p(900)))),
        _provider("second", _one(_offer("inexpensive", _p(10)))),
    )
    var picked = pick(_input(job, providers^))
    assert_equal(_got(picked), "first/expensive/zone-a")
    assert_equal(len(picked.skips), 0)


def test_an_offer_is_chosen_by_the_canonical_fit_not_by_spelling() raises:
    """(ported) A job asking four `nvidia-gb300` is acquired from the offer whose accelerators are four of that model, though an `nvidia-a100` offer and an offer of two `nvidia-gb300` are cheaper; and a job asking four of the family `nvidia-a100` is acquired from an offer spelt `nvidia-a100-sxm4-80gb` (a variant of that family) rather than a cheaper `nvidia-h100` one. Catches a filter that compares the spelling, or skips the accelerator."""
    var catalog = _three(
        _with_accelerators(_offer("a100x8", _p(100)), "nvidia-a100", 8),
        _with_accelerators(_offer("gb300x2", _p(150)), "nvidia-gb300", 2),
        _with_accelerators(_offer("gb300x4", _p(400)), "nvidia-gb300", 4),
    )
    var job = _asking("nvidia-gb300", 4)
    var providers = _views(_provider("cloud", catalog))
    assert_equal(_got(pick(_input(job, providers^))), "cloud/gb300x4/zone-a")

    var other = _two(
        _with_accelerators(_offer("h100x8", _p(100)), "nvidia-h100", 8),
        _with_accelerators(
            _offer("sxm4x8", _p(500)), "nvidia-a100-sxm4-80gb", 8
        ),
    )
    var family = _asking("nvidia-a100", 4)
    var again = _views(_provider("cloud", other))
    assert_equal(_got(pick(_input(family, again^))), "cloud/sxm4x8/zone-a")


def _perms(n: Int) -> List[List[Int]]:
    """Every order of the indexes 0 to n - 1."""
    var out = List[List[Int]]()
    if n == 0:
        out.append(List[Int]())
        return out^
    for tail in _perms(n - 1):
        for at in range(n):
            var each = tail.copy()
            each.insert(at, n - 1)
            out.append(each^)
    return out^


def test_the_same_inputs_give_the_same_decision() raises:
    """(ported) All 720 orders of a six-offer catalog give the same acquire: one offer, and five that each lose to it on one key alone (price, accelerators, spare CPU, purchase order, zone) and tie with it on every other. Catches any dependence on the order of the catalog, such as a key left out so that a tie goes to the offer listed first."""
    var job = _demand()
    var winner = _on_demand(_offer("m", _p(100)))
    var dearer = winner.copy()
    dearer.price_cents_per_hour = _p(101)
    var catalog = List[Offer]()
    catalog.append(dearer^)
    catalog.append(_with_accelerators(winner.copy(), "nvidia-a10", 1))
    var roomier = winner.copy()
    roomier.cpu_millis = 8001
    catalog.append(roomier^)
    catalog.append(_spot(_offer("m", _p(100))))
    catalog.append(_in_zone(winner.copy(), "zone-b"))
    catalog.append(winner.copy())
    var all = _perms(len(catalog))
    assert_equal(len(all), 720)
    for order in all:
        var listed = List[Offer]()
        for index in order:
            listed.append(catalog[index].copy())
        var providers = _views(
            ProviderView(_id("cloud"), listed^, purchase=_order())
        )
        var picked = pick(_input(job, providers^))
        assert_true(
            picked.decision
            == AcquireDecision.Acquire(_id("cloud"), winner.copy())
        )
        assert_equal(len(picked.skips), 0)


def test_a_pool_with_no_provider_waits_for_an_offer() raises:
    """(ported) A pool with no machine provider acquires nothing and skips nothing."""
    var picked = pick(_input(_demand(), List[ProviderView]()))
    assert_true(picked.decision == AcquireDecision.Wait(Waiting.NoOffer))
    assert_equal(len(picked.skips), 0)


def main() raises:
    test_the_policy_order_is_provider_then_price_then_fewest_accelerators_then_spare_then_purchase_then_id()
    test_an_offer_is_chosen_by_the_canonical_fit_not_by_spelling()
    test_the_same_inputs_give_the_same_decision()
    test_a_pool_with_no_provider_waits_for_an_offer()
    print("test_acquire_policy: PASS")
