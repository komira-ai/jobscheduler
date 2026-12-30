# =============================================================================
# test_catalog_offers.mojo: what the cloud's answers become: the offers of the
# catalog, one by one: the architecture, the GPU, the vocabulary of one offer,
# one offer per type, zone and purchase option, the prices in integer cents.
#
# The port of arch_is_stated_on_every_offer, a_gpu_with_no_name_has_no_offer,
# an_offer_states_the_type_in_the_vocabulary,
# an_unknown_gpu_name_passes_through_unchanged,
# one_offer_per_type_zone_and_purchase_option,
# a_type_with_no_zone_offering_has_no_offer, offers_carry_price_as_integer_cents
# and an_unparseable_price_is_an_error_not_zero
# (crates/js-provider-ec2/tests/catalog.rs). The failure, quota, allow-list,
# block, order and settings tests of that file are test_catalog.mojo. Every
# fixture is written by hand from the documented answer shapes; the instance
# types, region and zones are made up, not EC2's.
#
# The API these tests assume are those of test_catalog.mojo and test_fake.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Demand, Dimension, Offer, Purchase
from js_types import AcceleratorNeed, ExecMode, JobNetwork, Model, Resources

from js_provider_ec2.api import Action
from js_provider_ec2.catalog import CatalogAnswer, Ec2Catalog, Ec2CatalogSettings
from js_provider_ec2.fake import FakeEc2
from js_provider_ec2.model import ArchName, GpuInfo, InstanceType, InstanceTypeInfo


comptime REGION = "region-one"
comptime ZONE_A = "region-one-a"
comptime ZONE_B = "region-one-b"
comptime ZONE_C = "region-one-c"


def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item)
    return out^


def _nvidia(name: String, count: UInt32, memory_mib: UInt64) -> GpuInfo:
    return GpuInfo(name=name, manufacturer="NVIDIA", count=count, memory_mib=memory_mib)


def _kind(name: String, vcpus: UInt32, arch: String, var gpus: List[GpuInfo]) -> InstanceTypeInfo:
    """An instance type of `vcpus` vCPUs and 4 GiB per vCPU on `arch`."""
    var arches = List[ArchName]()
    arches.append(ArchName(arch))
    return InstanceTypeInfo(
        name=InstanceType(name),
        vcpus=vcpus,
        memory_mib=UInt64(vcpus) * 4096,
        architectures=arches^,
        gpus=gpus^,
        instance_storage_gb=Optional[UInt64](),
        bare_metal=False,
    )


def _one_gpu(gpu: GpuInfo) -> List[GpuInfo]:
    var out = List[GpuInfo]()
    out.append(gpu.copy())
    return out^


def _a100_type(name: String) -> InstanceTypeInfo:
    var info = _kind(name, 96, "x86_64", _one_gpu(_nvidia("A100", 8, 40960)))
    info.instance_storage_gb = Optional[UInt64](8000)
    return info^


def _with_arches(var info: InstanceTypeInfo, first: String, second: String) -> InstanceTypeInfo:
    info.architectures = List[ArchName]()
    info.architectures.append(ArchName(first))
    info.architectures.append(ArchName(second))
    return info^


def _settings(purchase: List[String]) raises -> Ec2CatalogSettings:
    return Ec2CatalogSettings.new(REGION, purchase, Optional[List[String]](), Optional[UInt32](24))


def _allowing(purchase: List[String], names: List[String]) raises -> Ec2CatalogSettings:
    return Ec2CatalogSettings.new(REGION, purchase, Optional[List[String]](names.copy()), Optional[UInt32](24))


def _catalog(fake: FakeEc2, settings: Ec2CatalogSettings) raises -> CatalogAnswer:
    return Ec2Catalog[FakeEc2](fake.copy(), settings.copy()).catalog()


def _offers(fake: FakeEc2, purchase: List[String]) raises -> List[Offer]:
    return _catalog(fake, _settings(purchase)).offers.copy()


def _failure_text(fake: FakeEc2, settings: Ec2CatalogSettings) -> String:
    try:
        _ = Ec2Catalog[FakeEc2](fake.copy(), settings.copy()).catalog()
    except e:
        return String(e)
    return "no failure"


def _priced() -> FakeEc2:
    """A fake with one A100 type offered in every zone, priced on demand and on
    spot in each."""
    var fake = FakeEc2()
    fake.add_instance_type(_a100_type("p9.24xlarge"))
    var zones: List[String] = [ZONE_A, ZONE_B, ZONE_C]
    for zone in zones:
        fake.add_zone_offering("p9.24xlarge", zone)
        fake.add_spot_price("p9.24xlarge", zone, "9.8")
    fake.add_on_demand_price("p9.24xlarge", "32.7726")
    return fake^


