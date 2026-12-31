# =============================================================================
# test_translate.mojo: one machine type in one zone as offers: its
# architecture, the provisioning models it is sold on, the machine an offer
# starts from and the offers a sale of it makes.
#
# The port of the unit test of crates/js-provider-gce/src/translate.rs
# (each_table_row_is_reached_by_its_prefix), and two tests of what that file
# does and the Rust tests reach only through the catalog: the id an offer
# carries (`<type>/<model>`, `<type>+<accelerator>x<count>/<model>`, which the
# provider reads back in group 4) and the offers of one machine.
#
# The API these tests assume (js_provider_gce/translate.mojo):
#   arch_rows() -> List[ArchRow]; ArchRow(prefix: String, arch: Arch): the
#     sixteen rows of the Rust ARCH_ROWS table, in its order (Arch is
#     js_types.Arch).
#   sold_rows() -> List[SoldRow]; SoldRow(prefix: String, kinds:
#     List[PurchaseKind]): the six rows of SOLD_ROWS, in its order.
#   sold(machine: String, kind: PurchaseKind) -> Bool
#   Dropped: comptime values Arch and Unnamed (Equatable, Writable).
#   Machine(offer: Offer, unknown_accelerator: Optional[String]).
#   machine(info: MachineTypeInfo, accelerator: Optional[AttachedAccelerator])
#     raises Dropped -> Machine
#   offer_id(info: MachineTypeInfo, attached: Optional[AttachedAccelerator],
#     kind: PurchaseKind) -> String
#   offers_for(info: MachineTypeInfo, attached: Optional[AttachedAccelerator],
#     machine: Machine, prices: Prices, quotas: Optional[RegionQuotas],
#     purchase: List[PurchaseKind]) -> List[Offer]
# The records are those of model.mojo, `Prices` that of price.mojo and
# `RegionQuotas` that of quota.mojo.
#
# Catches: a row that maps to the other architecture, a stated architecture
# that loses to the table, a model table that leaks onto another series, an
# offer id the provider cannot read back, a provisioning model offered where
# the series is not sold on it, and offers out of the configured order.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import PriceUnit, Purchase
from js_types import ExecMode

from js_provider_gce.api import PurchaseKind
from js_provider_gce.model import (
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Zone,
)
from js_provider_gce.price import Prices
from js_provider_gce.quota import RegionQuotas
from js_provider_gce.translate import Dropped, arch_rows, machine, offer_id, offers_for, sold, sold_rows


def _info(name: String, stated: Optional[String]) raises -> MachineTypeInfo:
    var arch = Optional[ArchName]()
    if stated:
        arch = Optional[ArchName](ArchName(stated.value()))
    return MachineTypeInfo(
        name=MachineTypeName(name),
        zone=Zone.new("zone-one-a"),
        vcpus=UInt32(1),
        memory_mib=UInt64(1024),
        accelerators=List[AttachedAccelerator](),
        arch=arch^,
    )


def _no_attached() -> Optional[AttachedAccelerator]:
    return Optional[AttachedAccelerator]()


def _arch_of(info: MachineTypeInfo) raises -> String:
    return machine(info, _no_attached()).offer.arch


def _dropped(info: MachineTypeInfo, accelerator: Optional[AttachedAccelerator]) -> Optional[Dropped]:
    try:
        _ = machine(info, accelerator)
    except e:
        return Optional[Dropped](e)
    return Optional[Dropped]()


def _has(kinds: List[PurchaseKind], kind: PurchaseKind) -> Bool:
    for known in kinds:
        if known == kind:
            return True
    return False


