# =============================================================================
# test_translate.mojo: one instance type as offers: the machine an instance type
# is, and the offers a sale of it makes: one per zone and purchase option for
# on-demand and spot, one per Capacity Block offering.
#
# The Rust crate tests this module only through the catalog (translate.rs is
# `pub(crate)`); these tests port the offer-shape parts of the catalog tests
# arch_is_stated_on_every_offer, a_gpu_with_no_name_has_no_offer,
# an_offer_states_the_type_in_the_vocabulary,
# an_unknown_gpu_name_passes_through_unchanged, one_offer_per_type_zone_and_
# purchase_option, the purchase and order parts of the_purchase_finding_is_
# enforced and offer_order_is_stable (crates/js-provider-ec2/tests/catalog.rs),
# and the machine half of gpu_names_translate_to_canonical_models
# (crates/js-provider-ec2/src/gpu.rs). The same behaviours run once more through
# the catalog in test_catalog.mojo and test_catalog_offers.mojo.
#
# The API these tests assume (js_provider_ec2/translate.mojo):
#   Dropped comptime values Arch and Unnamed (Equatable, Writable).
#   Machine(offer: Offer, unknown_gpu: Optional[String]).
#   machine(info: InstanceTypeInfo) raises Dropped -> Machine
#   SpotCents(zone: Zone, cents: UInt64); QuotaOf(kind: PurchaseKind, quota: Quota);
#   BlockSale(offering: BlockOffering, upfront_cents: UInt64);
#   Sale(zones: List[Zone], on_demand: Optional[UInt64], spot: List[SpotCents],
#     quota: List[QuotaOf], blocks: List[BlockSale]): the zones are ascending and
#     distinct (the Rust BTreeSet), the blocks are in the order their offers are
#     wanted (the catalog sorts them by zone, then id).
#   offers_for(machine: Machine, instance_type: InstanceType, sale: Sale,
#     purchase: List[PurchaseKind]) -> List[Offer]
# The model records are in model.mojo: InstanceTypeInfo(name, vcpus: UInt32,
# memory_mib: UInt64, architectures: List[ArchName], gpus: List[GpuInfo],
# instance_storage_gb: Optional[UInt64], bare_metal: Bool), ArchName(name),
# GpuInfo(name, manufacturer, count, memory_mib).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    BlockTerms,
    Demand,
    Dimension,
    Offer,
    PriceUnit,
    Purchase,
    Quota,
    QuotaLimit,
)
from js_types import AcceleratorNeed, ExecMode, JobNetwork, Model, Resources

from js_provider_ec2.api import PurchaseKind
from js_provider_ec2.gpu import gpu_rows
from js_provider_ec2.model import ArchName, BlockOffering, GpuInfo, InstanceType, InstanceTypeInfo, Zone
from js_provider_ec2.translate import (
    BlockSale,
    Dropped,
    QuotaOf,
    Sale,
    SpotCents,
    machine,
    offers_for,
)


comptime _MIB: UInt64 = 1 << 20


def _nvidia(name: String, count: UInt32, memory_mib: UInt64) -> GpuInfo:
    return GpuInfo(name=name, manufacturer="NVIDIA", count=count, memory_mib=memory_mib)


def _kind(name: String, vcpus: UInt32, arches: List[String], var gpus: List[GpuInfo]) -> InstanceTypeInfo:
    """An instance type of `vcpus` vCPUs and 4 GiB per vCPU on `arches`."""
    var names = List[ArchName]()
    for arch in arches:
        names.append(ArchName(arch))
    return InstanceTypeInfo(
        name=InstanceType(name),
        vcpus=vcpus,
        memory_mib=UInt64(vcpus) * 4096,
        architectures=names^,
        gpus=gpus^,
        instance_storage_gb=Optional[UInt64](),
        bare_metal=False,
    )


def _gpus(gpu: GpuInfo) -> List[GpuInfo]:
    var out = List[GpuInfo]()
    out.append(gpu.copy())
    return out^


def _arches(a: String) -> List[String]:
    var out = List[String]()
    out.append(a)
    return out^


