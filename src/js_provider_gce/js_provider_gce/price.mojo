# =============================================================================
# price.mojo: prices in US cents per hour, from the Cloud Billing catalog's
# SKUs, with integer arithmetic on the `units` and `nanos` of each unit price:
# no float, so no rounding drift.
#
# The port of `price.rs` of the Rust crate js-provider-gce. A fraction of a
# cent rounds up, so an offer never states a price below what the SKUs add up
# to (and a price of a tenth of a cent is 1, never a free 0). A unit price that
# cannot be read is an error, never zero.
#
# A machine is priced by parts, as Compute Engine bills the series the table
# lists: its vCPUs at the series' core price, its memory at the series' memory
# price per GiB, and each accelerator, built in or attached, at the
# accelerator's price. The standard provisioning model reads the `OnDemand`
# SKUs and Spot the `Preemptible` ones. A series the table does not list is not
# priced: its offers are listed with no price. Left out on purpose are the
# series billed for a bundled Local SSD beside their parts (A2 Ultra, A3, A4),
# which the parts would price too low, and the series whose billing this
# package has not read from Google's documentation.
# =============================================================================

from js_types._debug import debug_quoted

from .api import PurchaseKind
from .error import ApiError
from .model import AttachedAccelerator, MachineTypeName, Money, PricedItem, SeriesName, SkuPrice, UsageType

# The only currency the catalog reads: offers are priced in US cents.
comptime _USD: StaticString = "USD"

# Billionths of a unit in one unit (`Money.nanos`).
comptime _NANOS: UInt128 = 1_000_000_000

# Billionths of a dollar in one cent.
comptime _NANOS_PER_CENT: UInt128 = 10_000_000

# MiB in a GiB: memory is priced per GiB-hour and stated in MiB.
comptime _MIB_PER_GIB: UInt128 = 1024

# The largest value of 128 bits.
comptime _MAX: UInt128 = ~UInt128(0)


@fieldwise_init
struct SeriesRow(Copyable, Movable):
    """One row of the series table: a machine type name prefix and the billing
    series whose core and memory SKUs price it."""

    # The prefix of the machine type's name.
    var prefix: String
    # The billing series.
    var series: String


def series_rows() -> List[SeriesRow]:
    """The series table, in its order: N1 (vCPUs and memory priced per series,
    GPUs attached by number and priced on their own), A2 Standard
    (`a2-highgpu-*` and `a2-megagpu-*`, which bundle no Local SSD) and G4
    (billed for its GPUs, vCPUs and memory, with its Titanium SSD billed
    apart)."""
    var rows = List[SeriesRow]()
    rows.append(SeriesRow(String("n1-"), String("n1")))
    rows.append(SeriesRow(String("a2-highgpu-"), String("a2")))
    rows.append(SeriesRow(String("a2-megagpu-"), String("a2")))
    rows.append(SeriesRow(String("g4-"), String("g4")))
    return rows^


def series_of(machine: MachineTypeName) -> Optional[String]:
    """The billing series of `machine`, if a row's prefix starts its name."""
    for row in series_rows():
        if machine.as_str().startswith(row.prefix):
            return Optional[String](row.series)
    return Optional[String]()


def nanos(money: Money) raises ApiError -> UInt128:
    """`money` in billionths of a US dollar. Raises `ApiError.Unreadable` when
    it is not in US dollars, its `units` are not the digits of a whole number
    that fits 64 bits (a sign is refused: a price is never negative), or its
    `nanos` are not 0 to 999,999,999."""
    var text = String(
        money.units,
        " units and ",
        money.nanos,
        " nanos of ",
        debug_quoted(money.currency),
        " is not a price in US dollars",
    )
    if money.currency != String(_USD):
        raise ApiError.Unreadable(text)
    var digits = money.units.as_bytes()
    if len(digits) == 0:
        raise ApiError.Unreadable(text)
    if money.nanos < 0 or money.nanos > 999_999_999:
        raise ApiError.Unreadable(text)
    var units = UInt128(0)
    for b in digits:
        if b < 0x30 or b > 0x39:
            raise ApiError.Unreadable(text)
        units = units * 10 + UInt128(b - 0x30)
        if units > UInt128(UInt64.MAX):
            raise ApiError.Unreadable(text)
    return units * _NANOS + UInt128(money.nanos)


