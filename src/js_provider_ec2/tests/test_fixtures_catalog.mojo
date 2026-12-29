# =============================================================================
# test_fixtures_catalog.mojo: the catalog side of the documented answers (the
# files under tests/fixtures/api) read by the real client: instance types,
# offerings, prices, quotas and the offers the catalog states.
#
# The port of the eight tests of crates/js-provider-ec2/tests/fixtures_parse/
# catalog.rs. None of the files is a capture: they are written from the
# documented response shapes (see tests/fixtures/README.md). Each test serves
# them through the scripted transport to the client the provider runs on.
#
# The API these tests assume is that of test_http_wire.mojo, and of the support
# module js_provider_ec2.script besides:
#   ok_fixture(name: String) raises -> Answer (status 200, the text of
#     tests/fixtures/api/<name>); failing_fixture(status: Int, name: String)
#     raises -> Answer; client_in(region: String, answers) raises -> Client.
# and of js_provider_ec2.catalog (as test_catalog.mojo states it):
#   Ec2Catalog[A: Ec2Api](api: A, settings) with catalog(self) raises
#   ProviderError -> CatalogAnswer; Ec2CatalogSettings.new(region, purchase,
#   allowed, block_hours). The client is Copyable and a copy shares the
#   script, so the test keeps its own copy to read what was sent.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    BlockTerms,
    Offer,
    PriceUnit,
    ProviderError,
    Purchase,
    Quota,
    QuotaLimit,
)
from js_types import Accelerator, ExecMode, Model, accelerator_of

from js_provider_ec2.api import PurchaseKind
from js_provider_ec2.catalog import Ec2Catalog, Ec2CatalogSettings
from js_provider_ec2.error import ApiError, ErrorCode
from js_provider_ec2.http_api import EC2_API_VERSION, HttpEc2
from js_provider_ec2.model import ArchName, GpuInfo, InstanceTypeInfo, Region
from js_provider_ec2.quota import QuotaFamily
from js_provider_ec2.script import (
    Answer,
    Script,
    WallClock,
    client_in,
    failing_fixture,
    json_body,
    ok_fixture,
    param_is,
    has_param,
    url_of,
    header_of,
)

comptime _Api = HttpEc2[Script, WallClock]

comptime _REGION: String = "us-east-1"
# The page token the first page of each paged fixture carries.
comptime _TOKEN: String = "EXAMPLE-PAGE-TOKEN-1"


def _region() raises -> Region:
    return Region.new(_REGION)


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _info(
    info: InstanceTypeInfo,
    name: String,
    arch: String,
    vcpus: UInt32,
    mib: UInt64,
    bare_metal: Bool,
) raises:
    assert_equal(info.name.as_str(), name)
    assert_equal(info.vcpus, vcpus, name)
    assert_equal(info.memory_mib, mib, name)
    assert_equal(len(info.architectures), 1, name)
    assert_true(info.architectures[0] == ArchName(arch), name)
    assert_true(info.bare_metal == bare_metal, name)


def test_describe_instance_types_pages_are_merged_with_every_field() raises:
    """`DescribeInstanceTypes` is read over two pages: the first request has no
    token, the second carries the token of the first answer, the rows of both
    pages come back in order, and each row's vCPUs, memory in MiB,
    architectures, GPUs, instance store in GB and bare-metal flag are the ones
    the answer states (an absent instance store is none). It catches a page
    token read from the wrong element and a field read from the wrong path."""
    var c = client_in(
        _REGION,
        _answers(
            ok_fixture("describe_instance_types_page1.xml"),
            ok_fixture("describe_instance_types_page2.xml"),
        ),
    )
    var types = c.api.instance_types(_region())
    var sent = c.script.sent()
    assert_equal(len(sent), 2)
    assert_equal(c.script.left(), 0)
    assert_equal(url_of(sent[0]), "https://ec2.us-east-1.amazonaws.com/")
    for request in sent:
        assert_true(param_is(request, "Action", "DescribeInstanceTypes"))
        assert_true(param_is(request, "Version", EC2_API_VERSION))
        assert_true(param_is(request, "MaxResults", "100"))
    assert_false(has_param(sent[0], "NextToken"))
    assert_true(param_is(sent[1], "NextToken", _TOKEN))
    assert_equal(len(types), 4)
    _info(types[0], "m7i.large", "x86_64", 2, 8192, False)
    assert_equal(len(types[0].gpus), 0)
    assert_false(Bool(types[0].instance_storage_gb))
    _info(types[1], "c7g.metal", "arm64", 64, 131_072, True)
    assert_equal(len(types[1].gpus), 0)
    _info(types[2], "g5.xlarge", "x86_64", 4, 16_384, False)
    assert_equal(len(types[2].gpus), 1)
    assert_true(types[2].gpus[0] == GpuInfo(name="A10G", manufacturer="NVIDIA", count=1, memory_mib=24_576))
    assert_equal(types[2].instance_storage_gb.value(), UInt64(250))
    _info(types[3], "p5.48xlarge", "x86_64", 192, 2_097_152, False)
    assert_true(types[3].gpus[0] == GpuInfo(name="H100", manufacturer="NVIDIA", count=8, memory_mib=81_920))
    assert_equal(types[3].instance_storage_gb.value(), UInt64(30_720))


