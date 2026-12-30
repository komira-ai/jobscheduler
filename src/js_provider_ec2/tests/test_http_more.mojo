# =============================================================================
# test_http_more.mojo: the edges of the real client's support that the other
# test_http_* files do not reach: the two time spellings, the numbers read off an
# answer, products with no hourly price, an answer or an error body that is not
# text, an address the client cannot use, the readers of a request, a server
# with more than one reply or none, and the texts of a few records.
#
# New tests of this port (the Rust crate has no counterpart: it used the `time`
# and `serde_json` crates for these edges).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from aws_core import CredentialHttpRequest, Header
from xml import XmlNode

from js_provider_ec2.credential import Credentials, StaticKeys
from js_provider_ec2.error import ApiError, SettingsError
from js_provider_ec2.http_api import connect
from js_provider_ec2.kind import Refused
from js_provider_ec2.launch import BlockPurchase, CapacityReservationId, DescribeFilter, InstanceId, LaunchPurchase, Tag
from js_provider_ec2.loopback import CannedServer, Reply
from js_provider_ec2.model import Region
from js_provider_ec2.reading import number, parse_document
from js_provider_ec2.script import Answer, client, form, signed_headers, url_of, xml
from js_provider_ec2.timefmt import parse_rfc3339, stamp
from js_provider_ec2.translate import Dropped

comptime _NOON: Int = 1_793_836_800 + 7_261


def _keys() -> StaticKeys:
    return StaticKeys.new("AKIAEXAMPLE", "example-secret-access-key", Optional[String]())


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def test_an_rfc3339_time_is_read_to_seconds_with_its_offset() raises:
    """A time is read to seconds since the epoch with its fraction dropped and
    its offset applied, `T` and `Z` in either case; a time before the epoch is
    negative. It catches an offset added where it should be taken off."""
    assert_equal(parse_rfc3339("1970-01-01T00:00:00Z").value(), 0)
    assert_equal(parse_rfc3339("2026-11-05T02:01:01Z").value(), _NOON)
    assert_equal(parse_rfc3339("2026-11-05T04:01:01+02:00").value(), _NOON)
    assert_equal(parse_rfc3339("2026-11-04T20:31:01-05:30").value(), _NOON)
    assert_equal(parse_rfc3339("2026-11-05t02:01:01.250z").value(), _NOON)
    assert_equal(parse_rfc3339("2028-02-29T00:00:00Z").value(), 1_835_395_200)
    assert_equal(parse_rfc3339("1969-12-31T23:59:59Z").value(), -1)


def test_a_text_that_is_not_an_rfc3339_time_is_refused() raises:
    """A text with a field out of its range, a day the month does not have, a
    separator in the wrong place, no zone, a fraction with no digits, an offset
    of the wrong shape or anything after the zone is not a time."""
    var bad: List[String] = [
        "",
        "2026-11-05",
        "2026-13-05T00:00:00Z",
        "2026-00-05T00:00:00Z",
        "2026-04-31T00:00:00Z",
        "2027-02-29T00:00:00Z",
        "2026-11-00T00:00:00Z",
        "2026-11-05T24:00:00Z",
        "2026-11-05T00:60:00Z",
        "2026-11-05T00:00:60Z",
        "2026-11-05T00:00:00",
        "2026-11-05T00:00:00.Z",
        "2026-11-05T00:00:00.5",
        "2026-11-05T00:00:00Zx",
        "2026-11-05T00:00:00+0200",
        "2026-11-05T00:00:00+24:00",
        "2026-11-05T00:00:00+02:60",
        "2026-11-05T00:00:00Q",
        "2026/11/05T00:00:00Z",
        "2026-11-05X00:00:00Z",
        "2026-11-05T00-00-00Z",
        "abcd-11-05T00:00:00Z",
    ]
    for text in bad:
        assert_false(Bool(parse_rfc3339(text)), text)


