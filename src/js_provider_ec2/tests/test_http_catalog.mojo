# =============================================================================
# test_http_catalog.mojo: the EC2 reads of the catalog over the scripted
# transport: the request each makes and the records each answer is read into.
#
# The port of the nine tests of crates/js-provider-ec2/tests/http/catalog.rs.
# The API these tests assume is that of test_http_wire.mojo (the support module
# js_provider_ec2.script and HttpEc2). The record types are those of model.mojo
# as test_catalog.mojo uses them, with `ArchName` Equatable, `GpuInfo` fields
# (name, manufacturer, count, memory_mib) and `==`, and `as_str()` on
# InstanceType, Zone and Region.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_ec2.error import ApiError
from js_provider_ec2.http_api import EC2_API_VERSION
from js_provider_ec2.model import (
    ArchName,
    BlockOffering,
    GpuInfo,
    Region,
)
from js_provider_ec2.script import (
    KEY_ID,
    REGION,
    Answer,
    client,
    form,
    has_param,
    header_of,
    param,
    param_is,
    signed_headers,
    url_of,
    xml,
)

# A GPU type, as `DescribeInstanceTypes` answers it.
comptime _GPU_TYPE: String = (
    "<item><instanceType>p5.48xlarge</instanceType>"
    "<vCpuInfo><defaultVCpus>192</defaultVCpus><defaultCores>96</defaultCores></vCpuInfo>"
    "<memoryInfo><sizeInMiB>2097152</sizeInMiB></memoryInfo>"
    "<processorInfo><supportedArchitectures><item>x86_64</item></supportedArchitectures></processorInfo>"
    "<gpuInfo><gpus><item><name>H100</name><manufacturer>NVIDIA</manufacturer><count>8</count>"
    "<memoryInfo><sizeInMiB>81920</sizeInMiB></memoryInfo></item></gpus></gpuInfo>"
    "<instanceStorageInfo><totalSizeInGB>30400</totalSizeInGB></instanceStorageInfo>"
    "<bareMetal>false</bareMetal></item>"
)

# A CPU type with two architectures, no GPU, no local storage, bare metal.
comptime _CPU_TYPE: String = (
    "<item><instanceType>m7g.metal</instanceType>"
    "<vCpuInfo><defaultVCpus>64</defaultVCpus></vCpuInfo>"
    "<memoryInfo><sizeInMiB>262144</sizeInMiB></memoryInfo>"
    "<processorInfo><supportedArchitectures><item>arm64</item><item>x86_64</item>"
    "</supportedArchitectures></processorInfo>"
    "<gpuInfo/>"
    "<bareMetal>true</bareMetal></item>"
)


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _region() raises -> Region:
    return Region.new(REGION)


def _types_page(items: String, next: String = "") -> String:
    var token = String("")
    if next != "":
        token = "<nextToken>" + next + "</nextToken>"
    return xml("DescribeInstanceTypesResponse", "<instanceTypeSet>" + items + "</instanceTypeSet>" + token)


def _types_error(answers: List[Answer]) raises -> Optional[ApiError]:
    var c = client(answers.copy())
    var region = _region()
    try:
        _ = c.api.instance_types(region)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _same_gpu(have: GpuInfo, name: String, manufacturer: String, count: UInt32, memory_mib: UInt64) raises:
    assert_equal(have.name, name)
    assert_equal(have.manufacturer, manufacturer)
    assert_equal(have.count, count)
    assert_equal(have.memory_mib, memory_mib)