def _arches2(a: String, b: String) -> List[String]:
    var out = _arches(a)
    out.append(b)
    return out^


def _a100() -> InstanceTypeInfo:
    var info = _kind("p9.24xlarge", 96, _arches("x86_64"), _gpus(_nvidia("A100", 8, 40960)))
    info.instance_storage_gb = Optional[UInt64](8000)
    return info^


def _drop_of(info: InstanceTypeInfo) -> Optional[Dropped]:
    try:
        _ = machine(info)
    except e:
        return Optional[Dropped](e^)
    return Optional[Dropped]()


def _arch_of(info: InstanceTypeInfo) raises -> String:
    return machine(info).offer.arch


def _zones(*names: String) -> List[Zone]:
    var out = List[Zone]()
    for name in names:
        out.append(Zone(name))
    return out^


def _sale(var zones: List[Zone]) -> Sale:
    return Sale(
        zones=zones^,
        on_demand=Optional[UInt64](),
        spot=List[SpotCents](),
        quota=List[QuotaOf](),
        blocks=List[BlockSale](),
    )


def _block(id: String, zone: String, count: UInt32) -> BlockOffering:
    return BlockOffering(
        id=id,
        instance_type=InstanceType("p9.24xlarge"),
        zone=Zone(zone),
        instance_count=count,
        start_unix_seconds=1_800_000_000,
        duration_minutes=24 * 60,
        upfront_fee="1",
        currency="USD",
    )


def _kinds(*kinds: PurchaseKind) -> List[PurchaseKind]:
    var out = List[PurchaseKind]()
    for kind in kinds:
        out.append(kind.copy())
    return out^


def _ids(offers: List[Offer]) -> List[String]:
    var out = List[String]()
    for offer in offers:
        out.append(offer.id + " @ " + offer.zone.value())
    return out^


def _quota(limit: UInt32, in_use: Optional[UInt32]) -> Quota:
    return Quota(vcpus=Optional[QuotaLimit](QuotaLimit(limit=limit, in_use=in_use)), accelerators=None)


def _wanting(model: String, count: UInt32) raises -> Demand:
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


def test_a_machine_states_the_type_in_the_vocabulary() raises:
    """A type states its name as the offer id, no zone, whole vCPUs as
    thousandths, memory and the instance store in bytes, the A100's canonical
    accelerator, Linux, containers, no ISA level, no price, no purchase, no
    quota and no block, and is available. It catches a unit slip (MiB, GB,
    thousandths) or a field the catalog is meant to fill later that is filled
    here."""
    var made = machine(_a100())
    var offer = made.offer.copy()
    assert_equal(offer.id, "p9.24xlarge")
    assert_false(Bool(offer.zone))
    assert_equal(offer.cpu_millis, UInt64(96_000))
    assert_equal(offer.memory_bytes, UInt64(96 * 4096) << 20)
    assert_equal(offer.disk_bytes, UInt64(8_000_000_000_000))
    var accelerator = offer.accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), "nvidia-a100")
    assert_equal(accelerator.count, UInt32(8))
    assert_equal(accelerator.memory_per_device.value(), UInt64(40) << 30)
    assert_equal(offer.os, "linux")
    assert_equal(offer.arch, "x86_64")
    assert_true(offer.exec == ExecMode.Container)
    assert_false(Bool(offer.isa_level))
    assert_false(Bool(offer.price_cents_per_hour))
    assert_true(offer.price_unit == PriceUnit.UsCents)
    assert_true(offer.available)
    assert_false(Bool(offer.purchase))
    assert_false(Bool(offer.quota))
    assert_false(Bool(offer.block))
    assert_false(Bool(made.unknown_gpu))


def test_a_type_with_no_instance_store_and_no_gpu_states_neither() raises:
    """A type with no instance store states no disk, and one with no GPU
    states no accelerator and no unknown spelling. It catches a disk or an
    accelerator made up for a type that has none."""
    var made = machine(_kind("c9.large", 2, _arches("x86_64"), List[GpuInfo]()))
    assert_equal(made.offer.disk_bytes, UInt64(0))
    assert_false(Bool(made.offer.accelerator))
    assert_false(Bool(made.unknown_gpu))
    assert_equal(made.offer.cpu_millis, UInt64(2000))
    assert_equal(made.offer.memory_bytes, UInt64(2 * 4096) << 20)


