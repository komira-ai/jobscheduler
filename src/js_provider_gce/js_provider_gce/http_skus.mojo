# =============================================================================
# http_skus.mojo: the Cloud Billing reads of the SKUs of the Compute Engine
# service: which SKUs the catalog keeps, what each prices (read from its
# description) and its unit price.
#
# The port of `http/skus.rs` and `read_prices` of `http/catalog_calls.rs` of
# the Rust crate js-provider-gce. A SKU that is not read is left out, never an
# error; a SKU that is read and whose price cannot be read is an error, never
# a free price.
# =============================================================================

from json import JsonValue
from js_types import NVIDIA_B200

from .error import ApiError
from .http_call import Cloud, pct_encode
from .http_json import PageWalk, elements, member, next_token, text_of, unreadable
from .model import AcceleratorTypeName, Money, PricedItem, Region, SeriesName, SkuPrice, UsageType

# The name of Compute Engine in the Cloud Billing Catalog API (its public
# service id).
comptime COMPUTE_ENGINE_SERVICE = "services/6F81-5844-456A"
# The words that end what a description prices and begin where.
comptime _RUNNING_IN = " running in "


@fieldwise_init
struct SkuRow(Copyable, Movable):
    """One row of the table of SKUs: the words a SKU's description gives before
    ` running in <region group>`, and the item they price. A description is
    matched whole, so `Nvidia Tesla A100 GPU` never reads the `Nvidia Tesla
    A100 80GB GPU` SKU."""

    # The words.
    var words: String
    # The item.
    var item: PricedItem


def _row(mut rows: List[SkuRow], words: String, item: PricedItem):
    rows.append(SkuRow(words=words, item=item.copy()))


def _cores(series: String) -> PricedItem:
    return PricedItem.Cores(SeriesName(series))


def _memory(series: String) -> PricedItem:
    return PricedItem.Memory(SeriesName(series))


def _gpu(name: String) -> PricedItem:
    return PricedItem.Accelerator(AcceleratorTypeName(name))


def sku_rows() -> List[SkuRow]:
    """The table: the descriptions of the Cloud Billing Catalog API's SKUs of
    the Compute Engine service, as the Compute Engine pricing pages list them,
    and the item each prices. The series of the cores and memory are those the
    catalog prices; to price another, add its two rows here and its row to the
    price table."""
    var rows = List[SkuRow]()
    _row(rows, "N1 Predefined Instance Core", _cores("n1"))
    _row(rows, "N1 Predefined Instance Ram", _memory("n1"))
    _row(rows, "A2 Instance Core", _cores("a2"))
    _row(rows, "A2 Instance Ram", _memory("a2"))
    _row(rows, "G4 Instance Core", _cores("g4"))
    _row(rows, "G4 Instance Ram", _memory("g4"))
    _row(rows, "Nvidia Tesla T4 GPU", _gpu("nvidia-tesla-t4"))
    _row(rows, "Nvidia Tesla P4 GPU", _gpu("nvidia-tesla-p4"))
    _row(rows, "Nvidia Tesla V100 GPU", _gpu("nvidia-tesla-v100"))
    _row(rows, "Nvidia Tesla A100 GPU", _gpu("nvidia-tesla-a100"))
    _row(rows, "Nvidia Tesla A100 80GB GPU", _gpu("nvidia-a100-80gb"))
    _row(rows, "Nvidia L4 GPU", _gpu("nvidia-l4"))
    _row(rows, "Nvidia H100 80GB GPU", _gpu("nvidia-h100-80gb"))
    _row(rows, "Nvidia H100 Mega 80GB GPU", _gpu("nvidia-h100-mega-80gb"))
    _row(rows, "Nvidia RTX PRO 6000 GPU", _gpu("nvidia-rtx-pro-6000"))
    # Google's name of the B200 is the family's own spelling.
    _row(rows, "Nvidia B200 GPU", _gpu(String(NVIDIA_B200)))
    return rows^


def item(description: String) -> Optional[PricedItem]:
    """The item the SKU `description` prices, when a row of the table reads it:
    the words before ` running in `, after the lead-in of a Spot SKU
    (`Spot Preemptible ` or `Preemptible `) when there is one."""
    var words = description
    var leads: List[String] = ["Spot Preemptible ", "Preemptible "]
    for lead in leads:
        if description.startswith(lead):
            words = String(description[byte = lead.byte_length() : description.byte_length()])
            break
    var at = words.find(_RUNNING_IN).or_else(-1)
    if at < 0:
        return Optional[PricedItem]()
    var what = String(words[byte=0:at])
    var rows = sku_rows()
    for row in rows:
        if row.words == what:
            return Optional[PricedItem](row.item.copy())
    return Optional[PricedItem]()


def _usage(sku: JsonValue) -> Optional[UsageType]:
    """The usage type a SKU's `category.usageType` names, when the catalog
    reads it."""
    var category = member(sku, "category")
    if category:
        var found = member(category.value(), "usageType")
        if found:
            var name = text_of(found.value())
            if name and name.value() == "OnDemand":
                return Optional[UsageType](UsageType.OnDemand)
            if name and name.value() == "Preemptible":
                return Optional[UsageType](UsageType.Preemptible)
    return Optional[UsageType]()


