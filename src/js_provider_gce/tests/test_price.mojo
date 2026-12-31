# =============================================================================
# test_price.mojo: prices in US cents per hour, from the Cloud Billing
# catalog's SKUs, in integer arithmetic.
#
# The port of the three unit tests of crates/js-provider-gce/src/price.rs.
#
# The API these tests assume (js_provider_gce/price.mojo):
#   series_rows() -> List[SeriesRow]; SeriesRow(prefix: String, series: String):
#     the four rows of the Rust SERIES_ROWS table, in its order.
#   series_of(machine: MachineTypeName) -> Optional[String]
#   nanos(money: Money) raises ApiError -> UInt128: billionths of a US dollar.
#   Prices: Copyable; `Prices()` is the table with no price in it;
#     Prices.read(skus: List[SkuPrice]) raises ApiError -> Prices;
#     hourly(self, machine: MachineTypeName, vcpus: UInt32, memory_mib: UInt64,
#       accelerators: Optional[AttachedAccelerator], kind: PurchaseKind)
#       -> Optional[UInt64]: the accelerator type and how many.
#     Every step that can overflow 128 bits answers none.
# The records are those of model.mojo (Money, SkuPrice, PricedItem, SeriesName,
# UsageType, AttachedAccelerator) and PurchaseKind that of api.mojo.
#
# Catches: float drift, a sign or a fraction read as a price, an unreadable
# price read as zero, truncation instead of rounding up, a swapped usage type,
# an unpriced part read as free, an overflow that wraps, and a price that
# depends on the order of the answer.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_gce.api import PurchaseKind
from js_provider_gce.error import ApiError
from js_provider_gce.model import (
    AcceleratorTypeName,
    AttachedAccelerator,
    MachineTypeName,
    Money,
    PricedItem,
    SeriesName,
    SkuPrice,
    UsageType,
)
from js_provider_gce.price import Prices, nanos, series_of, series_rows


comptime _NANOS: UInt128 = 1_000_000_000
comptime _MOST = "18446744073709551615"


def _money(units: String, fraction: Int32) -> Money:
    return Money(currency="USD", units=units, nanos=fraction)


def _sku(var item: PricedItem, usage: UsageType, units: String, fraction: Int32) -> SkuPrice:
    return SkuPrice(item=item^, usage=usage, unit_price=_money(units, fraction))


def _series(name: String) -> SeriesName:
    return SeriesName(name)


def _nanos_error(money: Money) -> Optional[ApiError]:
    try:
        _ = nanos(money)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _unreadable(error: ApiError) -> Bool:
    return String(error).startswith("the answer cannot be read: ")


def _t4() -> AcceleratorTypeName:
    return AcceleratorTypeName("nvidia-tesla-t4")


def _one(count: UInt32) -> Optional[AttachedAccelerator]:
    return Optional[AttachedAccelerator](AttachedAccelerator(type_name=_t4(), count=count))


def test_units_and_nanos_become_billionths_of_a_dollar() raises:
    """Units and nanos become billionths of a dollar exactly, from zero to the
    largest that fits; what is not a price in US dollars is unreadable, with
    the whole value in the error: another currency, empty or signed or spaced
    or fractional units, units beyond 64 bits, and nanos below zero or of a
    whole unit."""
    assert_equal(nanos(_money("0", 0)), UInt128(0))
    assert_equal(nanos(_money("0", 1)), UInt128(1))
    assert_equal(nanos(_money("2", 500000000)), UInt128(2500000000))
    assert_equal(nanos(_money("0", 999999999)), UInt128(999999999))
    assert_equal(
        nanos(_money(_MOST, 999999999)),
        UInt128(UInt64.MAX) * _NANOS + UInt128(999999999),
    )
    var euro = Money(currency="EUR", units="1", nanos=Int32(0))
    var refused = _nanos_error(euro)
    assert_true(Bool(refused))
    assert_true(
        refused.value()
        == ApiError.Unreadable("1 units and 0 nanos of \"EUR\" is not a price in US dollars")
    )
    var bad_units: List[String] = ["", "-1", "+1", " 1", "1.5", "free", "18446744073709551616"]
    for units in bad_units:
        var found = _nanos_error(_money(units, 0))
        assert_true(Bool(found), "units " + units)
        assert_true(_unreadable(found.value()), "units " + units)
    var bad_nanos: List[Int32] = [-1, -500000000, 1000000000]
    for fraction in bad_nanos:
        var found = _nanos_error(_money("1", fraction))
        assert_true(Bool(found), String(fraction))
        assert_true(_unreadable(found.value()), String(fraction))
    var negative = _nanos_error(_money("-1", 0))
    assert_equal(
        String(negative.value()),
        "the answer cannot be read: -1 units and 0 nanos of \"USD\" is not a price in US dollars",
    )


def _n1_prices() raises -> Prices:
    var skus = List[SkuPrice]()
    skus.append(_sku(PricedItem.Cores(_series("n1")), UsageType.OnDemand, "0", 31611000))
    skus.append(_sku(PricedItem.Memory(_series("n1")), UsageType.OnDemand, "0", 4237000))
    skus.append(_sku(PricedItem.Accelerator(_t4()), UsageType.OnDemand, "0", 350000000))
    skus.append(_sku(PricedItem.Cores(_series("n1")), UsageType.Preemptible, "0", 6655000))
    skus.append(_sku(PricedItem.Memory(_series("n1")), UsageType.Preemptible, "0", 892000))
    return Prices.read(skus)