def test_sizes_that_overflow_saturate_instead_of_wrapping() raises:
    """A memory or an instance store too large for 64 bits of bytes states
    the largest size, never a wrapped small one. It catches an unchecked
    multiplication."""
    var info = _kind("c9.huge", 1, _arches("x86_64"), List[GpuInfo]())
    info.memory_mib = ~UInt64(0)
    info.instance_storage_gb = Optional[UInt64](~UInt64(0))
    var made = machine(info)
    assert_equal(made.offer.memory_bytes, ~UInt64(0))
    assert_equal(made.offer.disk_bytes, ~UInt64(0))


def test_arch_is_stated_as_x86_64_or_arm64_and_nothing_else() raises:
    """An `arm64` type states `arm64` (never `aarch64`), a type that lists
    `i386` beside `x86_64` states `x86_64`, a type that lists both `arm64` and
    `x86_64` states the first listed, an `aarch64` alias states `arm64`.
    It catches an architecture that is defaulted, copied as the cloud spells
    it, or taken from the wrong entry."""
    assert_equal(_arch_of(_kind("g9.x86", 4, _arches("x86_64"), List[GpuInfo]())), "x86_64")
    assert_equal(_arch_of(_kind("g9g.arm", 4, _arches("arm64"), List[GpuInfo]())), "arm64")
    assert_equal(_arch_of(_kind("g9.old", 4, _arches2("i386", "x86_64"), List[GpuInfo]())), "x86_64")
    assert_equal(_arch_of(_kind("g9.both", 4, _arches2("arm64", "x86_64"), List[GpuInfo]())), "arm64")
    assert_equal(_arch_of(_kind("g9.alias", 4, _arches("aarch64"), List[GpuInfo]())), "arm64")


def test_a_type_with_no_architecture_the_scheduler_runs_is_dropped() raises:
    """A type that lists only `i386`, only the Mac architectures, or none has
    no machine and is dropped as an architecture. It catches an offer for a
    host nothing can run on."""
    var names: List[String] = ["i386", "x86_64_mac", "arm64_mac"]
    for name in names:
        var dropped = _drop_of(_kind("g9.nope", 4, _arches(name), List[GpuInfo]()))
        assert_true(Bool(dropped), name)
        assert_true(dropped.value() == Dropped.Arch, name)
    var none = _drop_of(_kind("g9.none", 4, List[String](), List[GpuInfo]()))
    assert_true(Bool(none))
    assert_true(none.value() == Dropped.Arch)


def test_a_gpu_with_no_name_is_dropped_as_unnamed() raises:
    """A type whose GPU has no letter or digit in its name or its maker is
    dropped as unnamed, not translated to an offer with no model. It catches a
    panic or an offer with an empty model."""
    var nameless = _nvidia("", 1, 1024)
    nameless.manufacturer = "--"
    var dropped = _drop_of(_kind("g9.nameless", 4, _arches("x86_64"), _gpus(nameless)))
    assert_true(Bool(dropped))
    assert_true(dropped.value() == Dropped.Unnamed)
    assert_true(Dropped.Arch != Dropped.Unnamed)


def test_an_unknown_gpu_name_passes_through_unchanged() raises:
    """A type whose GPU name is in no row of the table states an accelerator
    whose model is its own lower-case `-` spelling with the memory the cloud
    states, reports that spelling, and fits a request for exactly that
    spelling and no canonical model. It catches an unknown name mapped to the
    nearest known model, or one that is not reported."""
    var info = _kind("g9.sample", 16, _arches("x86_64"), _gpus(_nvidia("Sample-9 X", 2, 24576)))
    var made = machine(info)
    assert_equal(made.unknown_gpu.value(), "nvidia-sample-9-x")
    var accelerator = made.offer.accelerator.value().copy()
    assert_equal(accelerator.model.as_str(), "nvidia-sample-9-x")
    assert_equal(accelerator.vendor.as_str(), "nvidia")
    assert_equal(accelerator.count, UInt32(2))
    assert_equal(accelerator.memory_per_device.value(), UInt64(24576) * _MIB)
    assert_false(Bool(_miss(made.offer, _wanting("nvidia-sample-9-x", 2))))
    var canonical: List[String] = ["nvidia-a100", "nvidia-h100", "nvidia-a10"]
    for name in canonical:
        var miss = _miss(made.offer, _wanting(name, 2))
        assert_true(Bool(miss), name)
        assert_true(miss.value() == Dimension.AcceleratorModel, name)