def test_describe_instance_type_offerings_are_type_and_zone_pairs() raises:
    """`DescribeInstanceTypeOfferings` is asked by availability zone and read
    into one (type, zone) pair per item, in order. It catches a location read
    from the wrong element."""
    var c = client_in(_REGION, _answers(ok_fixture("describe_instance_type_offerings.xml")))
    var pairs = c.api.zone_offerings(_region())
    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    assert_true(param_is(sent[0], "Action", "DescribeInstanceTypeOfferings"))
    assert_true(param_is(sent[0], "LocationType", "availability-zone"))
    var kinds: List[String] = ["m7i.large", "m7i.large", "c7g.metal", "g5.xlarge", "g5.xlarge", "p5.48xlarge"]
    var zones: List[String] = [
        "us-east-1a",
        "us-east-1b",
        "us-east-1a",
        "us-east-1a",
        "us-east-1b",
        "us-east-1b",
    ]
    assert_equal(len(pairs), len(kinds))
    for i in range(len(kinds)):
        assert_equal(pairs[i].instance_type.as_str(), kinds[i])
        assert_equal(pairs[i].zone.as_str(), zones[i])


def test_describe_spot_price_history_keeps_the_price_text_and_stops_at_an_empty_token() raises:
    """`DescribeSpotPriceHistory` is asked for `Linux/UNIX` from the client's
    clock, an empty `nextToken` element ends the walk after one page, and each
    row keeps its price as the decimal text the answer states. It catches an
    empty token taken for a next page."""
    var c = client_in(_REGION, _answers(ok_fixture("describe_spot_price_history.xml")))
    var prices = c.api.spot_prices(_region())
    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    assert_true(param_is(sent[0], "Action", "DescribeSpotPriceHistory"))
    assert_true(param_is(sent[0], "ProductDescription.1", "Linux/UNIX"))
    assert_true(param_is(sent[0], "StartTime", "2026-11-05T01:01:01Z"))
    var kinds: List[String] = ["m7i.large", "m7i.large", "c7g.metal", "g5.xlarge", "p5.48xlarge"]
    var zones: List[String] = ["us-east-1a", "us-east-1b", "us-east-1a", "us-east-1a", "us-east-1b"]
    var usd: List[String] = ["0.041200", "0.039800", "0.927500", "0.401200", "21.736200"]
    assert_equal(len(prices), len(kinds))
    for i in range(len(kinds)):
        assert_equal(prices[i].instance_type.as_str(), kinds[i])
        assert_equal(prices[i].zone.as_str(), zones[i])
        assert_equal(prices[i].usd_per_hour, usd[i])


def test_describe_capacity_block_offerings_carry_start_length_fee_and_currency() raises:
    """`DescribeCapacityBlockOfferings` is asked for the hours given and read
    into the offering id, type, zone, instance count, start as seconds since
    the epoch, length in minutes, upfront fee text and currency. It catches a
    start time or a duration read in the wrong unit."""
    var c = client_in(_REGION, _answers(ok_fixture("describe_capacity_block_offerings.xml")))
    var blocks = c.api.capacity_block_offerings(_region(), 24)
    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    assert_true(param_is(sent[0], "Action", "DescribeCapacityBlockOfferings"))
    assert_true(param_is(sent[0], "CapacityDurationHours", "24"))
    var ids: List[String] = ["cb-0123456789abcdef0", "cb-0fedcba9876543210"]
    var zones: List[String] = ["us-east-1b", "us-east-1a"]
    var counts: List[UInt32] = [1, 2]
    var fees: List[String] = ["1000.0000", "2400.0000"]
    assert_equal(len(blocks), 2)
    for i in range(2):
        assert_equal(blocks[i].id, ids[i])
        assert_equal(blocks[i].instance_type.as_str(), "p5.48xlarge")
        assert_equal(blocks[i].zone.as_str(), zones[i])
        assert_equal(blocks[i].instance_count, counts[i])
        assert_equal(blocks[i].start_unix_seconds, UInt64(1_794_483_000))
        assert_equal(blocks[i].duration_minutes, UInt64(24 * 60))
        assert_equal(blocks[i].upfront_fee, fees[i])
        assert_equal(blocks[i].currency, "USD")


