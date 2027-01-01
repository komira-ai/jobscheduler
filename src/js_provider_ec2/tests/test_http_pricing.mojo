# =============================================================================
# test_http_pricing.mojo: the two JSON services of the real client over the
# scripted transport: on-demand prices from the Pricing API and the vCPU quota
# from Service Quotas.
#
# The port of the five tests of crates/js-provider-ec2/tests/http/pricing.rs.
# The API these tests assume is that of test_http_wire.mojo (the support module
# js_provider_ec2.script and HttpEc2) and, of js_provider_ec2/pricing.mojo:
#   QUOTAS_TARGET: comptime String = "ServiceQuotasV20190624.GetServiceQuota".
# The quota families and the purchase options are those of quota.mojo and
# api.mojo (`QuotaFamily.P`, `PurchaseKind.Spot`: comptime values), and
# VcpuQuota has `limit` and `in_use`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_ec2.api import PurchaseKind
from js_provider_ec2.error import ApiError
from js_provider_ec2.model import Region
from js_provider_ec2.pricing import QUOTAS_TARGET
from js_provider_ec2.quota import QuotaFamily
from js_provider_ec2.script import (
    KEY_ID,
    Answer,
    client,
    header_of,
    json_body,
    signed_headers,
    url_of,
)


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _quoted(text: String) -> String:
    """`text` as a JSON string, with its quotes and backslashes escaped."""
    var out = String('"')
    for b in text.as_bytes():
        if b == UInt8(ord('"')) or b == UInt8(ord("\\")):
            out += "\\"
        out += chr(Int(b))
    return out + '"'


def _product(instance_type: String, unit: String, usd: String) -> String:
    """A product as the Pricing API writes it: a JSON document inside a string."""
    var document = String(
        '{"product":{"attributes":{"instanceType":"'
        + instance_type
        + '","regionCode":"region-a"}},"terms":{"OnDemand":{"OFFER.TERM":{"priceDimensions":'
        '{"OFFER.TERM.DIM":{"unit":"'
        + unit
        + '","pricePerUnit":{"USD":"'
        + usd
        + '"}}}}}}}'
    )
    return _quoted(document)


def _products(list: List[String], next: String = "") -> String:
    var out = String('{"FormatVersion":"aws_v1","PriceList":[')
    for i in range(len(list)):
        if i > 0:
            out += ","
        out += list[i]
    out += "]"
    if next != "":
        out += ',"NextToken":"' + next + '"'
    return out + "}"


def _prices_error(answer: Answer) raises -> Optional[ApiError]:
    var c = client(_answers(answer))
    var region = Region.new("region-a")
    try:
        _ = c.api.on_demand_prices(region)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_on_demand_prices_are_requested_in_the_pricing_region_and_read_as_written() raises:
    """`on_demand_prices` is one signed JSON POST to the Pricing endpoint in
    `us-east-1` (whatever the client's region), signed for `pricing` with the
    operation in `x-amz-target`, filtering on the region asked, Linux, shared
    tenancy, no pre-installed software and used capacity; and over two pages it
    reads each product's type and hourly price exactly as written, leaving out a
    product with no hourly price. It catches a request in the wrong region or
    with a filter off, and a price taken from a monthly dimension."""
    var monthly = _product("t3.nano", "Mo", "9.9")
    var no_terms = _quoted('{"product":{"attributes":{"instanceType":"t3.micro"}}}')
    var c = client(
        _answers(
            Answer.ok(_products([_product("p5.48xlarge", "Hrs", "55.0400000000"), monthly], "page-two")),
            Answer.ok(_products([_product("m7g.metal", "Hrs", "2.6100000000"), no_terms], "")),
        )
    )
    var prices = c.api.on_demand_prices(Region.new("region-b"))
    assert_equal(len(prices), 2)
    assert_equal(prices[0].instance_type.as_str(), "p5.48xlarge")
    assert_equal(prices[0].usd_per_hour, "55.0400000000")
    assert_equal(prices[1].instance_type.as_str(), "m7g.metal")
    assert_equal(prices[1].usd_per_hour, "2.6100000000")

    var sent = c.script.sent()
    assert_equal(len(sent), 2)
    var request = sent[0].copy()
    assert_equal(url_of(request), "https://api.pricing.us-east-1.amazonaws.com/")
    assert_equal(header_of(request, "host").value(), "api.pricing.us-east-1.amazonaws.com")
    assert_equal(header_of(request, "content-type").value(), "application/x-amz-json-1.1")
    assert_equal(header_of(request, "x-amz-target").value(), "AWSPriceListService.GetProducts")
    assert_true(
        header_of(request, "authorization")
        .value()
        .startswith("AWS4-HMAC-SHA256 Credential=" + KEY_ID + "/20261105/us-east-1/pricing/aws4_request")
    )
    var signed = signed_headers(request)
    for name in ["content-type", "host", "x-amz-date", "x-amz-security-token", "x-amz-target"]:
        assert_true(name in signed, name)

    var body = json_body(request)
    var filters = body.get("Filters")
    var fields: List[String] = ["regionCode", "operatingSystem", "tenancy", "preInstalledSw", "capacitystatus"]
    var wanted: List[String] = ["region-b", "Linux", "Shared", "NA", "Used"]
    assert_equal(filters.array_len(), len(fields))
    for i in range(len(fields)):
        var filter = filters.element_at(i)
        assert_equal(filter.get("Type").as_string(), "TERM_MATCH")
        assert_equal(filter.get("Field").as_string(), fields[i])
        assert_equal(filter.get("Value").as_string(), wanted[i])
    assert_equal(body.get("ServiceCode").as_string(), "AmazonEC2")
    assert_false(body.has("NextToken"))
    assert_equal(json_body(sent[1]).get("NextToken").as_string(), "page-two")