def test_every_gpu_row_gives_an_offer_stating_its_accelerator() raises:
    """For every row of the GPU table, a type built with that GPU has a
    machine whose accelerator is the row's canonical accelerator (the row's
    spelling, the count, the memory) and which reports no unknown spelling.
    It catches a row the translation reaches but the machine does not carry."""
    for row in gpu_rows():
        var info = _kind(
            "p9.sample", 96, _arches("x86_64"), _gpus(_nvidia(row.name, 4, row.memory_mib))
        )
        info.gpus[0].manufacturer = row.manufacturer
        var made = machine(info)
        assert_false(Bool(made.unknown_gpu), row.spelling)
        var accelerator = made.offer.accelerator.value().copy()
        assert_equal(accelerator.variant.value().as_str(), row.spelling)
        assert_equal(accelerator.count, UInt32(4))
        assert_equal(accelerator.memory_per_device.value(), row.memory_mib * _MIB)


def test_one_offer_per_zone_for_on_demand_and_spot() raises:
    """A machine sold in three zones with on-demand and spot has six offers
    with distinct (id, zone) pairs, an on-demand and a spot one per zone, each
    stating its zone and its purchase option; with on-demand alone it has
    three, and with no purchase option none. It catches options emitted
    unasked, collapsed, or zones merged."""
    var made = machine(_a100())
    var sale = _sale(_zones("zone-a", "zone-b", "zone-c"))
    var both = offers_for(made, InstanceType("p9.24xlarge"), sale, _kinds(PurchaseKind.OnDemand, PurchaseKind.Spot))
    assert_equal(len(both), 6)
    var seen = List[String]()
    for offer in both:
        var key = offer.id + " @ " + offer.zone.value()
        for earlier in seen:
            assert_true(earlier != key, key)
        seen.append(key)
        if offer.id == "p9.24xlarge/on-demand":
            assert_true(offer.purchase.value() == Purchase.OnDemand())
        else:
            assert_equal(offer.id, "p9.24xlarge/spot")
            assert_true(offer.purchase.value() == Purchase.Spot())
        assert_true(offer.available)
        assert_equal(offer.cpu_millis, UInt64(96_000))
    var one = offers_for(made, InstanceType("p9.24xlarge"), sale, _kinds(PurchaseKind.OnDemand))
    assert_equal(len(one), 3)
    assert_equal(len(offers_for(made, InstanceType("p9.24xlarge"), sale, List[PurchaseKind]())), 0)


def test_a_type_sold_in_no_zone_has_no_on_demand_or_spot_offer() raises:
    """A machine no zone offers has no on-demand or spot offer, even with
    prices; its blocks still have theirs. It catches an unoffered type listed
    as available."""
    var made = machine(_a100())
    var sale = _sale(List[Zone]())
    sale.on_demand = Optional[UInt64](100)
    sale.blocks.append(BlockSale(_block("cb-1", "zone-a", 1), 100))
    var kinds = _kinds(PurchaseKind.OnDemand, PurchaseKind.Spot, PurchaseKind.CapacityBlock)
    var offers = offers_for(made, InstanceType("p9.24xlarge"), sale, kinds)
    assert_equal(len(offers), 1)
    assert_equal(offers[0].id, "p9.24xlarge/capacity-block/cb-1")


