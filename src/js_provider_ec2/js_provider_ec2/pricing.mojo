# =============================================================================
# pricing.mojo: the two JSON services beside EC2: the Pricing API's
# `GetProducts`, for the on-demand price of every instance type, and Service
# Quotas' `GetServiceQuota`, for the vCPU quota of a family of instance types.
#
# The port of `http/pricing.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from aws_core import AwsClock, AwsHttpTransport
from json import JsonValue, parse_json_value

from .api import PurchaseKind
from .error import ApiError
from .exchange import PRICING_REGION, Exchange, Pager
from .model import InstanceType, Region, TypePrice, VcpuQuota
from .quota import QuotaFamily
from .reading import unreadable

# The operation that lists products.
comptime _GET_PRODUCTS: StaticString = "AWSPriceListService.GetProducts"

# The operation that reads one quota, as Service Quotas names it in
# `x-amz-target` (its version is a protocol constant of the cloud).
comptime QUOTAS_TARGET: String = "ServiceQuotasV20190624.GetServiceQuota"

# The page size asked of `GetProducts`.
comptime _PRODUCTS_PAGE: Int = 100

# The error code Service Quotas answers for a quota the account has no entry
# for.
comptime _NO_QUOTA: StaticString = "NoSuchResourceException"


def quota_code(family: QuotaFamily, purchase: PurchaseKind) -> Optional[String]:
    """The code of the quota of `family` for `purchase`, when the cloud lists
    one: the running on-demand instances, and the spot instance requests where
    the cloud lists a quota for them (Amazon EC2 instance type quotas, in the EC2
    instance types guide)."""
    var on_demand: List[String] = [
        "L-1216C47A",
        "L-6E869C2A",
        "L-74FC7D96",
        "L-DB2E81BA",
        "L-F7808C92",
        "L-43DA4232",
        "L-1945791B",
        "L-417A185B",
        "L-2C3B7624",
        "L-7295265B",
    ]
    # The empty text is a family with no spot quota.
    var spot: List[String] = [
        "L-34B43A08",
        "L-85EED4F7",
        "L-88CF9481",
        "L-3819A6DF",
        "",
        "",
        "L-B5D1601B",
        "L-7212CCBC",
        "L-6B0D517C",
        "L-E3A00192",
    ]
    if purchase == PurchaseKind.OnDemand:
        return Optional[String](on_demand[family._v])
    if purchase == PurchaseKind.Spot and spot[family._v].byte_length() > 0:
        return Optional[String](spot[family._v])
    return Optional[String]()


def _filter(field: String, value: String) raises -> JsonValue:
    var out = JsonValue.empty_object()
    out.set_member("Type", JsonValue.from_string("TERM_MATCH"))
    out.set_member("Field", JsonValue.from_string(field))
    out.set_member("Value", JsonValue.from_string(value))
    return out^


def _products_body(region: Region, token: Optional[String]) raises ApiError -> JsonValue:
    """The body of a `GetProducts` request for Linux, shared tenancy, no
    pre-installed software and used capacity, from the page of `token`."""
    try:
        var filters = JsonValue.empty_array()
        filters.push(_filter("regionCode", region.as_str()))
        filters.push(_filter("operatingSystem", "Linux"))
        filters.push(_filter("tenancy", "Shared"))
        filters.push(_filter("preInstalledSw", "NA"))
        filters.push(_filter("capacitystatus", "Used"))
        var body = JsonValue.empty_object()
        body.set_member("ServiceCode", JsonValue.from_string("AmazonEC2"))
        body.set_member("FormatVersion", JsonValue.from_string("aws_v1"))
        body.set_member("MaxResults", JsonValue.from_i64(Int64(_PRODUCTS_PAGE)))
        body.set_member("Filters", filters^)
        if token:
            body.set_member("NextToken", JsonValue.from_string(token.value()))
        return body^
    except:
        raise ApiError.Transport("the request cannot be written")


