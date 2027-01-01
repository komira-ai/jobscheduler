# =============================================================================
# test_catalog_prices.mojo: the catalog against the in-memory project, the part
# that is about what the prices, the quotas, the allow list and the purchase
# options do to the offers, and which calls the catalog makes.
#
# The port of the last eight tests of crates/js-provider-gce/tests/catalog.rs:
# offers_carry_price_as_integer_cents, an_unparseable_price_is_an_error_not_zero,
# quota_is_read_into_the_offer_and_never_filters_it,
# a_failed_quota_read_keeps_the_offers_without_a_quota,
# the_allow_list_selects_and_the_default_is_accelerator_types_only,
# the_purchase_finding_is_enforced, offer_order_is_stable and
# the_catalog_makes_only_read_calls. The first eight are test_catalog.mojo; the
# API these tests assume is described in its header, and the helpers below are
# the same as there (a test file cannot share helpers with another).
#
# The Rust `tracing` events are not asserted here: the quota read that fails is
# a note of the answer, and the catalog says nothing to its log about it.
#
# Catches: float drift, the standard price used for Spot, an unpriced offer
# dropped, an unreadable price that becomes a free offer, a quota that removes
# or marks an offer or one number shared by the two models, a quota failure
# that empties or fails the catalog, an allow list ignored, a default that
# lists every type, an offer for a model the series is not sold on, an
# unsupported purchase word accepted, an order that depends on the API's page
# order, and a catalog that reaches the launch side of the port.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer, Purchase, Quota, QuotaLimit

from js_provider_gce.api import Method
from js_provider_gce.catalog import CatalogAnswer, CatalogNote, GceCatalog, GceCatalogSettings
from js_provider_gce.error import ApiError, SettingsError
from js_provider_gce.fake import FakeGce
from js_provider_gce.log import GceLog
from js_provider_gce.model import (
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Money,
    PricedItem,
    Project,
    QuotaMetric,
    Region,
    SeriesName,
    SkuPrice,
    UsageType,
    Zone,
)


comptime PROJECT = "sample-project"
comptime ZONE_A = "region-one-a"
comptime ZONE_B = "region-one-b"
comptime ZONE_C = "region-one-c"
comptime OTHER_ZONE = "region-two-a"