def test_a_time_is_written_as_the_cloud_takes_it() raises:
    """A time of a request is `YYYY-MM-DDTHH:MM:SSZ` in UTC, the year padded to
    four digits, and reads back to the same second."""
    assert_equal(stamp(0), "1970-01-01T00:00:00Z")
    assert_equal(stamp(_NOON), "2026-11-05T02:01:01Z")
    assert_equal(stamp(-1), "1969-12-31T23:59:59Z")
    var first = parse_rfc3339("0001-01-01T00:00:00Z").value()
    assert_equal(stamp(first), "0001-01-01T00:00:00Z")
    assert_equal(parse_rfc3339(stamp(1_835_395_200 + 86_399)).value(), 1_835_395_200 + 86_399)


def _number_error(root: XmlNode, path: String, max: UInt64) -> Optional[ApiError]:
    try:
        _ = number(root, path, max)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_a_number_of_an_answer_is_unsigned_and_within_its_limit() raises:
    """A number is digits with at most one leading plus, at most its limit; an
    element that is missing or empty is missing and any other text is not a
    number."""
    var root = parse_document(_bytes("<a><n>+7</n><m>256</m><p>x</p><q>+</q><r></r><s>-1</s></a>"))
    assert_equal(number(root, "n", 255), UInt64(7))
    assert_equal(number(root, "m", 256), UInt64(256))
    for path in ["m", "p", "q", "s"]:
        var found = _number_error(root, path, 255)
        assert_true(found.value() == ApiError.Unreadable(path + " is not a number"), path)
    assert_true(_number_error(root, "r", 255).value() == ApiError.Unreadable("r is missing"))
    assert_true(_number_error(root, "z", 255).value() == ApiError.Unreadable("z is missing"))


def _quoted(text: String) -> String:
    var out = String('"')
    for b in text.as_bytes():
        if b == UInt8(ord('"')) or b == UInt8(ord("\\")):
            out += "\\"
        out += chr(Int(b))
    return out + '"'


def test_a_product_with_no_hourly_price_is_left_out() raises:
    """A product whose terms are not an object, whose offer has no price
    dimensions, or whose dimensions are not an object states no hourly price
    and is left out; it is not an error. It catches a product that fails the
    list."""
    var shapes: List[String] = [
        '"terms":{"OnDemand":[]}',
        '"terms":{"OnDemand":{"o":{"x":1}}}',
        '"terms":{"OnDemand":{"o":{"priceDimensions":[]}}}',
    ]
    for shape in shapes:
        var product = '{"product":{"attributes":{"instanceType":"t3.micro"}},' + shape + "}"
        var body = '{"PriceList":[' + _quoted(product) + "]}"
        var answers = List[Answer]()
        answers.append(Answer.ok(body))
        var c = client(answers)
        assert_equal(len(c.api.on_demand_prices(Region.new("region-a"))), 0, shape)


def _error_of(answer: Answer) raises -> Optional[ApiError]:
    var answers = List[Answer]()
    answers.append(answer.copy())
    var c = client(answers)
    var region = Region.new("region-a")
    try:
        _ = c.api.on_demand_prices(region)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def test_a_price_list_that_is_not_a_list_and_a_body_that_is_not_text_are_unreadable() raises:
    """A price list that is not an array, a success body that is not UTF-8 and
    an error body that is not UTF-8 are unreadable, the last with its status."""
    var not_text = List[UInt8]()
    not_text.append(0xFF)
    assert_true(_error_of(Answer.ok("{}")).value() == ApiError.Unreadable("PriceList is missing"))
    assert_true(_error_of(Answer.ok('{"PriceList":"x"}')).value() == ApiError.Unreadable("PriceList is missing"))
    assert_true(_error_of(Answer.bytes(200, not_text.copy())).value() == ApiError.Unreadable("the answer is not JSON"))
    assert_true(
        _error_of(Answer.bytes(400, not_text.copy())).value()
        == ApiError.Unreadable("an error answer with no code (HTTP 400)")
    )