def test_instance_types_are_requested_signed_and_read_into_the_model() raises:
    """`instance_types` is one signed POST to the region's EC2 endpoint named
    `DescribeInstanceTypes` with a page size, signed for `ec2` with the content
    type and the session token among the signed headers, and the answer is read
    into the model: the GPU type with its GPU, memory, architecture and local
    storage, and the bare-metal CPU type with two architectures, no GPU and no
    storage. It catches a request sent to the wrong host or signed for the wrong
    service, and a field read from the wrong element."""
    var c = client(_answers(Answer.ok(_types_page(_GPU_TYPE + _CPU_TYPE))))
    var types = c.api.instance_types(_region())
    assert_equal(len(types), 2)
    var gpu = types[0].copy()
    assert_equal(gpu.name.as_str(), "p5.48xlarge")
    assert_equal(gpu.vcpus, UInt32(192))
    assert_equal(gpu.memory_mib, UInt64(2_097_152))
    assert_equal(len(gpu.architectures), 1)
    assert_true(gpu.architectures[0] == ArchName("x86_64"))
    assert_equal(len(gpu.gpus), 1)
    _same_gpu(gpu.gpus[0], "H100", "NVIDIA", 8, 81_920)
    assert_equal(gpu.instance_storage_gb.value(), UInt64(30_400))
    assert_false(gpu.bare_metal)
    var cpu = types[1].copy()
    assert_equal(cpu.name.as_str(), "m7g.metal")
    assert_equal(cpu.vcpus, UInt32(64))
    assert_equal(cpu.memory_mib, UInt64(262_144))
    assert_equal(len(cpu.architectures), 2)
    assert_true(cpu.architectures[0] == ArchName("arm64"))
    assert_true(cpu.architectures[1] == ArchName("x86_64"))
    assert_equal(len(cpu.gpus), 0)
    assert_false(Bool(cpu.instance_storage_gb))
    assert_true(cpu.bare_metal)

    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    var request = sent[0].copy()
    assert_equal(request.method, "POST")
    assert_equal(url_of(request), "https://ec2.region-a.amazonaws.com/")
    assert_equal(
        header_of(request, "content-type").value(),
        "application/x-www-form-urlencoded; charset=utf-8",
    )
    assert_equal(header_of(request, "host").value(), "ec2.region-a.amazonaws.com")
    assert_equal(header_of(request, "x-amz-date").value(), "20261105T010101Z")
    assert_true(Bool(header_of(request, "x-amz-security-token")))
    assert_true(
        header_of(request, "authorization")
        .value()
        .startswith("AWS4-HMAC-SHA256 Credential=" + KEY_ID + "/20261105/region-a/ec2/aws4_request")
    )
    var signed = signed_headers(request)
    for name in ["content-type", "host", "x-amz-date", "x-amz-security-token"]:
        assert_true(name in signed, name)
    assert_true(param_is(request, "Action", "DescribeInstanceTypes"))
    assert_true(param_is(request, "Version", EC2_API_VERSION))
    assert_true(param_is(request, "MaxResults", "100"))
    assert_false(has_param(request, "NextToken"))


def test_a_catalog_call_goes_to_the_region_it_is_given() raises:
    """A call goes to the region it is given, not the client's own: the host and
    the credential scope name `region-b`. It catches a client that ignores the
    region argument."""
    var c = client(_answers(Answer.ok(_types_page(""))))
    assert_equal(len(c.api.instance_types(Region.new("region-b"))), 0)
    var request = c.script.sent()[0].copy()
    assert_equal(url_of(request), "https://ec2.region-b.amazonaws.com/")
    assert_true(header_of(request, "authorization").value().find("/region-b/ec2/aws4_request").or_else(-1) >= 0)
    assert_false(header_of(request, "authorization").value().find("region-a").or_else(-1) >= 0)


def test_a_list_in_two_pages_is_read_whole() raises:
    """A list in two pages is read whole: the second request carries the token of
    the first answer and the rows of both come back in order. It catches a walk
    that stops at the first page."""
    var c = client(
        _answers(
            Answer.ok(_types_page(_GPU_TYPE, "token+one/=")),
            Answer.ok(_types_page(_CPU_TYPE)),
        )
    )
    var types = c.api.instance_types(_region())
    assert_equal(len(types), 2)
    assert_equal(types[0].name.as_str(), "p5.48xlarge")
    assert_equal(types[1].name.as_str(), "m7g.metal")
    var sent = c.script.sent()
    assert_equal(len(sent), 2)
    assert_false(has_param(sent[0], "NextToken"))
    assert_true(param_is(sent[1], "NextToken", "token+one/="))