def test_each_table_row_is_reached_by_its_prefix() raises:
    """Every row of the architecture table is reached by a type that starts
    with its prefix and states no architecture; a stated architecture wins over
    the table; an unspecified one with no row has no offer; and every row of the
    provisioning table holds only for the types it starts, so that the
    models the table does not name stay sold on both."""
    var rows = arch_rows()
    assert_equal(len(rows), 16)
    for row in rows:
        var got = _arch_of(_info(row.prefix + "standard-9", Optional[String]()))
        assert_equal(got, row.arch.name(), row.prefix)
    var stated = _info("a4x-highgpu-4g", Optional[String]("X86_64"))
    assert_equal(_arch_of(stated), "x86_64")
    var lower = _info("q9-standard-9", Optional[String]("ARM64"))
    assert_equal(_arch_of(lower), "arm64")
    var alias = _info("q9-standard-9", Optional[String]("AARCH64"))
    assert_equal(_arch_of(alias), "arm64")
    var unspecified = _dropped(
        _info("q9-standard-9", Optional[String]("ARCHITECTURE_UNSPECIFIED")), _no_attached()
    )
    assert_true(Bool(unspecified))
    assert_true(unspecified.value() == Dropped.Arch)
    var unstated = _dropped(_info("q9-standard-9", Optional[String]()), _no_attached())
    assert_true(unstated.value() == Dropped.Arch)
    assert_equal(len(sold_rows()), 6)
    for row in sold_rows():
        for kind in [PurchaseKind.OnDemand, PurchaseKind.Spot]:
            assert_equal(sold(row.prefix, kind), _has(row.kinds, kind), row.prefix)
    assert_true(sold("a3-highgpu-8g", PurchaseKind.OnDemand))
    assert_true(sold("a3-megagpu-8g", PurchaseKind.OnDemand))
    assert_true(sold("n1-standard-8", PurchaseKind.Spot))
    assert_false(sold("a4x-highgpu-4g", PurchaseKind.OnDemand))
    assert_false(sold("a4x-highgpu-4g", PurchaseKind.Spot))
    assert_false(sold("a4-highgpu-8g", PurchaseKind.OnDemand))
    assert_true(sold("a4-highgpu-8g", PurchaseKind.Spot))
    assert_false(sold("a3-highgpu-1g", PurchaseKind.OnDemand))
    assert_false(sold("a3-ultragpu-8g", PurchaseKind.OnDemand))


def test_an_offer_id_is_type_and_model_or_type_accelerator_and_model() raises:
    """An offer's id is the type, `/` and the provisioning model's name, and
    for attached accelerators the type, `+`, the accelerator type, `x`, the
    number, `/` and the model; the zone is not in it."""
    var plain = _info("a3-megagpu-8g", Optional[String]())
    assert_equal(offer_id(plain, _no_attached(), PurchaseKind.Spot), "a3-megagpu-8g/spot")
    assert_equal(offer_id(plain, _no_attached(), PurchaseKind.OnDemand), "a3-megagpu-8g/on-demand")
    var n1 = _info("n1-standard-8", Optional[String]())
    var attached = AttachedAccelerator(type_name=AcceleratorTypeName("nvidia-tesla-t4"), count=UInt32(2))
    assert_equal(
        offer_id(n1, Optional[AttachedAccelerator](attached.copy()), PurchaseKind.Spot),
        "n1-standard-8+nvidia-tesla-t4x2/spot",
    )
    assert_equal(
        offer_id(n1, Optional[AttachedAccelerator](attached^), PurchaseKind.OnDemand),
        "n1-standard-8+nvidia-tesla-t4x2/on-demand",
    )