def _huge() raises -> Prices:
    var skus = List[SkuPrice]()
    skus.append(_sku(PricedItem.Cores(_series("n1")), UsageType.OnDemand, _MOST, 999999999))
    skus.append(_sku(PricedItem.Memory(_series("n1")), UsageType.OnDemand, _MOST, 999999999))
    skus.append(_sku(PricedItem.Accelerator(_t4()), UsageType.OnDemand, _MOST, 999999999))
    return Prices.read(skus)


def _twice(first: String, second: String) raises -> Prices:
    var skus = List[SkuPrice]()
    skus.append(_sku(PricedItem.Cores(_series("g4")), UsageType.OnDemand, first, 0))
    skus.append(_sku(PricedItem.Cores(_series("g4")), UsageType.OnDemand, second, 0))
    skus.append(_sku(PricedItem.Memory(_series("g4")), UsageType.OnDemand, "0", 0))
    return Prices.read(skus)


def _same(got: Optional[UInt64], want: UInt64, what: String) raises:
    assert_true(Bool(got), what + ": a price is expected")
    assert_equal(got.value(), want, what)


def _none(got: Optional[UInt64], what: String) raises:
    assert_false(Bool(got), what + ": no price is expected")


def test_a_machine_is_priced_by_its_parts() raises:
    """A machine is priced by its parts, rounded up to a cent: four vCPUs at
    $0.031611, 15 GiB at $0.004237 and one T4 at $0.35 make $0.539999, 54
    cents; Spot reads the preemptible SKUs; memory of a part of a GiB is
    priced in MiB; a type with no series row, a part with no SKU and a price
    beyond 64 bits are not priced; an item priced twice takes the higher price
    in either order; and an unreadable price fails the read."""
    var prices = _n1_prices()
    var n1 = MachineTypeName("n1-standard-4")
    var gib15 = UInt64(15) * 1024
    _same(prices.hourly(n1, UInt32(4), gib15, _one(1), PurchaseKind.OnDemand), 54, "on demand with a T4")
    _same(prices.hourly(n1, UInt32(4), gib15, Optional[AttachedAccelerator](), PurchaseKind.OnDemand), 19, "on demand")
    # 4 x 0.006655 + 15 x 0.000892 = 0.0400; no Spot T4 SKU, so with one it is unpriced.
    _same(prices.hourly(n1, UInt32(4), gib15, Optional[AttachedAccelerator](), PurchaseKind.Spot), 4, "spot")
    _none(prices.hourly(n1, UInt32(4), gib15, _one(1), PurchaseKind.Spot), "spot with a T4")
    # 512 MiB at $0.004237 per GiB-hour is a fraction of a cent: 1.
    _same(prices.hourly(n1, UInt32(0), UInt64(512), Optional[AttachedAccelerator](), PurchaseKind.OnDemand), 1, "512 MiB")
    _same(prices.hourly(n1, UInt32(0), UInt64(0), Optional[AttachedAccelerator](), PurchaseKind.OnDemand), 0, "nothing")
    var e2 = MachineTypeName("e2-standard-4")
    _none(prices.hourly(e2, UInt32(4), UInt64(1024), Optional[AttachedAccelerator](), PurchaseKind.OnDemand), "no series row")

    var huge = _huge()
    var none = Optional[AttachedAccelerator]()
    _none(huge.hourly(n1, UInt32(4), UInt64(0), none, PurchaseKind.OnDemand), "cents beyond 64 bits")
    _none(
        huge.hourly(n1, UInt32.MAX, UInt64(0), _one(UInt32.MAX), PurchaseKind.OnDemand),
        "parts times 1024",
    )
    _none(huge.hourly(n1, UInt32(0), UInt64.MAX, none, PurchaseKind.OnDemand), "memory beyond 128 bits")
    _none(
        huge.hourly(n1, UInt32(12000000), UInt64(12000000000), none, PurchaseKind.OnDemand),
        "their sum beyond 128 bits",
    )

    var g4 = MachineTypeName("g4-standard-48")
    var forward = _twice("1", "2")
    var backward = _twice("2", "1")
    _same(forward.hourly(g4, UInt32(1), UInt64(0), none, PurchaseKind.OnDemand), 200, "priced twice, low first")
    _same(backward.hourly(g4, UInt32(1), UInt64(0), none, PurchaseKind.OnDemand), 200, "priced twice, high first")

    var unreadable = List[SkuPrice]()
    unreadable.append(_sku(PricedItem.Cores(_series("n1")), UsageType.OnDemand, "x", 0))
    var failed = False
    try:
        _ = Prices.read(unreadable)
    except e:
        failed = _unreadable(e)
    assert_true(failed)
    _none(Prices().hourly(n1, UInt32(4), gib15, none, PurchaseKind.OnDemand), "no price at all")


def test_each_priced_series_is_found_by_its_prefix() raises:
    """Every row of the series table is reached by a machine type that starts
    with its prefix, and a type no row starts (A2 Ultra, A3, an E2, a bare
    `n1`) has none."""
    var rows = series_rows()
    assert_equal(len(rows), 4)
    for row in rows:
        var found = series_of(MachineTypeName(row.prefix + "9"))
        assert_true(Bool(found), row.prefix)
        assert_equal(found.value(), row.series, row.prefix)
    var unpriced: List[String] = ["a2-ultragpu-8g", "a3-highgpu-8g", "e2-standard-2", "n1"]
    for name in unpriced:
        assert_false(Bool(series_of(MachineTypeName(name))), name)


def main() raises:
    test_units_and_nanos_become_billionths_of_a_dollar()
    test_a_machine_is_priced_by_its_parts()
    test_each_priced_series_is_found_by_its_prefix()
    print("test_price: PASS")