def _offered_in(sku: JsonValue, region: Region) -> Bool:
    """Whether the SKU is offered in `region`."""
    var regions = member(sku, "serviceRegions")
    if not regions:
        return False
    for name in elements(regions.value()):
        var found = text_of(name)
        if found and found.value() == region.as_str():
            return True
    return False


def _first_pricing_rates(sku: JsonValue) raises ApiError -> List[JsonValue]:
    """The `tieredRates` of the first pricing of `sku`."""
    var pricings = member(sku, "pricingInfo")
    if pricings:
        var all = elements(pricings.value())
        if len(all) > 0:
            var expression = member(all[0], "pricingExpression")
            if expression:
                var rates = member(expression.value(), "tieredRates")
                if rates and rates.value().is_array():
                    var rows = elements(rates.value())
                    if len(rows) > 0:
                        return rows^
    raise unreadable("a SKU has no tiered rates")


def _starts_at_zero(rate: JsonValue) -> Bool:
    """Whether a tier starts at zero usage: it states no start (proto3 JSON
    leaves out a zero) or states the number zero."""
    var start = member(rate, "startUsageAmount")
    if not start:
        return True
    try:
        return start.value().is_number() and start.value().as_float64() == 0.0
    except:
        return False


def _whole_i64(value: JsonValue) -> Optional[Int64]:
    """The whole number `value` is, when it is a JSON number written with no
    fraction or exponent and fits 64 bits."""
    try:
        if value.is_number() and value.is_integral_number():
            return Optional[Int64](value.as_int64())
    except:
        pass
    return Optional[Int64]()


def _money(price: JsonValue) raises ApiError -> Money:
    """The `Money` a `unitPrice` holds. `units` is the int64 as a string, or a
    number; absent it is zero, as is an absent `nanos`."""
    var currency = Optional[String]()
    var code = member(price, "currencyCode")
    if code:
        currency = text_of(code.value())
    if not currency:
        raise unreadable("a unit price has no currency")
    var units = String("0")
    var found_units = member(price, "units")
    if found_units:
        var as_text = text_of(found_units.value())
        var as_number = _whole_i64(found_units.value())
        if as_text:
            units = as_text.take()
        elif as_number:
            units = String(as_number.value())
        else:
            raise unreadable("units of a unit price is not a whole number")
    var nanos = Int32(0)
    var found_nanos = member(price, "nanos")
    if found_nanos:
        var wide = _whole_i64(found_nanos.value())
        if not wide or wide.value() < Int64(Int32.MIN) or wide.value() > Int64(Int32.MAX):
            raise unreadable("nanos of a unit price is not a whole number")
        nanos = Int32(wide.value())
    return Money(currency=currency.take(), units=units^, nanos=nanos)


def _unit_price(sku: JsonValue) raises ApiError -> Money:
    """The unit price of the first pricing's tier that starts at zero usage."""
    for rate in _first_pricing_rates(sku):
        if not _starts_at_zero(rate):
            continue
        var price = member(rate, "unitPrice")
        if not price:
            raise unreadable("a rate has no unit price")
        return _money(price.value())
    raise unreadable("a SKU has no rate that starts at zero")


def read(sku: JsonValue, region: Region) raises ApiError -> Optional[SkuPrice]:
    """The SKU a Cloud Billing answer entry describes, when it is offered in
    `region`, is consumed on demand or as Spot, and a row of the table reads
    its description; nothing when it is not.

    Raises `Unreadable` when the SKU is one the catalog keeps and its price
    cannot be read: no rate that starts at zero, or a unit price without a
    currency or with units or nanos that are not whole numbers."""
    if not _offered_in(sku, region):
        return Optional[SkuPrice]()
    var usage = _usage(sku)
    var description = member(sku, "description")
    if not usage or not description:
        return Optional[SkuPrice]()
    var words = text_of(description.value())
    if not words:
        return Optional[SkuPrice]()
    var priced = item(words.value())
    if not priced:
        return Optional[SkuPrice]()
    return Optional[SkuPrice](SkuPrice(item=priced.take(), usage=usage.value(), unit_price=_unit_price(sku)))


def read_prices(cloud: Cloud, region: Region) raises ApiError -> List[SkuPrice]:
    """`services.skus.list` of the Compute Engine service in US dollars, every
    page, kept as `read` keeps a SKU of `region`."""
    var out = List[SkuPrice]()
    var walk = PageWalk()
    while True:
        var query = String("currencyCode=USD&pageSize=5000")
        if walk.token:
            query += String("&pageToken=", pct_encode(walk.token.value()))
        var answer = cloud.get_billing(String("/v1/", COMPUTE_ENGINE_SERVICE, "/skus"), query)
        var skus = member(answer, "skus")
        if not skus or not skus.value().is_array():
            raise unreadable("skus is missing")
        for sku in elements(skus.value()):
            var found = read(sku, region)
            if found:
                out.append(found.take())
        if walk.advance(next_token(answer)):
            return out^