def test_get_products_pages_are_merged_with_the_hourly_price() raises:
    """Pricing `GetProducts` is read over two pages: the first request has no
    `NextToken`, the second carries the token of the first answer, the entries
    (JSON documents inside strings) of both pages come back in order with the
    instance type and the hourly USD price text of their on-demand term, and the
    request goes to the Pricing endpoint with its target header. It catches a
    price taken from the wrong dimension and a page token key that is not
    `NextToken`."""
    var c = client_in(
        _REGION,
        _answers(ok_fixture("get_products_page1.json"), ok_fixture("get_products_page2.json")),
    )
    var prices = c.api.on_demand_prices(_region())
    var sent = c.script.sent()
    assert_equal(len(sent), 2)
    assert_equal(url_of(sent[0]), "https://api.pricing.us-east-1.amazonaws.com/")
    for request in sent:
        assert_equal(header_of(request, "x-amz-target").value(), "AWSPriceListService.GetProducts")
        var body = json_body(request)
        assert_equal(body.get("ServiceCode").as_string(), "AmazonEC2")
        assert_equal(body.get("FormatVersion").as_string(), "aws_v1")
    assert_false(json_body(sent[0]).has("NextToken"))
    assert_equal(json_body(sent[1]).get("NextToken").as_string(), _TOKEN)
    var kinds: List[String] = ["m7i.large", "c7g.metal", "g5.xlarge", "p5.48xlarge"]
    var usd: List[String] = ["0.1008000000", "2.3200000000", "1.0060000000", "55.0400000000"]
    assert_equal(len(prices), len(kinds))
    for i in range(len(kinds)):
        assert_equal(prices[i].instance_type.as_str(), kinds[i])
        assert_equal(prices[i].usd_per_hour, usd[i])


def test_get_service_quota_reads_the_limit_of_each_family_and_purchase() raises:
    """Service Quotas `GetServiceQuota` is asked for the quota code of each
    family and purchase option, at the Service Quotas endpoint of the region
    with the documented target, and `Quota.Value` becomes the vCPU limit with no
    usage figure. It catches a limit read from the wrong key and a quota code
    that is not the family's."""
    var files: List[String] = [
        "get_service_quota_standard_on_demand.json",
        "get_service_quota_standard_spot.json",
        "get_service_quota_p_on_demand.json",
        "get_service_quota_p_spot.json",
    ]
    var families: List[QuotaFamily] = [QuotaFamily.Standard, QuotaFamily.Standard, QuotaFamily.P, QuotaFamily.P]
    var purchases: List[PurchaseKind] = [PurchaseKind.OnDemand, PurchaseKind.Spot, PurchaseKind.OnDemand, PurchaseKind.Spot]
    var codes: List[String] = ["L-1216C47A", "L-34B43A08", "L-417A185B", "L-7212CCBC"]
    var limits: List[UInt32] = [640, 320, 384, 192]
    for i in range(len(files)):
        var c = client_in(_REGION, _answers(ok_fixture(files[i])))
        var quota = c.api.vcpu_quota(_region(), families[i], purchases[i])
        assert_true(Bool(quota), files[i])
        assert_equal(quota.value().limit, limits[i], files[i])
        assert_false(Bool(quota.value().in_use), files[i])
        var sent = c.script.sent()
        assert_equal(len(sent), 1, files[i])
        assert_equal(url_of(sent[0]), "https://servicequotas.us-east-1.amazonaws.com/")
        assert_equal(header_of(sent[0], "x-amz-target").value(), "ServiceQuotasV20190624.GetServiceQuota")
        var body = json_body(sent[0])
        assert_equal(body.get("ServiceCode").as_string(), "ec2", files[i])
        assert_equal(body.get("QuotaCode").as_string(), codes[i], files[i])


def _all_purchases() raises -> Ec2CatalogSettings:
    """The settings of the catalog tests: the two types the fixtures price and
    offer, on demand, on spot and as 24-hour Capacity Blocks."""
    var purchase: List[String] = ["on-demand", "spot", "capacity-block"]
    var allowed: List[String] = ["m7i.large", "p5.48xlarge"]
    return Ec2CatalogSettings.new(
        _REGION, purchase, Optional[List[String]](allowed^), Optional[UInt32](24)
    )