def test_a_bad_price_answer_is_unreadable() raises:
    """A price answer with no list, an entry that is not text, an entry that is
    not JSON, a product with no instance type, or a body that is not JSON is
    unreadable and says which. It catches a price list read as empty."""
    var bodies: List[String] = [
        '{"FormatVersion":"aws_v1"}',
        '{"PriceList":[7]}',
        '{"PriceList":["{"]}',
        '{"PriceList":["{\\"product\\":{}}"]}',
        "not json",
    ]
    var what: List[String] = [
        "PriceList is missing",
        "a price list entry is not text",
        "a price list entry is not JSON",
        "a product has no instance type",
        "the answer is not JSON",
    ]
    for i in range(len(what)):
        var found = _prices_error(Answer.ok(bodies[i]))
        assert_true(Bool(found), what[i])
        assert_true(found.value() == ApiError.Unreadable(what[i]), what[i])


def test_a_json_error_answer_is_its_type_code() raises:
    """A JSON error answer is the cloud's code taken after the `#` of `__type`
    (or the whole of it when there is none), throttles and denials are told as
    such, and an answer with no `__type` or no JSON is unreadable with its
    status. It catches a code that keeps the namespace in front."""
    var throttled = _prices_error(
        Answer.status(400, '{"__type":"com.amazonaws.pricing#ThrottlingException","message":"slow"}')
    )
    assert_true(throttled.value() == ApiError.answered("ThrottlingException"))
    assert_true(throttled.value().is_throttled())
    var denied = _prices_error(Answer.status(400, '{"__type":"AccessDeniedException"}'))
    assert_true(denied.value() == ApiError.answered("AccessDeniedException"))
    assert_true(denied.value().is_denied())
    var untyped = _prices_error(Answer.status(400, '{"message":"no type"}'))
    assert_true(untyped.value() == ApiError.Unreadable("an error answer with no code (HTTP 400)"))
    var html = _prices_error(Answer.status(502, "<html>bad gateway</html>"))
    assert_true(html.value() == ApiError.Unreadable("an error answer with no code (HTTP 502)"))