def _list(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _zones() -> List[String]:
    return _list(ZONE_A, ZONE_B, ZONE_C)


def _zone(name: String) raises -> Zone:
    return Zone.new(name)


def _region() raises -> Region:
    return _zone(ZONE_A).region()


def _attached(name: String, count: UInt32) -> AttachedAccelerator:
    return AttachedAccelerator(type_name=AcceleratorTypeName(name), count=count)


def _built_in(name: String, count: UInt32) -> List[AttachedAccelerator]:
    var out = List[AttachedAccelerator]()
    out.append(_attached(name, count))
    return out^


def _machine(
    name: String,
    in_zone: String,
    vcpus: UInt32,
    var accelerators: List[AttachedAccelerator],
    arch: Optional[String],
) raises -> MachineTypeInfo:
    """A machine type in `in_zone` with `vcpus` vCPUs and 4 GiB per vCPU, the
    built-in `accelerators` and the stated `arch`."""
    var stated = Optional[ArchName]()
    if arch:
        stated = Optional[ArchName](ArchName(arch.value()))
    return MachineTypeInfo(
        name=MachineTypeName(name),
        zone=_zone(in_zone),
        vcpus=vcpus,
        memory_mib=UInt64(vcpus) * 4096,
        accelerators=accelerators^,
        arch=stated^,
    )


def _plain(name: String, in_zone: String, vcpus: UInt32, arch: Optional[String]) raises -> MachineTypeInfo:
    return _machine(name, in_zone, vcpus, List[AttachedAccelerator](), arch)


def _a2(in_zone: String) raises -> MachineTypeInfo:
    """An A2 Standard type with two built-in A100 40GB in `in_zone`."""
    return _machine("a2-highgpu-2g", in_zone, 24, _built_in("nvidia-tesla-a100", 2), Optional[String]("X86_64"))


def _n1(in_zone: String) raises -> MachineTypeInfo:
    """An N1 type of 8 vCPUs and 30 GiB in `in_zone`, which takes attached
    accelerators."""
    var info = _plain("n1-standard-8", in_zone, 8, Optional[String]())
    info.memory_mib = UInt64(30) * 1024
    return info^


def _sku(var item: PricedItem, usage: UsageType, units: String, nanos: Int32) -> SkuPrice:
    return SkuPrice(item=item^, usage=usage, unit_price=Money(currency="USD", units=units, nanos=nanos))


def _cores(series: String) -> PricedItem:
    return PricedItem.Cores(SeriesName(series))


def _memory(series: String) -> PricedItem:
    return PricedItem.Memory(SeriesName(series))


def _gpu(name: String) -> PricedItem:
    return PricedItem.Accelerator(AcceleratorTypeName(name))


def _settings(purchase: List[String]) raises -> GceCatalogSettings:
    return GceCatalogSettings.new(PROJECT, _zones(), purchase, Optional[List[String]]())


def _allowing(purchase: List[String], names: List[String]) raises -> GceCatalogSettings:
    return GceCatalogSettings.new(PROJECT, _zones(), purchase, Optional[List[String]](names.copy()))


def _catalog(fake: FakeGce, settings: GceCatalogSettings, log: GceLog) raises -> CatalogAnswer:
    return GceCatalog[FakeGce](fake.copy(), settings.copy(), log.copy()).catalog()


def _answer(fake: FakeGce, settings: GceCatalogSettings) raises -> CatalogAnswer:
    return _catalog(fake, settings, GceLog.silent())


def _offers(fake: FakeGce, purchase: List[String]) raises -> List[Offer]:
    return _answer(fake, _settings(purchase)).offers.copy()


def _failure_text(fake: FakeGce, settings: GceCatalogSettings) -> String:
    try:
        _ = GceCatalog[FakeGce](fake.copy(), settings.copy(), GceLog.silent()).catalog()
    except e:
        return String(e)
    return "no failure"


def _add_a2_prices(fake: FakeGce) raises:
    """The A2 prices of the region: $0.50 a vCPU-hour, $0.05 a GiB-hour and
    $0.90 an A100 on demand, a tenth of each on Spot."""
    var usages = List[UsageType]()
    usages.append(UsageType.OnDemand)
    usages.append(UsageType.Preemptible)
    var shares: List[Int32] = [1, 10]
    for i in range(2):
        var usage = usages[i]
        var share = shares[i]
        fake.add_price(_region(), _sku(_cores("a2"), usage, "0", Int32(500000000) // share))
        fake.add_price(_region(), _sku(_memory("a2"), usage, "0", Int32(50000000) // share))
        fake.add_price(_region(), _sku(_gpu("nvidia-tesla-a100"), usage, "0", Int32(900000000) // share))


def _priced() raises -> FakeGce:
    """A fake with one A2 type offered in every zone, priced on demand and on
    Spot."""
    var fake = FakeGce()
    for in_zone in _zones():
        fake.add_machine_type(_a2(in_zone))
    _add_a2_prices(fake)
    return fake^


def _ids(offers: List[Offer]) -> List[String]:
    var out = List[String]()
    for offer in offers:
        out.append(offer.id)
    return out^


def _is(got: List[String], *want: String) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if got[i] != want[i]:
            return False
    return True


def _find(offers: List[Offer], id: String, in_zone: String) -> Optional[Offer]:
    """The offer `id` in `in_zone`, none when there is none; an empty zone
    matches any."""
    for offer in offers:
        if offer.id == id and (in_zone == "" or (Bool(offer.zone) and offer.zone.value() == in_zone)):
            return Optional[Offer](offer.copy())
    return Optional[Offer]()


def _keys(offers: List[Offer]) -> List[String]:
    """Each offer as `<id>@<zone>`."""
    var out = List[String]()
    for offer in offers:
        out.append(offer.id + "@" + offer.zone.value())
    return out^


def _price_of(offers: List[Offer], id: String) -> Optional[UInt64]:
    var found = _find(offers, id, "")
    if not found:
        return Optional[UInt64]()
    return found.value().price_cents_per_hour


def _priced_at(offers: List[Offer], id: String, cents: UInt64) raises:
    var found = _find(offers, id, "")
    assert_true(Bool(found), id + ": an offer is expected")
    var price = found.value().price_cents_per_hour
    assert_true(Bool(price), id + ": a price is expected")
    assert_equal(price.value(), cents, id)


def _unpriced(offers: List[Offer], id: String) raises:
    var found = _find(offers, id, "")
    assert_true(Bool(found), id + ": an offer is expected")
    assert_false(Bool(found.value().price_cents_per_hour), id)


def test_offers_carry_price_as_integer_cents() raises:
    """Offers carry the price in cents per hour, a fraction of a cent rounded
    up, from unit prices of several magnitudes: an N1 of 4 vCPUs at $0.031611
    and 15 GiB at $0.004237 is 19 on demand ($0.189999) and 4 on Spot ($0.04
    from the preemptible SKUs), with one T4 at $0.35 it is 54 and with two 89,
    and Spot with one T4 at $0.11 is 15; a G4 of 48 vCPUs at $0.041, 180 GiB at
    $0.005 and one GPU at 3 units and 999999999 nanos is 687; and a type with no
    SKU (A3) is listed with no price."""
    var fake = FakeGce()
    var n1 = _plain("n1-standard-4", ZONE_A, 4, Optional[String]())
    n1.memory_mib = UInt64(15) * 1024
    fake.add_machine_type(n1^)
    var g4 = _machine("g4-standard-48", ZONE_A, 48, _built_in("nvidia-rtx-pro-6000", 1), Optional[String]())
    g4.memory_mib = UInt64(180) * 1024
    fake.add_machine_type(g4^)
    fake.add_machine_type(_machine("a3-highgpu-8g", ZONE_A, 208, _built_in("nvidia-h100-80gb", 8), Optional[String]()))
    fake.add_accelerator_type("nvidia-tesla-t4", _zone(ZONE_A), UInt32(2))
    var region = _region()
    fake.add_price(region, _sku(_cores("n1"), UsageType.OnDemand, "0", 31611000))
    fake.add_price(region, _sku(_memory("n1"), UsageType.OnDemand, "0", 4237000))
    fake.add_price(region, _sku(_cores("n1"), UsageType.Preemptible, "0", 6655000))
    fake.add_price(region, _sku(_memory("n1"), UsageType.Preemptible, "0", 892000))
    fake.add_price(region, _sku(_gpu("nvidia-tesla-t4"), UsageType.OnDemand, "0", 350000000))
    fake.add_price(region, _sku(_gpu("nvidia-tesla-t4"), UsageType.Preemptible, "0", 110000000))
    fake.add_price(region, _sku(_cores("g4"), UsageType.OnDemand, "0", 41000000))
    fake.add_price(region, _sku(_memory("g4"), UsageType.OnDemand, "0", 5000000))
    fake.add_price(region, _sku(_gpu("nvidia-rtx-pro-6000"), UsageType.OnDemand, "3", 999999999))
    var names = _list("n1-standard-4", "g4-standard-48", "a3-highgpu-8g")
    var offers = _answer(fake, _allowing(_list("on-demand", "spot"), names)).offers.copy()
    _priced_at(offers, "n1-standard-4/on-demand", 19)
    _priced_at(offers, "n1-standard-4/spot", 4)
    _priced_at(offers, "n1-standard-4+nvidia-tesla-t4x1/on-demand", 54)
    _priced_at(offers, "n1-standard-4+nvidia-tesla-t4x2/on-demand", 89)
    _priced_at(offers, "n1-standard-4+nvidia-tesla-t4x1/spot", 15)
    _priced_at(offers, "g4-standard-48/on-demand", 687)
    _unpriced(offers, "g4-standard-48/spot")
    _unpriced(offers, "a3-highgpu-8g/on-demand")
    _unpriced(offers, "a3-highgpu-8g/spot")
    assert_equal(len(offers), 10)
    for offer in offers:
        assert_true(offer.available, offer.id)


def _unparseable_text(units: String, nanos: Int32, currency: String) raises -> String:
    var fake = _priced()
    fake.add_price(
        _region(),
        SkuPrice(
            item=_cores("a2"),
            usage=UsageType.OnDemand,
            unit_price=Money(currency=currency, units=units, nanos=nanos),
        ),
    )
    return _failure_text(fake, _settings(_list("on-demand")))


def test_an_unparseable_price_is_an_error_not_zero() raises:
    """A unit price that cannot be read (units that are not a number, a negative
    one, nanos beyond a unit, another currency) fails the catalog as unreadable,
    naming the method and the whole value."""
    assert_equal(
        _unparseable_text("free", 0, "USD"),
        "services.skus.list failed: the answer cannot be read: free units and 0 nanos of \"USD\" is not a price in US dollars",
    )
    assert_equal(
        _unparseable_text("-1", 0, "USD"),
        "services.skus.list failed: the answer cannot be read: -1 units and 0 nanos of \"USD\" is not a price in US dollars",
    )
    assert_equal(
        _unparseable_text("0", 1000000000, "USD"),
        "services.skus.list failed: the answer cannot be read: 0 units and 1000000000 nanos of \"USD\" is not a price in US dollars",
    )
    assert_equal(
        _unparseable_text("1", 0, "EUR"),
        "services.skus.list failed: the answer cannot be read: 1 units and 0 nanos of \"EUR\" is not a price in US dollars",
    )


def _quota(name: String, limit: UInt64, usage: Optional[UInt64]) -> QuotaMetric:
    return QuotaMetric(metric=name, limit=limit, usage=usage)


def _limit(limit: UInt32, in_use: Optional[UInt32]) -> Optional[QuotaLimit]:
    return Optional[QuotaLimit](QuotaLimit(limit=limit, in_use=in_use))


def _used(count: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](count)


def _quota_is(offers: List[Offer], id: String, in_zone: String, want: Quota) raises:
    var found = _find(offers, id, in_zone)
    assert_true(Bool(found), id + " in " + in_zone)
    assert_true(Bool(found.value().quota), id + " in " + in_zone + ": a quota is expected")
    assert_true(found.value().quota.value() == want, id + " in " + in_zone + ": " + String(found.value().quota.value()))


def test_quota_is_read_into_the_offer_and_never_filters_it() raises:
    """The region's quotas are stated on each offer and never remove or mark
    one: an A100 limit of 1, below the type's 2 GPUs, leaves its offers listed
    and available with that limit; standard and Spot offers carry their own
    metrics (the A100's standard and preemptible GPUs); an N1 with a T4 states
    the `CPUS` vCPUs and the T4 GPUs, and on Spot, with a preemptible vCPU limit
    of zero, the standard vCPUs; each region's quotas are read once and state
    that region's numbers."""
    var fake = _priced()
    var other = _zone(OTHER_ZONE).region()
    fake.add_machine_type(_n1(ZONE_A))
    fake.add_machine_type(_a2(OTHER_ZONE))
    fake.add_accelerator_type("nvidia-tesla-t4", _zone(ZONE_A), UInt32(1))
    fake.add_quota(_region(), _quota("NVIDIA_A100_GPUS", UInt64(1), _used(UInt64(0))))
    fake.add_quota(_region(), _quota("PREEMPTIBLE_NVIDIA_A100_GPUS", UInt64(16), _used(UInt64(4))))
    fake.add_quota(_region(), _quota("CPUS", UInt64(24), _used(UInt64(8))))
    fake.add_quota(_region(), _quota("PREEMPTIBLE_CPUS", UInt64(0), _used(UInt64(0))))
    fake.add_quota(_region(), _quota("NVIDIA_T4_GPUS", UInt64(4), Optional[UInt64]()))
    fake.add_quota(other, _quota("NVIDIA_A100_GPUS", UInt64(64), Optional[UInt64]()))
    var zones = _list(ZONE_A, ZONE_B, OTHER_ZONE)
    var settings = GceCatalogSettings.new(PROJECT, zones, _list("on-demand", "spot"), Optional[List[String]]())
    var answer = _answer(fake, settings)
    assert_equal(len(answer.notes), 0)
    var offers = answer.offers.copy()
    for in_zone in _list(ZONE_A, ZONE_B):
        _quota_is(
            offers,
            "a2-highgpu-2g/on-demand",
            in_zone,
            Quota(vcpus=Optional[QuotaLimit](), accelerators=_limit(UInt32(1), Optional[UInt32](UInt32(0)))),
        )
        _quota_is(
            offers,
            "a2-highgpu-2g/spot",
            in_zone,
            Quota(vcpus=Optional[QuotaLimit](), accelerators=_limit(UInt32(16), Optional[UInt32](UInt32(4)))),
        )
    var other_gpus = Quota(vcpus=Optional[QuotaLimit](), accelerators=_limit(UInt32(64), Optional[UInt32]()))
    _quota_is(offers, "a2-highgpu-2g/on-demand", OTHER_ZONE, other_gpus)
    _quota_is(offers, "a2-highgpu-2g/spot", OTHER_ZONE, other_gpus)
    var n1 = Quota(
        vcpus=_limit(UInt32(24), Optional[UInt32](UInt32(8))), accelerators=_limit(UInt32(4), Optional[UInt32]())
    )
    _quota_is(offers, "n1-standard-8+nvidia-tesla-t4x1/on-demand", ZONE_A, n1)
    _quota_is(offers, "n1-standard-8+nvidia-tesla-t4x1/spot", ZONE_A, n1)
    assert_equal(len(offers), 8)
    for offer in offers:
        assert_true(offer.available, offer.id)
    var reads = List[String]()
    for call in fake.calls():
        if call.method == Method.RegionQuotas:
            reads.append(call.region.value().as_str())
    assert_true(_is(reads, "region-one", "region-two"))


def test_a_failed_quota_read_keeps_the_offers_without_a_quota() raises:
    """When only the quota reads fail the catalog is still whole: every offer is
    listed with no quota, and the failed read of each region is one note naming
    the region and the error."""
    var fake = _priced()
    fake.add_quota(_region(), _quota("NVIDIA_A100_GPUS", UInt64(8), Optional[UInt64]()))
    fake.fail_always(Method.RegionQuotas, ApiError.answered("rateLimitExceeded"))
    var answer = _answer(fake, _settings(_list("on-demand", "spot")))
    assert_equal(len(answer.offers), 6)
    for offer in answer.offers:
        assert_false(Bool(offer.quota), offer.id)
    assert_equal(len(answer.notes), 1)
    assert_true(answer.notes[0] == CatalogNote(region=_region(), error=ApiError.answered("rateLimitExceeded")))
    assert_equal(String(answer.notes[0].error), "throttled (rateLimitExceeded)")
    assert_equal(String(answer.notes[0].region), "region-one")


def test_the_allow_list_selects_and_the_default_is_accelerator_types_only() raises:
    """With an allow list exactly the types it names appear, a CPU type among
    them, and a listed type the zones lack adds nothing; with no allow list only
    the types with an accelerator appear."""
    var fake = FakeGce()
    fake.add_machine_type(_a2(ZONE_A))
    fake.add_machine_type(_machine("g2-standard-8", ZONE_A, 8, _built_in("nvidia-l4", 1), Optional[String]()))
    fake.add_machine_type(_plain("n2-standard-4", ZONE_A, 4, Optional[String]()))
    fake.add_machine_type(_plain("c4a-standard-4", ZONE_A, 4, Optional[String]()))
    var listed = _answer(
        fake, _allowing(_list("on-demand"), _list("a2-highgpu-2g", "n2-standard-4", "q9-absent"))
    ).offers.copy()
    assert_true(_is(_ids(listed), "a2-highgpu-2g/on-demand", "n2-standard-4/on-demand"))
    var default = _offers(fake, _list("on-demand"))
    assert_true(_is(_ids(default), "a2-highgpu-2g/on-demand", "g2-standard-8/on-demand"))


def test_the_purchase_finding_is_enforced() raises:
    """The newest accelerator-optimized series are not all sold on the standard
    model. With both models listed, A4X (sold only through capacity-block
    reservations) has no offer, A4, A3 Ultra and A3 High with one GPU have Spot
    offers only, and A3 High with eight GPUs and A3 Mega have both; with only
    `on-demand` listed, the Spot-only series have none. The settings refuse
    every option this provider does not offer (`capacity-block`, `reserved`,
    `flex-start`) and a word in another case."""
    var fake = FakeGce()
    var names = _list(
        "a4x-highgpu-4g", "a4-highgpu-8g", "a3-ultragpu-8g", "a3-highgpu-1g", "a3-highgpu-8g", "a3-megagpu-8g"
    )
    var models = _list(
        "nvidia-gb200", "nvidia-b200", "nvidia-h200-141gb", "nvidia-h100-80gb", "nvidia-h100-80gb", "nvidia-h100-mega-80gb"
    )
    var counts: List[UInt32] = [4, 8, 8, 1, 8, 8]
    for i in range(len(names)):
        fake.add_machine_type(
            _machine(names[i], ZONE_A, UInt32(26) * counts[i], _built_in(models[i], counts[i]), Optional[String]())
        )
    assert_true(
        _is(
            _ids(_offers(fake, _list("on-demand", "spot"))),
            "a3-highgpu-1g/spot",
            "a3-highgpu-8g/on-demand",
            "a3-highgpu-8g/spot",
            "a3-megagpu-8g/on-demand",
            "a3-megagpu-8g/spot",
            "a3-ultragpu-8g/spot",
            "a4-highgpu-8g/spot",
        )
    )
    assert_true(_is(_ids(_offers(fake, _list("on-demand"))), "a3-highgpu-8g/on-demand", "a3-megagpu-8g/on-demand"))
    var refused: List[String] = ["capacity-block", "reserved", "flex-start", "Spot"]
    for word in refused:
        var found = Optional[SettingsError]()
        try:
            _ = GceCatalogSettings.new(PROJECT, _zones(), _list(word), Optional[List[String]]())
        except e:
            found = Optional[SettingsError](e^)
        assert_true(Bool(found), word)
        assert_true(found.value() == SettingsError.Purchase(word), word)


def _ordered(forward: Bool) raises -> FakeGce:
    """The fake of the ordering test, its answers added in the order `forward`
    says."""
    var fake = FakeGce()
    var types = List[MachineTypeInfo]()
    var accelerators = List[String]()
    var accelerator_zones = List[String]()
    for in_zone in _zones():
        types.append(_a2(in_zone))
        types.append(_n1(in_zone))
        accelerators.append("nvidia-tesla-v100")
        accelerator_zones.append(in_zone)
        accelerators.append("nvidia-tesla-t4")
        accelerator_zones.append(in_zone)
    var prices = List[SkuPrice]()
    prices.append(_sku(_cores("n1"), UsageType.OnDemand, "0", 30000000))
    prices.append(_sku(_memory("n1"), UsageType.OnDemand, "0", 4000000))
    prices.append(_sku(_gpu("nvidia-tesla-t4"), UsageType.OnDemand, "0", 350000000))
    var quotas = List[QuotaMetric]()
    quotas.append(_quota("CPUS", UInt64(24), _used(UInt64(1))))
    quotas.append(_quota("NVIDIA_T4_GPUS", UInt64(4), _used(UInt64(2))))
    for step in range(len(types)):
        var at = step if forward else len(types) - 1 - step
        fake.add_machine_type(types[at].copy())
    for step in range(len(accelerators)):
        var at = step if forward else len(accelerators) - 1 - step
        fake.add_accelerator_type(accelerators[at], _zone(accelerator_zones[at]), UInt32(4))
    for step in range(len(prices)):
        var at = step if forward else len(prices) - 1 - step
        fake.add_price(_region(), prices[at].copy())
    for step in range(len(quotas)):
        var at = step if forward else len(quotas) - 1 - step
        fake.add_quota(_region(), quotas[at].copy())
    _add_a2_prices(fake)
    return fake^


def test_offer_order_is_stable() raises:
    """The same answers in another order give an identical offer list; the order
    is machine type, zone, accelerators (built in or none, then attached ones by
    name and number), then the configured order of the models; and a type listed
    twice in a zone gives its offers once."""
    var purchase = _list("spot", "on-demand")
    var one = _offers(_ordered(True), purchase)
    var other = _offers(_ordered(False), purchase)
    assert_equal(len(one), len(other))
    for i in range(len(one)):
        assert_true(one[i] == other[i], String(i) + ": " + one[i].id)
        assert_equal(String(one[i]), String(other[i]))
    var first_four = List[String]()
    for i in range(4):
        first_four.append(one[i].id + "@" + one[i].zone.value())
    assert_true(
        _is(
            first_four,
            "a2-highgpu-2g/spot@" + ZONE_A,
            "a2-highgpu-2g/on-demand@" + ZONE_A,
            "a2-highgpu-2g/spot@" + ZONE_B,
            "a2-highgpu-2g/on-demand@" + ZONE_B,
        )
    )
    var n1_zone_a = List[String]()
    for offer in one:
        if offer.id.startswith("n1-") and offer.zone.value() == ZONE_A:
            n1_zone_a.append(offer.id)
    assert_true(
        _is(
            n1_zone_a,
            "n1-standard-8+nvidia-tesla-t4x1/spot",
            "n1-standard-8+nvidia-tesla-t4x1/on-demand",
            "n1-standard-8+nvidia-tesla-t4x2/spot",
            "n1-standard-8+nvidia-tesla-t4x2/on-demand",
            "n1-standard-8+nvidia-tesla-t4x4/spot",
            "n1-standard-8+nvidia-tesla-t4x4/on-demand",
            "n1-standard-8+nvidia-tesla-v100x1/spot",
            "n1-standard-8+nvidia-tesla-v100x1/on-demand",
            "n1-standard-8+nvidia-tesla-v100x2/spot",
            "n1-standard-8+nvidia-tesla-v100x2/on-demand",
            "n1-standard-8+nvidia-tesla-v100x4/spot",
            "n1-standard-8+nvidia-tesla-v100x4/on-demand",
        )
    )
    var twice = _ordered(True)
    twice.add_machine_type(_a2(ZONE_A))
    twice.add_accelerator_type("nvidia-tesla-t4", _zone(ZONE_A), UInt32(4))
    var again = _offers(twice, purchase)
    assert_equal(len(again), len(one))
    for i in range(len(one)):
        assert_true(again[i] == one[i], String(i) + ": " + one[i].id)


def _reads_only(method: Method) -> Bool:
    return (
        method == Method.MachineTypes
        or method == Method.AcceleratorTypes
        or method == Method.Prices
        or method == Method.RegionQuotas
    )


def test_the_catalog_makes_only_read_calls() raises:
    """A full catalog (both models, two regions, quotas) makes only calls that
    read (none of the launch side's five), the machine and accelerator types
    once for the configured project and zones, the prices and the quotas once
    per region, and the name of each catalog method is the cloud's."""
    var fake = _priced()
    fake.add_machine_type(_a2(OTHER_ZONE))
    var zones = _list(ZONE_A, OTHER_ZONE)
    var settings = GceCatalogSettings.new(PROJECT, zones, _list("on-demand", "spot"), Optional[List[String]]())
    _ = _answer(fake, settings)
    var calls = fake.calls()
    for call in calls:
        assert_true(_reads_only(call.method), String(call.method))
    var names = List[String]()
    for call in calls:
        names.append(call.method.name())
    assert_true(
        _is(
            names,
            "machineTypes.aggregatedList",
            "acceleratorTypes.aggregatedList",
            "services.skus.list",
            "services.skus.list",
            "regions.get",
            "regions.get",
        )
    )
    var project = Project.new(PROJECT)
    for i in range(2):
        assert_true(calls[i].project.value() == project)
        assert_equal(len(calls[i].zones), 2)
        assert_true(calls[i].zones[0] == _zone(ZONE_A))
        assert_true(calls[i].zones[1] == _zone(OTHER_ZONE))
        assert_false(Bool(calls[i].region))
    var regions = List[String]()
    for i in range(2, 6):
        regions.append(calls[i].region.value().as_str())
        assert_equal(len(calls[i].zones), 0)
    assert_true(_is(regions, "region-one", "region-two", "region-one", "region-two"))
    assert_false(Bool(calls[2].project))
    assert_true(calls[4].project.value() == project)
    assert_equal(String(Method.MachineTypes), "machineTypes.aggregatedList")
    assert_equal(String(Method.AcceleratorTypes), "acceleratorTypes.aggregatedList")
    assert_equal(String(Method.Prices), "services.skus.list")
    assert_equal(String(Method.RegionQuotas), "regions.get")


def main() raises:
    test_offers_carry_price_as_integer_cents()
    test_an_unparseable_price_is_an_error_not_zero()
    test_quota_is_read_into_the_offer_and_never_filters_it()
    test_a_failed_quota_read_keeps_the_offers_without_a_quota()
    test_the_allow_list_selects_and_the_default_is_accelerator_types_only()
    test_the_purchase_finding_is_enforced()
    test_offer_order_is_stable()
    test_the_catalog_makes_only_read_calls()
    print("test_catalog_prices: PASS")