def _hourly_usd(product: JsonValue) -> Optional[String]:
    """`pricePerUnit.USD` of the hourly (`Hrs`) price dimension of an on-demand
    term."""
    try:
        var offers = product.get("terms").get("OnDemand")
        if not offers.is_object():
            return Optional[String]()
        for i in range(offers.num_members()):
            var offer = offers.value_at(i)
            if not offer.has("priceDimensions"):
                continue
            var dimensions = offer.get("priceDimensions")
            if not dimensions.is_object():
                continue
            for j in range(dimensions.num_members()):
                var dimension = dimensions.value_at(j)
                if dimension.has("unit") and dimension.get("unit").is_string() and dimension.get("unit").as_string() == "Hrs":
                    return Optional[String](dimension.get("pricePerUnit").get("USD").as_string())
        return Optional[String]()
    except:
        return Optional[String]()


def _product(entry: JsonValue) raises ApiError -> Optional[TypePrice]:
    """The price of the product a `PriceList` entry holds (the entry is a JSON
    document in a string), or none when the product states no hourly on-demand
    price."""
    if not entry.is_string():
        raise unreadable("a price list entry is not text")
    var product: JsonValue
    try:
        product = parse_json_value(entry.as_string())
    except:
        raise unreadable("a price list entry is not JSON")
    var name = String()
    try:
        name = product.get("product").get("attributes").get("instanceType").as_string()
    except:
        raise unreadable("a product has no instance type")
    var usd = _hourly_usd(product)
    if not usd:
        return Optional[TypePrice]()
    return Optional[TypePrice](TypePrice(InstanceType(name), usd.take()))


def _next_token(answer: JsonValue) -> Optional[String]:
    """The token of the next page of a `GetProducts` answer."""
    try:
        if answer.has("NextToken") and answer.get("NextToken").is_string():
            var token = answer.get("NextToken").as_string()
            if token.byte_length() > 0:
                return Optional[String](token)
    except:
        pass
    return Optional[String]()


def read_on_demand_prices[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](ex: Exchange[X, K], region: Region) raises ApiError -> List[TypePrice]:
    """`GetProducts` for Linux, shared tenancy, no pre-installed software, every
    page."""
    var host = "api.pricing." + String(PRICING_REGION) + ".amazonaws.com"
    var rows = List[TypePrice]()
    var pager = Pager()
    while True:
        var answer = ex.json(
            host, String(PRICING_REGION), "pricing", String(_GET_PRODUCTS), _products_body(region, pager.token.copy())
        )
        var list = JsonValue.empty_array()
        try:
            list = answer.get("PriceList")
        except:
            raise unreadable("PriceList is missing")
        if not list.is_array():
            raise unreadable("PriceList is missing")
        for i in range(list.array_len()):
            var entry = JsonValue.null()
            try:
                entry = list.element_at(i)
            except:
                raise unreadable("PriceList is missing")
            var price = _product(entry)
            if price:
                rows.append(price.take())
        if not pager.next(_next_token(answer)):
            break
    return rows^


def _limit(answer: JsonValue) raises ApiError -> VcpuQuota:
    """The limit `Quota.Value` of a `GetServiceQuota` answer."""
    try:
        var value = answer.get("Quota").get("Value")
        if value.is_number():
            var number = value.as_float64()
            if number >= 0.0 and number <= 4294967295.0:
                return VcpuQuota(UInt32(number), Optional[UInt32]())
    except:
        pass
    raise unreadable("Quota.Value is not a vCPU count")


def read_vcpu_quota[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](
    ex: Exchange[X, K], region: Region, family: QuotaFamily, purchase: PurchaseKind
) raises ApiError -> Optional[VcpuQuota]:
    """`GetServiceQuota` of `family` for `purchase`. A purchase option with no
    quota in the table (a Capacity Block, or spot for a family that lists none)
    asks nothing and has none, and so does a quota the account has no entry
    for."""
    var code = quota_code(family, purchase)
    if not code:
        return Optional[VcpuQuota]()
    var body = JsonValue.empty_object()
    try:
        body.set_member("ServiceCode", JsonValue.from_string("ec2"))
        body.set_member("QuotaCode", JsonValue.from_string(code.value()))
    except:
        raise ApiError.Transport("the request cannot be written")
    var answer: JsonValue
    try:
        answer = ex.json(
            "servicequotas." + region.as_str() + ".amazonaws.com", region.as_str(), "servicequotas", QUOTAS_TARGET, body
        )
    except e:
        var named = e.code()
        if named and named.value().as_str() == String(_NO_QUOTA):
            return Optional[VcpuQuota]()
        raise e^
    return Optional[VcpuQuota](_limit(answer))