def test_a_machine_states_its_size_platform_and_accelerator() raises:
    """The machine of a type is an offer with no id, price, purchase option or
    quota yet: its zone, whole vCPUs as thousandths, memory in bytes, no disk,
    Linux, the architecture, containers, no ISA level, available and priced in
    US cents; the pass-through spelling of an accelerator the table does not
    know is kept beside it and none for a known one, and an accelerator with no
    name drops the machine."""
    var info = _info("g2-standard-8", Optional[String]())
    info.vcpus = UInt32(8)
    info.memory_mib = UInt64(32768)
    var l4 = AttachedAccelerator(type_name=AcceleratorTypeName("nvidia-l4"), count=UInt32(1))
    var made = machine(info, Optional[AttachedAccelerator](l4^))
    var offer = made.offer.copy()
    assert_equal(offer.id, "")
    assert_equal(offer.zone.value(), "zone-one-a")
    assert_equal(offer.cpu_millis, UInt64(8000))
    assert_equal(offer.memory_bytes, UInt64(32768) << 20)
    assert_equal(offer.disk_bytes, UInt64(0))
    assert_equal(offer.os, "linux")
    assert_equal(offer.arch, "x86_64")
    assert_false(Bool(offer.isa_level))
    assert_true(offer.exec == ExecMode.Container)
    assert_false(Bool(offer.price_cents_per_hour))
    assert_true(offer.price_unit == PriceUnit.UsCents)
    assert_true(offer.available)
    assert_false(Bool(offer.purchase))
    assert_false(Bool(offer.quota))
    assert_false(Bool(offer.block))
    assert_equal(offer.accelerator.value().model.as_str(), "nvidia-l4")
    assert_equal(made.unknown_accelerator.value(), "nvidia-l4")

    var a100 = AttachedAccelerator(type_name=AcceleratorTypeName("nvidia-tesla-a100"), count=UInt32(2))
    var known = machine(info, Optional[AttachedAccelerator](a100^))
    assert_false(Bool(known.unknown_accelerator))
    assert_equal(known.offer.accelerator.value().model.as_str(), "nvidia-a100")
    var none = machine(info, _no_attached())
    assert_false(Bool(none.offer.accelerator))
    assert_false(Bool(none.unknown_accelerator))
    var nameless = AttachedAccelerator(type_name=AcceleratorTypeName("--"), count=UInt32(1))
    var refused = _dropped(info, Optional[AttachedAccelerator](nameless^))
    assert_true(Bool(refused))
    assert_true(refused.value() == Dropped.Unnamed)


def test_offers_follow_the_purchase_order_and_what_the_type_is_sold_on() raises:
    """The offers of one machine are one per provisioning model of the
    configured list, in its order, and for no model the series is not sold on;
    each carries its own id and purchase option; with no price and no quota
    read they are listed unpriced and with no quota."""
    var info = _info("a4-highgpu-8g", Optional[String]())
    var both = List[PurchaseKind]()
    both.append(PurchaseKind.Spot)
    both.append(PurchaseKind.OnDemand)
    var made = machine(info, _no_attached())
    var spot_only = offers_for(info, _no_attached(), made, Prices(), Optional[RegionQuotas](), both)
    assert_equal(len(spot_only), 1)
    assert_equal(spot_only[0].id, "a4-highgpu-8g/spot")
    assert_true(spot_only[0].purchase.value() == Purchase.Spot())

    var n1 = _info("n1-standard-8", Optional[String]())
    var n1_made = machine(n1, _no_attached())
    var offers = offers_for(n1, _no_attached(), n1_made, Prices(), Optional[RegionQuotas](), both)
    assert_equal(len(offers), 2)
    assert_equal(offers[0].id, "n1-standard-8/spot")
    assert_true(offers[0].purchase.value() == Purchase.Spot())
    assert_equal(offers[1].id, "n1-standard-8/on-demand")
    assert_true(offers[1].purchase.value() == Purchase.OnDemand())
    for offer in offers:
        assert_false(Bool(offer.price_cents_per_hour))
        assert_false(Bool(offer.quota))
        assert_equal(offer.cpu_millis, UInt64(1000))
    var none = offers_for(n1, _no_attached(), n1_made, Prices(), Optional[RegionQuotas](), List[PurchaseKind]())
    assert_equal(len(none), 0)


def main() raises:
    test_each_table_row_is_reached_by_its_prefix()
    test_an_offer_id_is_type_and_model_or_type_accelerator_and_model()
    test_a_machine_states_its_size_platform_and_accelerator()
    test_offers_follow_the_purchase_order_and_what_the_type_is_sold_on()
    print("test_translate: PASS")