def _offer_named(offers: List[Offer], id: String, zone: String) -> Optional[Offer]:
    for offer in offers:
        if offer.id == id and offer.zone.value() == zone:
            return Optional[Offer](offer.copy())
    return Optional[Offer]()


def _price(offers: List[Offer], id: String, zone: String) raises -> Optional[UInt64]:
    var found = _offer_named(offers, id, zone)
    assert_true(Bool(found), id + " in " + zone)
    return found.value().price_cents_per_hour


def _wanting(model: String, count: UInt32) raises -> Demand:
    """A demand for `count` accelerators of `model`, as a request that books
    them states it."""
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse(model))
    need.count = count
    return Demand(
        resources=Resources.new(UInt64(1000), UInt64(1) << 30, UInt64(count), Optional[String](model)),
        disk_bytes=None,
        os=Optional[String]("linux"),
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=Optional[AcceleratorNeed](need^),
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _miss(offer: Offer, demand: Demand) -> Optional[Dimension]:
    try:
        offer.fit(demand)
    except miss:
        return Optional[Dimension](miss)
    return Optional[Dimension]()


def _arch_of(offers: List[Offer], type_name: String) -> List[String]:
    var out = List[String]()
    for offer in offers:
        if offer.id == type_name + "/on-demand":
            out.append(offer.arch)
    return out^



def test_arch_is_stated_on_every_offer() raises:
    """Every offer states an architecture, `x86_64` or `arm64` and nothing
    else: an `arm64` type's offers are `arm64` (never `aarch64`), the
    Grace-class type's are `arm64`, a type that lists `i386` beside `x86_64`
    is `x86_64`, a type that lists both `arm64` and `x86_64` states the first
    listed, and an `i386`-only and the two Mac types have no offer. It catches
    an architecture that is defaulted, copied as the cloud spells it, or
    missing."""
    var fake = FakeEc2()
    var infos = List[InstanceTypeInfo]()
    infos.append(_kind("g9.x86", 4, "x86_64", _one_gpu(_nvidia("T4", 1, 16384))))
    infos.append(_kind("g9g.arm", 4, "arm64", _one_gpu(_nvidia("T4", 1, 16384))))
    infos.append(_with_arches(_kind("g9.old", 4, "i386", _one_gpu(_nvidia("T4", 1, 16384))), "i386", "x86_64"))
    infos.append(_with_arches(_kind("g9.both", 4, "arm64", _one_gpu(_nvidia("T4", 1, 16384))), "arm64", "x86_64"))
    infos.append(_kind("g9.alias", 4, "aarch64", _one_gpu(_nvidia("T4", 1, 16384))))
    infos.append(_kind("g9.i386", 4, "i386", _one_gpu(_nvidia("T4", 1, 16384))))
    infos.append(_kind("mac9.metal", 4, "x86_64_mac", _one_gpu(_nvidia("T4", 1, 16384))))
    infos.append(_kind("mac9m.metal", 4, "arm64_mac", _one_gpu(_nvidia("T4", 1, 16384))))
    infos.append(_kind("p9e-sample.36xlarge", 144, "arm64", _one_gpu(_nvidia("Sample Grace", 4, 196608))))
    for info in infos:
        fake.add_zone_offering(info.name.as_str(), ZONE_A)
        fake.add_instance_type(info.copy())
    var offers = _offers(fake, _strs("on-demand"))
    for offer in offers:
        assert_true(offer.arch == "x86_64" or offer.arch == "arm64", offer.arch)
    var x86 = _arch_of(offers, "g9.x86")
    assert_equal(len(x86), 1)
    assert_equal(x86[0], "x86_64")
    assert_equal(_arch_of(offers, "g9g.arm")[0], "arm64")
    assert_equal(_arch_of(offers, "g9.old")[0], "x86_64")
    assert_equal(_arch_of(offers, "g9.both")[0], "arm64")
    assert_equal(_arch_of(offers, "g9.alias")[0], "arm64")
    assert_equal(_arch_of(offers, "p9e-sample.36xlarge")[0], "arm64")
    assert_equal(len(_arch_of(offers, "g9.i386")), 0)
    assert_equal(len(_arch_of(offers, "mac9.metal")), 0)
    assert_equal(len(_arch_of(offers, "mac9m.metal")), 0)
    assert_equal(len(offers), 6)


def test_a_gpu_with_no_name_has_no_offer() raises:
    """A type whose GPU has no letter or digit in its name or maker has no
    offer, while the catalog still holds the others. It catches a panic or an
    offer with no model."""
    var fake = _priced()
    var nameless = _kind("g9.nameless", 4, "x86_64", _one_gpu(_nvidia("", 1, 1024)))
    nameless.gpus[0].manufacturer = "--"
    fake.add_instance_type(nameless^)
    fake.add_zone_offering("g9.nameless", ZONE_A)
    var offers = _offers(fake, _strs("on-demand"))
    assert_equal(len(offers), 3)
    for offer in offers:
        assert_equal(offer.id, "p9.24xlarge/on-demand")


def test_an_offer_states_the_type_in_the_vocabulary() raises:
    """One offer states the id of type and purchase option, the zone as its
    own field, whole vCPUs as thousandths, memory and the instance store in
    bytes, the A100's canonical accelerator, Linux, containers, no ISA level,
    available, no block; a type with no instance store states no disk and a
    type with no GPU no accelerator. It catches a unit slip or a field left to
    the cloud's spelling."""
    var fake = _priced()
    fake.add_instance_type(_kind("c9.large", 2, "x86_64", List[GpuInfo]()))
    fake.add_zone_offering("c9.large", ZONE_A)
    var offers = _catalog(fake, _allowing(_strs("on-demand"), _strs("p9.24xlarge", "c9.large"))).offers.copy()
    var a100 = _offer_named(offers, "p9.24xlarge/on-demand", ZONE_A).value().copy()
    assert_equal(a100.zone.value(), ZONE_A)
    assert_equal(a100.cpu_millis, UInt64(96_000))
    assert_equal(a100.memory_bytes, UInt64(96 * 4096) << 20)
    assert_equal(a100.disk_bytes, UInt64(8_000_000_000_000))
    var accelerator = a100.accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), "nvidia-a100")
    assert_equal(accelerator.count, UInt32(8))
    assert_equal(accelerator.memory_per_device.value(), UInt64(40) << 30)
    assert_equal(a100.os, "linux")
    assert_true(a100.exec == ExecMode.Container)
    assert_false(Bool(a100.isa_level))
    assert_true(a100.available)
    assert_false(Bool(a100.block))
    var cpu = _offer_named(offers, "c9.large/on-demand", ZONE_A).value().copy()
    assert_equal(cpu.disk_bytes, UInt64(0))
    assert_false(Bool(cpu.accelerator))