def _unusable(url: String) raises -> Optional[SettingsError]:
    var region = Region.new("region-a")
    try:
        _ = connect(region^, Credentials.InstanceRole(), Optional[String](url), 1_000_000_000)
    except e:
        return Optional[SettingsError](e^)
    return Optional[SettingsError]()


def test_an_address_that_is_not_one_cannot_be_connected_to() raises:
    """An address that is not `scheme://host[:port]` is refused with the
    package's own words, which name no part of the address."""
    var found = _unusable("not an address")
    assert_true(Bool(found))
    assert_equal(String(found.value()), "endpoint: the address of the cloud is not scheme://host[:port]")
    assert_true(found.value() == SettingsError.Endpoint("the address of the cloud is not scheme://host[:port]"))
    assert_true(SettingsError.Endpoint("a") != SettingsError.Endpoint("b"))


def test_a_script_with_no_answer_left_fails_the_call_in_the_clients_words() raises:
    """A request with no answer left in the script is a transport failure with
    no detail, and the request is still kept."""
    var c = client(List[Answer]())
    var failed = Optional[ApiError]()
    var region = Region.new("region-a")
    try:
        _ = c.api.instance_types(region)
    except e:
        failed = e^
    assert_true(failed.value() == ApiError.Transport("the request failed"))
    assert_equal(len(c.script.sent()), 1)


def test_the_readers_of_a_request_decode_and_tolerate() raises:
    """A form is read with `%XX` escapes of either case undone, a bad escape
    left as it is and a pair with no `=` skipped; a request with no signature
    or no signed names has no signed headers; a port that is not the scheme's
    own is in the address."""
    var request = CredentialHttpRequest("POST", "https", "h.example", 443, "/")
    request.body = _bytes("a=%c3%A9&bad&k=%zz&e=")
    var pairs = form(request)
    assert_equal(len(pairs), 3)
    assert_equal(len(pairs[0].value.as_bytes()), 2)
    assert_equal(Int(pairs[0].value.as_bytes()[1]), 0xA9)
    assert_equal(pairs[1].key, "k")
    assert_equal(pairs[1].value, "%zz")
    assert_equal(pairs[2].key, "e")
    assert_equal(pairs[2].value, "")
    request.body = _bytes("m=%4a%4B")
    assert_equal(form(request)[0].value, "JK")
    request.body = _bytes("m=%4")
    assert_equal(form(request)[0].value, "%4")
    assert_equal(len(signed_headers(request)), 0)
    request.headers.append(Header("Authorization", "AWS4-HMAC-SHA256 Credential=x"))
    assert_equal(len(signed_headers(request)), 0)
    var signed = CredentialHttpRequest("POST", "https", "h.example", 443, "/")
    signed.headers.append(Header("Authorization", "x SignedHeaders=host;x-amz-date"))
    assert_equal(len(signed_headers(signed)), 2)
    assert_equal(signed_headers(signed)[1], "x-amz-date")
    assert_equal(url_of(CredentialHttpRequest("GET", "http", "h", 8080, "/p")), "http://h:8080/p")


