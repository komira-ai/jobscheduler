# =============================================================================
# price.mojo: prices in US cents per hour, read from the decimal text of the
# cloud's answers with integer arithmetic: no float, so no rounding drift. A
# fraction of a cent rounds up, so an offer never states a price below what
# the cloud charges (and a price of a tenth of a cent is 1, never a free 0).
# Text that is not a decimal is an error, never zero.
#
# The port of `price.rs` of the Rust crate js-provider-ec2. The Rust
# `BTreeMap` tables are lists with one entry per key, ordered by key.
# =============================================================================

from js_types._debug import debug_quoted

from .error import ApiError
from .model import BlockOffering, InstanceType, TypePrice, Zone, ZonePrice

comptime _USD: StaticString = "USD"
comptime _MAX: UInt64 = ~UInt64(0)


@fieldwise_init
struct TypeCents(Copyable, Movable):
    """The on-demand price of an instance type, in US cents per hour."""

    # The type.
    var instance_type: InstanceType
    # The price, in cents.
    var cents: UInt64


@fieldwise_init
struct ZoneCents(Copyable, Movable):
    """The spot price of an instance type in a zone, in US cents per hour."""

    # The type.
    var instance_type: InstanceType
    # The zone.
    var zone: Zone
    # The price, in cents.
    var cents: UInt64


def _unreadable(text: String) -> ApiError:
    return ApiError.Unreadable(debug_quoted(text) + " is not a price in US dollars")


def _is_digits(bytes: Span[UInt8, _]) -> Bool:
    for b in bytes:
        if b < 0x30 or b > 0x39:
            return False
    return True


def cents_from_decimal(text: String) raises ApiError -> UInt64:
    """The price `text`, decimal dollars, in cents, a fraction of a cent
    rounded up (`1.5000` is 150, `0.0010` is 1). Raises `Unreadable`,
    quoting the text, when it is not a decimal (a sign, an exponent, no digit
    before the point, a second point) or its cents do not fit 64 bits."""
    var bytes = text.as_bytes()
    var point = len(bytes)
    for i in range(len(bytes)):
        if bytes[i] == 0x2E:
            point = i
            break
    var whole = bytes[0:point]
    var fraction = bytes[min(point + 1, len(bytes)) : len(bytes)]
    if len(whole) == 0 or not _is_digits(whole) or not _is_digits(fraction):
        raise _unreadable(text)
    var dollars = UInt64(0)
    for b in whole:
        var digit = UInt64(b - 0x30)
        if dollars > (_MAX - digit) // 10:
            raise _unreadable(text)
        dollars = dollars * 10 + digit
    if dollars > _MAX // 100:
        raise _unreadable(text)
    var tenths = UInt64(0)
    var hundredths = UInt64(0)
    var rest = UInt64(0)
    for i in range(len(fraction)):
        var digit = UInt64(fraction[i] - 0x30)
        if i == 0:
            tenths = digit
        elif i == 1:
            hundredths = digit
        elif digit > 0:
            rest = 1
    var extra = tenths * 10 + hundredths + rest
    var base = dollars * 100
    if base > _MAX - extra:
        raise _unreadable(text)
    return base + extra


def on_demand(prices: List[TypePrice]) raises ApiError -> List[TypeCents]:
    """The on-demand prices in cents, one entry per type, ordered by type
    name; a type priced twice takes the higher price. An unreadable price
    fails the whole table."""
    var table = List[TypeCents]()
    for price in prices:
        var cents = cents_from_decimal(price.usd_per_hour)
        var at = len(table)
        for i in range(len(table)):
            if table[i].instance_type >= price.instance_type:
                at = i
                break
        if at < len(table) and table[at].instance_type == price.instance_type:
            if cents > table[at].cents:
                table[at].cents = cents
        else:
            table.insert(at, TypeCents(price.instance_type.copy(), cents))
    return table^


def spot(prices: List[ZonePrice]) raises ApiError -> List[ZoneCents]:
    """The spot prices in cents, one entry per type and zone, ordered by type
    name and then zone name; a pair priced twice takes the higher price. An
    unreadable price fails the whole table."""
    var table = List[ZoneCents]()
    for price in prices:
        var cents = cents_from_decimal(price.usd_per_hour)
        var at = len(table)
        for i in range(len(table)):
            var entry = table[i].instance_type.copy()
            if entry > price.instance_type or (entry == price.instance_type and table[i].zone >= price.zone):
                at = i
                break
        if (
            at < len(table)
            and table[at].instance_type == price.instance_type
            and table[at].zone == price.zone
        ):
            if cents > table[at].cents:
                table[at].cents = cents
        else:
            table.insert(at, ZoneCents(price.instance_type.copy(), price.zone.copy(), cents))
    return table^


def upfront(offering: BlockOffering) raises ApiError -> UInt64:
    """The upfront price of a Capacity Block in cents. A block priced in
    another currency is `Unreadable`, naming the block and the currency."""
    if offering.currency == _USD:
        return cents_from_decimal(offering.upfront_fee)
    raise ApiError.Unreadable(
        "capacity block " + offering.id + " is priced in " + debug_quoted(offering.currency) + ", not USD"
    )


def hourly_share(upfront_cents: UInt64, instances: UInt32, minutes: UInt64) -> Optional[UInt64]:
    """The price of a block per instance hour, in cents, rounded up: its
    upfront price over its instance hours. None when the block has no instance
    or no time, or the numbers overflow."""
    var count = UInt64(instances)
    if count == 0 or minutes == 0 or minutes > _MAX // count:
        return None
    var machine_minutes = count * minutes
    if upfront_cents > _MAX // 60:
        return None
    var numerator = upfront_cents * 60
    var share = numerator // machine_minutes
    if numerator % machine_minutes > 0:
        share += 1
    return Optional[UInt64](share)