def test_the_price_of_each_option_is_its_own() raises:
    """The on-demand price is the type's for every zone, the spot price is
    the zone's own (and none in a zone with no spot price, never the on-demand
    price), and an unpriced offer is still listed with no price. It catches
    the on-demand price used for spot, and unpriced offers dropped."""
    var made = machine(_a100())
    var sale = _sale(_zones("zone-a", "zone-b"))
    sale.on_demand = Optional[UInt64](150)
    sale.spot.append(SpotCents(Zone("zone-a"), 46))
    sale.spot.append(SpotCents(Zone("zone-c"), 7))
    var offers = offers_for(made, InstanceType("p9.24xlarge"), sale, _kinds(PurchaseKind.OnDemand, PurchaseKind.Spot))
    assert_equal(len(offers), 4)
    for offer in offers:
        var zone = offer.zone.value()
        if offer.id.endswith("/on-demand"):
            assert_equal(offer.price_cents_per_hour.value(), UInt64(150), zone)
        elif zone == "zone-a":
            assert_equal(offer.price_cents_per_hour.value(), UInt64(46))
        else:
            assert_false(Bool(offer.price_cents_per_hour), zone)
    var unpriced = offers_for(made, InstanceType("p9.24xlarge"), _sale(_zones("zone-a")), _kinds(PurchaseKind.OnDemand))
    assert_equal(len(unpriced), 1)
    assert_false(Bool(unpriced[0].price_cents_per_hour))


def test_the_quota_of_an_option_is_attached_to_its_offers_only() raises:
    """The quota of on-demand goes on every on-demand offer and the quota of
    spot on every spot offer; an option with no quota entry has none; a
    capacity block offer carries none. It catches one quota shared by the
    options, or a quota on a block."""
    var made = machine(_a100())
    var sale = _sale(_zones("zone-a", "zone-b"))
    sale.quota.append(QuotaOf(PurchaseKind.OnDemand, _quota(48, Optional[UInt32](8))))
    sale.blocks.append(BlockSale(_block("cb-1", "zone-a", 1), 100))
    var kinds = _kinds(PurchaseKind.OnDemand, PurchaseKind.Spot, PurchaseKind.CapacityBlock)
    var offers = offers_for(made, InstanceType("p9.24xlarge"), sale, kinds)
    assert_equal(len(offers), 5)
    var on_demand = 0
    for offer in offers:
        if offer.id == "p9.24xlarge/on-demand":
            on_demand += 1
            assert_true(offer.quota.value() == _quota(48, Optional[UInt32](8)))
        else:
            assert_false(Bool(offer.quota), offer.id)
    assert_equal(on_demand, 2)
    var spot_sale = _sale(_zones("zone-a"))
    spot_sale.quota.append(QuotaOf(PurchaseKind.Spot, _quota(32, Optional[UInt32]())))
    var spot = offers_for(made, InstanceType("p9.24xlarge"), spot_sale, _kinds(PurchaseKind.Spot))
    assert_true(spot[0].quota.value() == _quota(32, Optional[UInt32]()))


def test_a_capacity_block_offer_states_the_terms_of_its_offering() raises:
    """A capacity block offer has the id of type, option and offering, the
    offering's zone, the block's terms with the upfront fee in cents, the
    block purchase, and the upfront fee spread over the instance hours as its
    price: 10001 cents for 2 instances over a day is 209 cents an hour, and
    8640000 cents for 18 instances is 20000. It catches a price that ignores
    the instance count or the length, or terms copied wrongly."""
    var made = machine(_kind("p9e.36xlarge", 144, _arches("arm64"), _gpus(_nvidia("Sample Grace", 4, 196608))))
    var sale = _sale(_zones("zone-a"))
    sale.blocks.append(BlockSale(_block("cb-a", "zone-b", 2), 10001))
    sale.blocks.append(BlockSale(_block("cb-b", "zone-b", 18), 8_640_000))
    var offers = offers_for(made, InstanceType("p9e.36xlarge"), sale, _kinds(PurchaseKind.CapacityBlock))
    assert_equal(len(offers), 2)
    assert_equal(offers[0].id, "p9e.36xlarge/capacity-block/cb-a")
    assert_equal(offers[0].zone.value(), "zone-b")
    assert_equal(offers[0].price_cents_per_hour.value(), UInt64(209))
    assert_true(
        offers[0].block.value()
        == BlockTerms(
            offering="cb-a",
            start_unix_seconds=1_800_000_000,
            duration_minutes=24 * 60,
            upfront_cents=10001,
            instances=2,
        )
    )
    assert_true(offers[0].purchase.value() == Purchase.CapacityBlock())
    assert_equal(offers[1].id, "p9e.36xlarge/capacity-block/cb-b")
    assert_equal(offers[1].price_cents_per_hour.value(), UInt64(20000))
    assert_equal(offers[1].block.value().instances, UInt32(18))
    for offer in offers:
        assert_equal(offer.arch, "arm64")
        assert_false(Bool(offer.quota))