def test_an_unknown_gpu_name_passes_through_unchanged() raises:
    """A type whose GPU name is in no row of the table has offers whose
    accelerator model is its own spelling in the lower-case `-` form, with the
    memory the cloud states; a request for exactly that spelling fits the
    offer and a request for a canonical model does not. It catches an unknown
    name dropped, mapped to the nearest known model, or a panic."""
    var fake = FakeEc2()
    fake.add_instance_type(_kind("g9.sample", 16, "x86_64", _one_gpu(_nvidia("Sample-9 X", 2, 24576))))
    fake.add_zone_offering("g9.sample", ZONE_A)
    var offers = _offers(fake, _strs("on-demand"))
    assert_equal(len(offers), 1)
    var offer = offers[0].copy()
    var accelerator = offer.accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), "nvidia-sample-9-x")
    assert_equal(accelerator.vendor.as_str(), "nvidia")
    assert_equal(accelerator.count, UInt32(2))
    assert_equal(accelerator.memory_per_device.value(), UInt64(24576) << 20)
    assert_false(Bool(_miss(offer, _wanting("nvidia-sample-9-x", 2))))
    var canonical: List[String] = ["nvidia-a100", "nvidia-h100", "nvidia-a10"]
    for name in canonical:
        var miss = _miss(offer, _wanting(name, 2))
        assert_true(Bool(miss), name)
        assert_true(miss.value() == Dimension.AcceleratorModel, name)


def test_one_offer_per_type_zone_and_purchase_option() raises:
    """A type offered in three zones with `purchase = ["on-demand", "spot"]`
    has six offers with distinct (id, zone) pairs, an on-demand and a spot one
    per zone; with `purchase = ["on-demand"]` three and no spot offer, and the
    spot prices are read only for the catalog that lists spot. It catches
    options emitted unasked, collapsed, or zones merged."""
    var fake = _priced()
    var both = _offers(fake, _strs("on-demand", "spot"))
    assert_equal(len(both), 6)
    var zones: List[String] = [ZONE_A, ZONE_B, ZONE_C]
    for zone in zones:
        var on_demand = _offer_named(both, "p9.24xlarge/on-demand", zone)
        var spot = _offer_named(both, "p9.24xlarge/spot", zone)
        assert_true(Bool(on_demand), zone)
        assert_true(Bool(spot), zone)
        assert_true(on_demand.value().purchase.value() == Purchase.OnDemand())
        assert_true(spot.value().purchase.value() == Purchase.Spot())
    var one = _offers(fake, _strs("on-demand"))
    assert_equal(len(one), 3)
    for offer in one:
        assert_true(offer.purchase.value() == Purchase.OnDemand())
    var spot_reads = 0
    for call in fake.calls():
        if call.action == Action.DescribeSpotPriceHistory():
            spot_reads += 1
    assert_equal(spot_reads, 1)