def _usage_of(kind: PurchaseKind) -> UsageType:
    """The usage type whose SKUs price `kind`."""
    if kind == PurchaseKind.OnDemand:
        return UsageType.OnDemand
    return UsageType.Preemptible


def _mul_checked(a: UInt128, b: UInt128) -> Optional[UInt128]:
    """`a * b`, or none when it does not fit 128 bits."""
    if a == 0 or b == 0:
        return Optional[UInt128](UInt128(0))
    if a > _MAX // b:
        return Optional[UInt128]()
    return Optional[UInt128](a * b)


def _add_checked(a: UInt128, b: UInt128) -> Optional[UInt128]:
    """`a + b`, or none when it does not fit 128 bits."""
    if a > _MAX - b:
        return Optional[UInt128]()
    return Optional[UInt128](a + b)


@fieldwise_init
struct _Entry(Copyable, Movable):
    """One unit price: what it prices, how it is consumed, and the price in
    billionths of a dollar."""

    var item: PricedItem
    var usage: UsageType
    var price: UInt128


struct Prices(Copyable, Movable):
    """The unit prices of one region, in billionths of a dollar, by what they
    price and how. `Prices()` is the table with no price in it."""

    var _entries: List[_Entry]

    def __init__(out self):
        self._entries = List[_Entry]()

    @staticmethod
    def read(skus: List[SkuPrice]) raises ApiError -> Self:
        """The prices of `skus`. An item priced twice for one usage type (it
        should not be) takes the higher price, so the answer's order never
        matters. Raises `ApiError.Unreadable` naming the first unit price that
        cannot be read."""
        var table = Self()
        for sku in skus:
            var price = nanos(sku.unit_price)
            var found = False
            for i in range(len(table._entries)):
                if table._entries[i].item == sku.item and table._entries[i].usage == sku.usage:
                    found = True
                    if price > table._entries[i].price:
                        table._entries[i].price = price
                    break
            if not found:
                table._entries.append(_Entry(sku.item.copy(), sku.usage, price))
        return table^

    def _get(self, item: PricedItem, usage: UsageType) -> Optional[UInt128]:
        for entry in self._entries:
            if entry.item == item and entry.usage == usage:
                return Optional[UInt128](entry.price)
        return Optional[UInt128]()

    def hourly(
        self,
        machine: MachineTypeName,
        vcpus: UInt32,
        memory_mib: UInt64,
        accelerators: Optional[AttachedAccelerator],
        kind: PurchaseKind,
    ) -> Optional[UInt64]:
        """The price in cents per hour of a machine of the type `machine` with
        `vcpus` vCPUs, `memory_mib` MiB of memory and `accelerators` (a type
        and how many), bought as `kind`, rounded up to a whole cent. None when
        the type's series has no row, when a part has no SKU, or when the
        price does not fit 64 bits."""
        var usage = _usage_of(kind)
        var series = series_of(machine)
        if not series:
            return Optional[UInt64]()
        var name = SeriesName(series.value())
        var core = self._get(PricedItem.Cores(name), usage)
        if not core:
            return Optional[UInt64]()
        var memory = self._get(PricedItem.Memory(name), usage)
        if not memory:
            return Optional[UInt64]()
        var accelerator = UInt128(0)
        if accelerators:
            var attached = self._get(PricedItem.Accelerator(accelerators.value().type_name), usage)
            if not attached:
                return Optional[UInt64]()
            accelerator = attached.value() * UInt128(accelerators.value().count)
        # Everything in billionths of a dollar per hour. A unit price is below 2^64 x 10^9 (below 2^94)
        # and a count below 2^32, so each product is below 2^126 and their sum fits 128 bits; the memory
        # is added times 1024, so that memory priced per GiB and stated in MiB stays whole, and those
        # steps can overflow.
        var parts = core.value() * UInt128(vcpus) + accelerator
        var scaled = _mul_checked(parts, _MIB_PER_GIB)
        if not scaled:
            return Optional[UInt64]()
        var by_memory = _mul_checked(memory.value(), UInt128(memory_mib))
        if not by_memory:
            return Optional[UInt64]()
        var total = _add_checked(scaled.value(), by_memory.value())
        if not total:
            return Optional[UInt64]()
        var unit = _MIB_PER_GIB * _NANOS_PER_CENT
        var cents = total.value() // unit
        if total.value() % unit != 0:
            cents += 1
        if cents > UInt128(UInt64.MAX):
            return Optional[UInt64]()
        return Optional[UInt64](UInt64(cents))