def test_a_page_that_fails_or_repeats_its_token_fails_the_list() raises:
    """A second page that fails fails the call with that page's error, and a
    page whose token repeats the one just given is incomplete: no short list is
    ever returned. It catches a walk that returns the rows it has."""
    var throttle = String("<Response><Errors><Error><Code>RequestLimitExceeded</Code></Error></Errors></Response>")
    var c = client(_answers(Answer.ok(_types_page(_GPU_TYPE, "next")), Answer.status(503, throttle)))
    var failed = Optional[ApiError]()
    var region = _region()
    try:
        _ = c.api.instance_types(region)
    except e:
        failed = e^
    assert_true(failed.value() == ApiError.answered("RequestLimitExceeded"))
    assert_equal(len(c.script.sent()), 2)

    var repeated = _types_error(
        _answers(Answer.ok(_types_page(_GPU_TYPE, "next")), Answer.ok(_types_page(_GPU_TYPE, "next")))
    )
    assert_true(repeated.value() == ApiError.Incomplete())


def test_an_instance_type_with_a_missing_or_bad_field_is_unreadable() raises:
    """An instance type answer missing a field the documentation gives, or
    holding a number that is not one, is unreadable and names the field: the
    type, its vCPUs, its memory, the name, maker, count and memory of a GPU, and
    its local storage. It catches a field that defaults to zero."""
    var from_text: List[String] = [
        "<instanceType>p5.48xlarge</instanceType>",
        "<defaultVCpus>192</defaultVCpus>",
        "<vCpuInfo><defaultVCpus>192</defaultVCpus><defaultCores>96</defaultCores></vCpuInfo>",
        "<memoryInfo><sizeInMiB>2097152</sizeInMiB></memoryInfo>",
        "<name>H100</name>",
        "<manufacturer>NVIDIA</manufacturer>",
        "<count>8</count>",
        "<memoryInfo><sizeInMiB>81920</sizeInMiB></memoryInfo></item></gpus>",
        "<totalSizeInGB>30400</totalSizeInGB>",
    ]
    var to_text: List[String] = [
        "",
        "<defaultVCpus>many</defaultVCpus>",
        "",
        "",
        "",
        "",
        "<count>-1</count>",
        "</item></gpus>",
        "<totalSizeInGB>lots</totalSizeInGB>",
    ]
    var what: List[String] = [
        "instanceType is missing",
        "vCpuInfo/defaultVCpus is not a number",
        "vCpuInfo/defaultVCpus is missing",
        "memoryInfo/sizeInMiB is missing",
        "name is missing",
        "manufacturer is missing",
        "count is not a number",
        "memoryInfo/sizeInMiB is missing",
        "instanceStorageInfo/totalSizeInGB is not a number",
    ]
    for i in range(len(what)):
        assert_true(_GPU_TYPE.find(from_text[i]).or_else(-1) >= 0, from_text[i])
        var broken = _GPU_TYPE.replace(from_text[i], to_text[i])
        var found = _types_error(_answers(Answer.ok(_types_page(broken))))
        assert_true(Bool(found), what[i])
        assert_true(found.value() == ApiError.Unreadable(what[i]), what[i])


def _offerings_page(rows: String, next: String) -> String:
    return xml(
        "DescribeInstanceTypeOfferingsResponse",
        "<instanceTypeOfferingSet>" + rows + "</instanceTypeOfferingSet>" + next,
    )


def _offering_row(kind: String, zone: String) -> String:
    return (
        "<item><instanceType>"
        + kind
        + "</instanceType><locationType>availability-zone</locationType><location>"
        + zone
        + "</location></item>"
    )