def _machine(kind: String, vcpus: UInt64, mib: UInt64, disk_gb: UInt64) -> Offer:
    """The offer of a machine shape: the fields every offer of a type shares."""
    return Offer(
        id=kind,
        zone=None,
        cpu_millis=vcpus * 1000,
        memory_bytes=mib << 20,
        disk_bytes=disk_gb * 1_000_000_000,
        accelerator=None,
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=None,
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _sold(base: Offer, var purchase: Purchase, option: String, at: String, cents: UInt64, limit: Optional[UInt32]) -> Offer:
    """`base` sold as `purchase` in `at` for `cents` an hour, under `limit`
    vCPUs."""
    var out = base.copy()
    out.id = base.id + "/" + option
    out.zone = Optional[String](at)
    out.price_cents_per_hour = Optional[UInt64](cents)
    out.purchase = Optional[Purchase](purchase^)
    if limit:
        out.quota = Optional[Quota](
            Quota(
                vcpus=Optional[QuotaLimit](QuotaLimit(limit=limit.value(), in_use=Optional[UInt32]())),
                accelerators=None,
            )
        )
    return out^


def _block(
    base: Offer, id: String, at: String, instances: UInt32, upfront_cents: UInt64, cents: UInt64
) -> Offer:
    var out = base.copy()
    out.id = base.id + "/capacity-block/" + id
    out.zone = Optional[String](at)
    out.price_cents_per_hour = Optional[UInt64](cents)
    out.purchase = Optional[Purchase](Purchase.CapacityBlock())
    out.block = Optional[BlockTerms](
        BlockTerms(
            offering=id,
            start_unix_seconds=1_794_483_000,
            duration_minutes=1440,
            upfront_cents=upfront_cents,
            instances=instances,
        )
    )
    return out^


def test_the_catalog_over_the_documented_answers_becomes_offers() raises:
    """The whole catalog read over the documented answers, call by call in the
    order the catalog makes them (types over two pages, zone offerings, prices
    over two pages, spot prices, Capacity Blocks, then the four quotas): the
    requests carry the page token of the first page and the quota codes of the
    two families; the offers of the two allowed types carry vCPUs as thousandths
    of a core, memory in bytes from MiB, the instance store in bytes from GB, the
    architecture and the H100 accelerator; on-demand and spot prices are in US
    cents with a fraction of a cent rounded up (0.1008 dollars is 11 cents, 0.0412
    is 5, 0.0398 is 4, 21.7362 is 2174); a Capacity Block is priced by its upfront
    fee over its instances and hours, rounded up, and carries its terms and no
    quota; and the quotas are the Service Quotas values. It catches a unit or
    rounding error in any conversion and an offer built from the wrong row."""
    var c = client_in(
        _REGION,
        _answers(
            ok_fixture("describe_instance_types_page1.xml"),
            ok_fixture("describe_instance_types_page2.xml"),
            ok_fixture("describe_instance_type_offerings.xml"),
            ok_fixture("get_products_page1.json"),
            ok_fixture("get_products_page2.json"),
            ok_fixture("describe_spot_price_history.xml"),
            ok_fixture("describe_capacity_block_offerings.xml"),
            ok_fixture("get_service_quota_standard_on_demand.json"),
            ok_fixture("get_service_quota_standard_spot.json"),
            ok_fixture("get_service_quota_p_on_demand.json"),
            ok_fixture("get_service_quota_p_spot.json"),
        ),
    )
    var answer = Ec2Catalog[_Api](c.api.copy(), _all_purchases()).catalog()
    assert_equal(len(answer.notes), 0)
    assert_equal(c.script.left(), 0)
    var sent = c.script.sent()
    assert_equal(len(sent), 11)
    assert_true(param_is(sent[1], "NextToken", _TOKEN))
    assert_equal(json_body(sent[4]).get("NextToken").as_string(), _TOKEN)
    var codes: List[String] = ["L-1216C47A", "L-34B43A08", "L-417A185B", "L-7212CCBC"]
    for i in range(4):
        assert_equal(json_body(sent[7 + i]).get("QuotaCode").as_string(), codes[i])

    var small = _machine("m7i.large", 2, 8192, 0)
    var big = _machine("p5.48xlarge", 192, 2_097_152, 30_720)
    big.accelerator = Optional[Accelerator](
        accelerator_of(Model.parse("nvidia-h100-80gb-hbm3"), 8, Optional[UInt64](UInt64(81_920) << 20))
    )
    var expected = List[Offer]()
    expected.append(_sold(small, Purchase.OnDemand(), "on-demand", "us-east-1a", 11, Optional[UInt32](640)))
    expected.append(_sold(small, Purchase.Spot(), "spot", "us-east-1a", 5, Optional[UInt32](320)))
    expected.append(_sold(small, Purchase.OnDemand(), "on-demand", "us-east-1b", 11, Optional[UInt32](640)))
    expected.append(_sold(small, Purchase.Spot(), "spot", "us-east-1b", 4, Optional[UInt32](320)))
    expected.append(_block(big, "cb-0fedcba9876543210", "us-east-1a", 2, 240_000, 5000))
    expected.append(_sold(big, Purchase.OnDemand(), "on-demand", "us-east-1b", 5504, Optional[UInt32](384)))
    expected.append(_sold(big, Purchase.Spot(), "spot", "us-east-1b", 2174, Optional[UInt32](192)))
    expected.append(_block(big, "cb-0123456789abcdef0", "us-east-1b", 1, 100_000, 4167))
    assert_equal(len(answer.offers), len(expected))
    for i in range(len(expected)):
        assert_true(answer.offers[i] == expected[i], String(i) + ": " + String(answer.offers[i]))


def test_a_denied_quota_is_a_note_and_a_throttled_price_list_fails_the_catalog() raises:
    """A quota the account may not read (the denial fixture) leaves the offers
    standing without a quota and adds one note naming the family, the purchase
    option and the denial; and a price list the cloud throttles fails the whole
    catalog with the action and the code in its words, never a partial catalog.
    It catches a quota failure that drops the offers and a price failure that
    yields offers without prices."""
    var purchase: List[String] = ["on-demand"]
    var allowed: List[String] = ["m7i.large"]
    var settings = Ec2CatalogSettings.new(
        _REGION, purchase, Optional[List[String]](allowed^), Optional[UInt32]()
    )
    var c = client_in(
        _REGION,
        _answers(
            ok_fixture("describe_instance_types_page1.xml"),
            ok_fixture("describe_instance_types_page2.xml"),
            ok_fixture("describe_instance_type_offerings.xml"),
            ok_fixture("get_products_page1.json"),
            ok_fixture("get_products_page2.json"),
            failing_fixture(400, "error_quotas_access_denied_exception.json"),
        ),
    )
    var answer = Ec2Catalog[_Api](c.api.copy(), settings.copy()).catalog()
    assert_equal(len(answer.notes), 1)
    assert_true(answer.notes[0].family == QuotaFamily.Standard)
    assert_true(answer.notes[0].purchase == PurchaseKind.OnDemand)
    assert_true(answer.notes[0].error == ApiError.Denied(ErrorCode.new("AccessDeniedException")))
    var small = _machine("m7i.large", 2, 8192, 0)
    assert_equal(len(answer.offers), 2)
    assert_true(
        answer.offers[0] == _sold(small, Purchase.OnDemand(), "on-demand", "us-east-1a", 11, Optional[UInt32]())
    )
    assert_true(
        answer.offers[1] == _sold(small, Purchase.OnDemand(), "on-demand", "us-east-1b", 11, Optional[UInt32]())
    )

    var failing = client_in(
        _REGION,
        _answers(
            ok_fixture("describe_instance_types_page1.xml"),
            ok_fixture("describe_instance_types_page2.xml"),
            ok_fixture("describe_instance_type_offerings.xml"),
            failing_fixture(400, "error_pricing_throttling_exception.json"),
        ),
    )
    var failure = Optional[ProviderError]()
    try:
        _ = Ec2Catalog[_Api](failing.api.copy(), settings.copy()).catalog()
    except e:
        failure = e^
    assert_true(Bool(failure))
    assert_equal(String(failure.value()), "GetProducts failed: throttled (ThrottlingException)")


def main() raises:
    test_describe_instance_types_pages_are_merged_with_every_field()
    test_describe_instance_type_offerings_are_type_and_zone_pairs()
    test_describe_spot_price_history_keeps_the_price_text_and_stops_at_an_empty_token()
    test_describe_capacity_block_offerings_carry_start_length_fee_and_currency()
    test_get_products_pages_are_merged_with_the_hourly_price()
    test_get_service_quota_reads_the_limit_of_each_family_and_purchase()
    test_the_catalog_over_the_documented_answers_becomes_offers()
    test_a_denied_quota_is_a_note_and_a_throttled_price_list_fails_the_catalog()
    print("test_fixtures_catalog: PASS")