def test_a_server_gives_its_replies_in_order_and_the_last_repeats() raises:
    """A server with two replies gives the first to the first request and the
    second to the next; a server with no reply answers 500, which the client
    reads as an answer with no code; a header the server did not see is none."""
    var throttle = String(
        "<Response><Errors><Error><Code>RequestLimitExceeded</Code></Error></Errors></Response>"
    )
    var item = String(
        "<item><instanceType>m7g.metal</instanceType><vCpuInfo><defaultVCpus>64</defaultVCpus></vCpuInfo>"
        "<memoryInfo><sizeInMiB>262144</sizeInMiB></memoryInfo>"
        "<processorInfo><supportedArchitectures><item>arm64</item></supportedArchitectures></processorInfo>"
        "<gpuInfo/><bareMetal>true</bareMetal></item>"
    )
    var server = CannedServer.plain()
    server.reply(Reply.text(503, throttle))
    server.reply(Reply.text(200, xml("DescribeInstanceTypesResponse", "<instanceTypeSet>" + item + "</instanceTypeSet>")))
    var region = Region.new("region-a")
    var api = connect(
        Region.new("region-a"),
        Credentials.Keys(
            _keys()
        ),
        Optional[String](server.url()),
        30_000_000_000,
    )
    var first = server.ask_instance_types(api, region)
    assert_true(first.error.value() == ApiError.answered("RequestLimitExceeded"))
    var second = server.ask_instance_types(api, region)
    assert_false(Bool(second.error))
    assert_equal(len(second.types), 1)
    var seen = server.seen()
    assert_equal(len(seen), 2)
    assert_false(Bool(seen[0].header("x-not-sent")))

    var empty = CannedServer.plain()
    var bare = connect(
        Region.new("region-a"), Credentials.Keys(_keys()), Optional[String](empty.url()), 30_000_000_000
    )
    var none = empty.ask_instance_types(bare, region)
    assert_true(none.error.value() == ApiError.Unreadable("an error answer with no code (HTTP 500)"))


def test_the_text_of_a_few_records_names_what_they_are() raises:
    """A refusal is written `field: reason`, a launch into a block names its
    reservation, a variant of a dropped type is named, and two filters or two
    purchases are equal only when everything in them is."""
    assert_equal(String(Refused("region", "bad")), "region: bad")
    assert_equal(String(Dropped.Arch), "Arch")
    assert_equal(String(Dropped.Unnamed), "Unnamed")
    var reservation = CapacityReservationId.new("cr-0123456789abcdef0").value()
    assert_equal(String(LaunchPurchase.CapacityBlock(reservation)), "CapacityBlock(cr-0123456789abcdef0)")
    var a = InstanceId.new("i-0123abcd").value()
    var b = InstanceId.new("i-0123abce").value()
    assert_true(DescribeFilter.Ids([a]) == DescribeFilter.Ids([a]))
    assert_true(DescribeFilter.Ids([a]) != DescribeFilter.Ids([b]))
    assert_true(DescribeFilter.Ids([a]) != DescribeFilter.Ids([a, b]))
    assert_true(DescribeFilter.Ids([a]) != DescribeFilter.Tags(List[Tag]()))
    var one = List[Tag]()
    one.append(Tag("k", "v"))
    var other = List[Tag]()
    other.append(Tag("k", "w"))
    assert_true(DescribeFilter.Tags(one.copy()) == DescribeFilter.Tags(one.copy()))
    assert_true(DescribeFilter.Tags(one.copy()) != DescribeFilter.Tags(other.copy()))
    assert_true(DescribeFilter.Tags(one.copy()) != DescribeFilter.Tags(List[Tag]()))
    assert_true(BlockPurchase("o", one.copy()) != BlockPurchase("o", other.copy()))
    assert_true(BlockPurchase("o", one.copy()) != BlockPurchase("o", List[Tag]()))


def main() raises:
    test_an_rfc3339_time_is_read_to_seconds_with_its_offset()
    test_a_text_that_is_not_an_rfc3339_time_is_refused()
    test_a_time_is_written_as_the_cloud_takes_it()
    test_a_number_of_an_answer_is_unsigned_and_within_its_limit()
    test_a_product_with_no_hourly_price_is_left_out()
    test_a_price_list_that_is_not_a_list_and_a_body_that_is_not_text_are_unreadable()
    test_an_address_that_is_not_one_cannot_be_connected_to()
    test_a_script_with_no_answer_left_fails_the_call_in_the_clients_words()
    test_the_readers_of_a_request_decode_and_tolerate()
    test_a_server_gives_its_replies_in_order_and_the_last_repeats()
    test_the_text_of_a_few_records_names_what_they_are()
    print("test_http_more: PASS")