def test_zone_offerings_are_read_by_availability_zone() raises:
    """`zone_offerings` asks for `availability-zone` locations with a page size
    and reads each row into the type and the zone, over two pages, and a row
    with no location is unreadable. It catches a read of the wrong location
    type."""
    var c = client(
        _answers(
            Answer.ok(_offerings_page(_offering_row("p5.48xlarge", "zone-a1"), "<nextToken>more</nextToken>")),
            Answer.ok(_offerings_page(_offering_row("m7g.metal", "zone-b1"), "")),
        )
    )
    var rows = c.api.zone_offerings(_region())
    assert_equal(len(rows), 2)
    assert_equal(rows[0].instance_type.as_str(), "p5.48xlarge")
    assert_equal(rows[0].zone.as_str(), "zone-a1")
    assert_equal(rows[1].instance_type.as_str(), "m7g.metal")
    assert_equal(rows[1].zone.as_str(), "zone-b1")
    var sent = c.script.sent()
    assert_true(param_is(sent[0], "Action", "DescribeInstanceTypeOfferings"))
    assert_true(param_is(sent[0], "LocationType", "availability-zone"))
    assert_true(param_is(sent[0], "MaxResults", "1000"))
    assert_true(param_is(sent[1], "NextToken", "more"))

    var missing = _offerings_page("<item><instanceType>m7g.metal</instanceType></item>", "")
    var broken = client(_answers(Answer.ok(missing)))
    var found = Optional[ApiError]()
    var region = _region()
    try:
        _ = broken.api.zone_offerings(region)
    except e:
        found = e^
    assert_true(found.value() == ApiError.Unreadable("location is missing"))


def test_spot_prices_are_requested_from_now_and_read_as_written() raises:
    """`spot_prices` asks for Linux/UNIX prices from the clock's time with a
    page size, reads each row into the type, the zone and the price text exactly
    as written, and a row with no price is unreadable. It catches a price parsed
    into a float and a request with no start time, which returns the whole
    history."""
    var body = String(
        "<spotPriceHistorySet><item><instanceType>p5.48xlarge</instanceType>"
        "<productDescription>Linux/UNIX</productDescription><spotPrice>12.3400000000</spotPrice>"
        "<timestamp>2026-11-05T01:00:00.000Z</timestamp><availabilityZone>zone-a1</availabilityZone></item>"
        "</spotPriceHistorySet>"
    )
    var c = client(_answers(Answer.ok(xml("DescribeSpotPriceHistoryResponse", body))))
    var rows = c.api.spot_prices(_region())
    assert_equal(len(rows), 1)
    assert_equal(rows[0].instance_type.as_str(), "p5.48xlarge")
    assert_equal(rows[0].zone.as_str(), "zone-a1")
    assert_equal(rows[0].usd_per_hour, "12.3400000000")
    var request = c.script.sent()[0].copy()
    assert_true(param_is(request, "Action", "DescribeSpotPriceHistory"))
    assert_true(param_is(request, "ProductDescription.1", "Linux/UNIX"))
    assert_true(param_is(request, "StartTime", "2026-11-05T01:01:01Z"))
    assert_true(param_is(request, "MaxResults", "1000"))

    var broken_body = body.replace("<spotPrice>12.3400000000</spotPrice>", "")
    var broken = client(_answers(Answer.ok(xml("DescribeSpotPriceHistoryResponse", broken_body))))
    var found = Optional[ApiError]()
    var region = _region()
    try:
        _ = broken.api.spot_prices(region)
    except e:
        found = e^
    assert_true(found.value() == ApiError.Unreadable("spotPrice is missing"))


def _block(duration: String, start: String) -> String:
    return (
        "<item><capacityBlockOfferingId>cb-0123456789abcdef0</capacityBlockOfferingId>"
        "<instanceType>p5.48xlarge</instanceType><availabilityZone>zone-a1</availabilityZone>"
        "<instanceCount>2</instanceCount><startDate>"
        + start
        + "</startDate><endDate>2026-11-09T11:30:00.000Z</endDate>"
        + duration
        + "<upfrontFee>1234.5600</upfrontFee><currencyCode>USD</currencyCode><tenancy>default</tenancy></item>"
    )


def _block_page(items: String) -> String:
    return xml("DescribeCapacityBlockOfferingsResponse", "<capacityBlockOfferingSet>" + items + "</capacityBlockOfferingSet>")