def test_a_block_of_no_instance_is_listed_without_a_price() raises:
    """A block offering of no instance has no price per hour and is still
    listed with its terms. It catches a division by zero or a dropped
    offer."""
    var made = machine(_a100())
    var sale = _sale(List[Zone]())
    sale.blocks.append(BlockSale(_block("cb-0", "zone-a", 0), 100))
    var offers = offers_for(made, InstanceType("p9.24xlarge"), sale, _kinds(PurchaseKind.CapacityBlock))
    assert_equal(len(offers), 1)
    assert_false(Bool(offers[0].price_cents_per_hour))
    assert_equal(offers[0].block.value().instances, UInt32(0))


def test_offers_are_ordered_by_zone_then_purchase_order_then_offering() raises:
    """Offers are ordered by zone, then in the order of the configured
    purchase options, then in the order of the offerings: in zone b the spot
    offer comes first, then the blocks cb-1 and cb-2, then on-demand, for a
    configuration of spot, capacity-block, on-demand. It catches an order that
    follows the option's kind or the order the options were computed in."""
    var made = machine(_a100())
    var sale = _sale(_zones("zone-a", "zone-b"))
    sale.blocks.append(BlockSale(_block("cb-3", "zone-a", 1), 10))
    sale.blocks.append(BlockSale(_block("cb-1", "zone-b", 1), 10))
    sale.blocks.append(BlockSale(_block("cb-2", "zone-b", 1), 10))
    var kinds = _kinds(PurchaseKind.Spot, PurchaseKind.CapacityBlock, PurchaseKind.OnDemand)
    var found = _ids(offers_for(made, InstanceType("p9.24xlarge"), sale, kinds))
    var want: List[String] = [
        "p9.24xlarge/spot @ zone-a",
        "p9.24xlarge/capacity-block/cb-3 @ zone-a",
        "p9.24xlarge/on-demand @ zone-a",
        "p9.24xlarge/spot @ zone-b",
        "p9.24xlarge/capacity-block/cb-1 @ zone-b",
        "p9.24xlarge/capacity-block/cb-2 @ zone-b",
        "p9.24xlarge/on-demand @ zone-b",
    ]
    assert_equal(len(found), len(want))
    for i in range(len(want)):
        assert_equal(found[i], want[i])


def main() raises:
    test_a_machine_states_the_type_in_the_vocabulary()
    test_a_type_with_no_instance_store_and_no_gpu_states_neither()
    test_sizes_that_overflow_saturate_instead_of_wrapping()
    test_arch_is_stated_as_x86_64_or_arm64_and_nothing_else()
    test_a_type_with_no_architecture_the_scheduler_runs_is_dropped()
    test_a_gpu_with_no_name_is_dropped_as_unnamed()
    test_an_unknown_gpu_name_passes_through_unchanged()
    test_every_gpu_row_gives_an_offer_stating_its_accelerator()
    test_one_offer_per_zone_for_on_demand_and_spot()
    test_a_type_sold_in_no_zone_has_no_on_demand_or_spot_offer()
    test_the_price_of_each_option_is_its_own()
    test_the_quota_of_an_option_is_attached_to_its_offers_only()
    test_a_capacity_block_offer_states_the_terms_of_its_offering()
    test_a_block_of_no_instance_is_listed_without_a_price()
    test_offers_are_ordered_by_zone_then_purchase_order_then_offering()
    print("test_translate: PASS")