def test_each_family_and_purchase_asks_its_own_quota_code() raises:
    """`vcpu_quota` asks Service Quotas of the region for the EC2 quota code of
    every family for on-demand, and for spot where the table lists one, and
    reads the limit from `Quota.Value` with no usage; the host, scope and
    operation are Service Quotas'; and a family with no spot quota, and a
    Capacity Block, ask nothing and have none. It catches a code swapped between
    two families or purchase options."""
    var families: List[QuotaFamily] = [
        QuotaFamily.Standard,
        QuotaFamily.Dl,
        QuotaFamily.F,
        QuotaFamily.GAndVt,
        QuotaFamily.Hpc,
        QuotaFamily.HighMemory,
        QuotaFamily.Inf,
        QuotaFamily.P,
        QuotaFamily.Trn,
        QuotaFamily.X,
    ]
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
    var value = String('{"Quota":{"QuotaCode":"x","Value":1152.0}}')
    var script = List[Answer]()
    for _ in range(30):
        script.append(Answer.ok(value))
    var c = client(script^)
    var region = Region.new("region-b")
    var asked = List[String]()
    for i in range(len(families)):
        var got = c.api.vcpu_quota(region, families[i], PurchaseKind.OnDemand)
        assert_true(Bool(got), on_demand[i])
        assert_equal(got.value().limit, UInt32(1152))
        assert_false(Bool(got.value().in_use))
        asked.append(on_demand[i])
    for i in range(len(families)):
        var got = c.api.vcpu_quota(region, families[i], PurchaseKind.Spot)
        if spot[i] == "":
            assert_false(Bool(got), String(i))
        else:
            assert_true(Bool(got), spot[i])
            assert_equal(got.value().limit, UInt32(1152))
            assert_false(Bool(got.value().in_use))
            asked.append(spot[i])
    assert_false(Bool(c.api.vcpu_quota(region, QuotaFamily.P, PurchaseKind.CapacityBlock)))
    var sent = c.script.sent()
    assert_equal(len(sent), len(asked))
    for i in range(len(asked)):
        assert_equal(json_body(sent[i]).get("QuotaCode").as_string(), asked[i])
    var request = sent[0].copy()
    assert_equal(url_of(request), "https://servicequotas.region-b.amazonaws.com/")
    assert_equal(header_of(request, "x-amz-target").value(), QUOTAS_TARGET)
    assert_equal(json_body(request).get("ServiceCode").as_string(), "ec2")
    assert_true(header_of(request, "authorization").value().find("/20261105/region-b/servicequotas/aws4_request").or_else(-1) >= 0)


def _quota(answer: Answer) raises -> Optional[ApiError]:
    """The error of a spot quota read of family P over `answer`, none when it
    succeeds; `has` tells whether it found a quota."""
    var c = client(_answers(answer))
    var region = Region.new("region-a")
    try:
        _ = c.api.vcpu_quota(region, QuotaFamily.P, PurchaseKind.Spot)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_a_missing_quota_is_none_and_a_bad_value_is_unreadable() raises:
    """An account with no quota entry (`NoSuchResourceException`) has none,
    another error is the error, and a value that is missing, negative or beyond
    what a count holds is unreadable. It catches a missing quota that fails the
    whole catalog and a negative limit cast to a huge one."""
    var missing = client(_answers(Answer.status(400, '{"__type":"NoSuchResourceException"}')))
    var none = missing.api.vcpu_quota(Region.new("region-a"), QuotaFamily.P, PurchaseKind.Spot)
    assert_false(Bool(none))

    var denied = _quota(Answer.status(400, '{"__type":"AccessDeniedException"}'))
    assert_true(denied.value() == ApiError.answered("AccessDeniedException"))

    var values: List[String] = [
        "{}",
        '{"Quota":{"Value":-1.0}}',
        '{"Quota":{"Value":1.0e12}}',
        '{"Quota":{"Value":"many"}}',
    ]
    for value in values:
        var found = _quota(Answer.ok(value))
        assert_true(Bool(found), value)
        assert_true(found.value() == ApiError.Unreadable("Quota.Value is not a vCPU count"), value)
    assert_false(Bool(_quota(Answer.ok('{"Quota":{"Value":192.0}}'))))


def main() raises:
    test_on_demand_prices_are_requested_in_the_pricing_region_and_read_as_written()
    test_a_bad_price_answer_is_unreadable()
    test_a_json_error_answer_is_its_type_code()
    test_each_family_and_purchase_asks_its_own_quota_code()
    test_a_missing_quota_is_none_and_a_bad_value_is_unreadable()
    print("test_http_pricing: PASS")