def _same_block(have: BlockOffering, start: UInt64, minutes: UInt64) raises:
    assert_equal(have.id, "cb-0123456789abcdef0")
    assert_equal(have.instance_type.as_str(), "p5.48xlarge")
    assert_equal(have.zone.as_str(), "zone-a1")
    assert_equal(have.instance_count, UInt32(2))
    assert_equal(have.start_unix_seconds, start)
    assert_equal(have.duration_minutes, minutes)
    assert_equal(have.upfront_fee, "1234.5600")
    assert_equal(have.currency, "USD")


def test_capacity_blocks_are_read_with_their_terms() raises:
    """`capacity_block_offerings` asks for the length in hours with a page size
    and reads each offering: the id, type, zone, count, start in seconds since
    the epoch, the length as hours and minutes together in minutes (minutes may
    be absent), the fee text and the currency. It catches a duration that drops
    the minutes or counts the hours as minutes."""
    var long = _block(
        "<capacityBlockDurationHours>24</capacityBlockDurationHours>"
        "<capacityBlockDurationMinutes>30</capacityBlockDurationMinutes>",
        "2026-11-05T12:00:00.000Z",
    )
    var short = _block(
        "<capacityBlockDurationHours>48</capacityBlockDurationHours>",
        "2026-11-06T00:00:00Z",
    )
    var c = client(_answers(Answer.ok(_block_page(long + short))))
    var blocks = c.api.capacity_block_offerings(_region(), 24)
    assert_equal(len(blocks), 2)
    _same_block(blocks[0], 1_793_880_000, 24 * 60 + 30)
    _same_block(blocks[1], 1_793_923_200, 48 * 60)
    var pairs = List[String]()
    for pair in form(c.script.sent()[0]):
        if pair.key != "Version":
            pairs.append(pair.key + "=" + pair.value)
    assert_equal(len(pairs), 3)
    assert_equal(pairs[0], "Action=DescribeCapacityBlockOfferings")
    assert_equal(pairs[1], "CapacityDurationHours=24")
    assert_equal(pairs[2], "MaxResults=100")


def test_a_capacity_block_with_a_missing_or_bad_field_is_unreadable() raises:
    """A Capacity Block offering with no hours, minutes that are not a number, a
    start that is not a time, or a missing id is unreadable. It catches a start
    that wraps around into a far future."""
    var hours = String("<capacityBlockDurationHours>24</capacityBlockDurationHours>")
    var items = List[String]()
    items.append(_block("", "2026-11-05T12:00:00Z"))
    items.append(
        _block(hours + "<capacityBlockDurationMinutes>x</capacityBlockDurationMinutes>", "2026-11-05T12:00:00Z")
    )
    items.append(_block(hours, "soon"))
    items.append(_block(hours, "2026-11-05T12:00:00Z").replace("cb-0123456789abcdef0", ""))
    var what: List[String] = [
        "capacityBlockDurationHours is missing",
        "capacityBlockDurationMinutes is not a number",
        "startDate is not a time since the epoch",
        "capacityBlockOfferingId is missing",
    ]
    for i in range(len(what)):
        var c = client(_answers(Answer.ok(_block_page(items[i]))))
        var found = Optional[ApiError]()
        var region = _region()
        try:
            _ = c.api.capacity_block_offerings(region, 24)
        except e:
            found = e^
        assert_true(Bool(found), what[i])
        assert_true(found.value() == ApiError.Unreadable(what[i]), what[i])


def main() raises:
    test_instance_types_are_requested_signed_and_read_into_the_model()
    test_a_catalog_call_goes_to_the_region_it_is_given()
    test_a_list_in_two_pages_is_read_whole()
    test_a_page_that_fails_or_repeats_its_token_fails_the_list()
    test_an_instance_type_with_a_missing_or_bad_field_is_unreadable()
    test_zone_offerings_are_read_by_availability_zone()
    test_spot_prices_are_requested_from_now_and_read_as_written()
    test_capacity_blocks_are_read_with_their_terms()
    test_a_capacity_block_with_a_missing_or_bad_field_is_unreadable()
    print("test_http_catalog: PASS")