def test_a_type_with_no_zone_offering_has_no_offer() raises:
    """A type returned by `DescribeInstanceTypes` that no zone offers has no
    on-demand or spot offer, whatever its prices. It catches an unoffered type
    listed as available."""
    var fake = _priced()
    fake.add_instance_type(_a100_type("p9.unoffered"))
    fake.add_on_demand_price("p9.unoffered", "1")
    var offers = _offers(fake, _strs("on-demand", "spot"))
    assert_equal(len(offers), 6)
    for offer in offers:
        assert_false(offer.id.startswith("p9.unoffered"), offer.id)


def test_offers_carry_price_as_integer_cents() raises:
    """Prices `1.5000`, `32.7726` and `0.0010` dollars an hour are 150, 3278
    and 1 cents (a fraction of a cent rounded up); a spot price comes from its
    own zone and not from the on-demand price; an offer with no price is still
    listed, with no price. It catches float rounding drift, the on-demand
    price used for spot, and unpriced offers dropped."""
    var fake = FakeEc2()
    var names: List[String] = ["g9.a", "g9.b", "g9.c", "g9.d"]
    var usd: List[String] = ["1.5000", "32.7726", "0.0010", ""]
    for i in range(4):
        fake.add_instance_type(_kind(names[i], 4, "x86_64", _one_gpu(_nvidia("T4", 1, 16384))))
        fake.add_zone_offering(names[i], ZONE_A)
        fake.add_zone_offering(names[i], ZONE_B)
        if usd[i] != "":
            fake.add_on_demand_price(names[i], usd[i])
    fake.add_spot_price("g9.a", ZONE_A, "0.4512")
    fake.add_spot_price("g9.a", ZONE_B, "0.4400")
    fake.add_spot_price("g9.b", ZONE_C, "7")
    var offers = _offers(fake, _strs("on-demand", "spot"))
    assert_equal(_price(offers, "g9.a/on-demand", ZONE_A).value(), UInt64(150))
    assert_equal(_price(offers, "g9.b/on-demand", ZONE_A).value(), UInt64(3278))
    assert_equal(_price(offers, "g9.c/on-demand", ZONE_B).value(), UInt64(1))
    assert_false(Bool(_price(offers, "g9.d/on-demand", ZONE_A)))
    assert_equal(_price(offers, "g9.a/spot", ZONE_A).value(), UInt64(46))
    assert_equal(_price(offers, "g9.a/spot", ZONE_B).value(), UInt64(44))
    # `g9.b` has a spot price only in a zone that does not offer it.
    assert_false(Bool(_price(offers, "g9.b/spot", ZONE_A)))
    assert_false(Bool(_price(offers, "g9.d/spot", ZONE_B)))
    assert_equal(len(offers), 16)
    for offer in offers:
        assert_true(offer.available)


def test_an_unparseable_price_is_an_error_not_zero() raises:
    """A price that is not a decimal fails the catalog as unreadable, naming
    the call it came from, on demand and on spot. It catches an unreadable
    price become a free offer."""
    var on_demand = _priced()
    on_demand.add_on_demand_price("p9.24xlarge", "free")
    assert_equal(
        _failure_text(on_demand, _settings(_strs("on-demand"))),
        'GetProducts failed: the answer cannot be read: "free" is not a price in US dollars',
    )
    var spot = _priced()
    spot.add_spot_price("p9.24xlarge", ZONE_B, "1,25")
    assert_equal(
        _failure_text(spot, _settings(_strs("spot"))),
        'DescribeSpotPriceHistory failed: the answer cannot be read: "1,25" is not a price in US dollars',
    )


def main() raises:
    test_arch_is_stated_on_every_offer()
    test_a_gpu_with_no_name_has_no_offer()
    test_an_offer_states_the_type_in_the_vocabulary()
    test_an_unknown_gpu_name_passes_through_unchanged()
    test_one_offer_per_type_zone_and_purchase_option()
    test_a_type_with_no_zone_offering_has_no_offer()
    test_offers_carry_price_as_integer_cents()
    test_an_unparseable_price_is_an_error_not_zero()
    print("test_catalog_offers: PASS")
