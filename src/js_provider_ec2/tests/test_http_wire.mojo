# =============================================================================
# test_http_wire.mojo: what every call of the real client shares: how a request
# is signed and sent, how an error answer is told, how a transport failure is
# told, how a document that is not XML is refused, and how a form is escaped.
#
# The port of the seven tests of crates/js-provider-ec2/tests/http/wire.rs. The
# client runs over a scripted transport (no socket) and a fixed wall clock.
#
# The API these tests assume. Every test file of the real client (test_http_*,
# test_fixtures_*, test_loopback) uses the same support module, which is part of
# the package as the rig is (Mojo test programs cannot import one another):
#
# js_provider_ec2/script.mojo (the port of tests/http/script.rs):
#   comptime String KEY_ID = "AKIAEXAMPLE", SECRET = "example-secret-access-key",
#     SESSION = "example-session-token", REGION = "region-a", IMDS =
#     "http://169.254.169.254"; comptime Int NOW_SECONDS = 1_793_836_800 + 3_661
#     (2026-11-05 01:01:01 UTC).
#   struct Answer(Copyable, Movable): what the transport answers to one request.
#     Answer.ok(body: String) (status 200), Answer.status(code: Int, body:
#     String), Answer.bytes(code: Int, body: List[UInt8]), Answer.fails(text:
#     String) (the transport raises Error(text)), Answer.timeout() (the
#     transport raises Error("HttpError[TIMEOUT]: request timed out")).
#   struct Script(AwsHttpTransport, Copyable, Movable): a handle (copies share
#     the script). Script(answers: List[Answer]); sent(self) ->
#     List[CredentialHttpRequest] (every request, in order); left(self) -> Int
#     (the answers not yet given); push(self, answers: List[Answer]). A request
#     with no answer left raises Error("the script has no answer for a request").
#   struct WallClock(AwsClock, Copyable, Movable): a handle (copies share the
#     time). WallClock.fixed() reads NOW_SECONDS; advance(self, seconds: Int).
#   struct Client(Movable): `api: HttpEc2[Script, WallClock]`, `script: Script`,
#     `clock: WallClock`. client(answers: List[Answer]) raises -> Client: region
#     REGION, StaticKeys.new(KEY_ID, SECRET, SESSION), the fixed clock.
#     client_in(region: String, answers) raises -> Client: the same for another
#     region. client_over(credentials: Credentials, answers, clock: WallClock)
#     raises -> Client: REGION with the credentials and the clock given.
#   Readers of a CredentialHttpRequest: url_of(request) -> String
#     (`scheme://host[:port]target`, the port left out when it is the scheme's
#     own: 80 or 443); header_of(request, name) -> Optional[String] (the name
#     is matched without regard to case); body_text(request) -> String;
#     form(request) -> List[Tag] (the parameters of a form body in order sent,
#     names and values percent-decoded); param(request, name) ->
#     Optional[String]; has_param(request, name) -> Bool; param_is(request,
#     name, value) -> Bool; signed_headers(request) -> List[String] (the names
#     in `SignedHeaders=` of the authorization header); json_body(request) ->
#     JsonValue.
#   xml(root: String, body: String) -> String: `body` inside the root element
#     `root`, after the declaration and a request id of zeros.
#   fixture(name: String) raises -> String: the text of
#     src/js_provider_ec2/tests/fixtures/api/<name>.
#
# js_provider_ec2/http_api.mojo:
#   struct HttpEc2[X: AwsHttpTransport, K: AwsClock](Ec2Api, Copyable, Movable,
#     Writable): HttpEc2.new(region: Region, credentials: Credentials,
#     transport: X, clock: K) -> HttpEc2[X, K] (a copy shares its credential
#     cache and the transport); every method of Ec2Api (as test_fake.mojo lists
#     them), each raising ApiError; EC2_API_VERSION: comptime String =
#     the version of the cloud's query protocol, as the cloud spells it. Writable
#     as `HttpEc2(region: <code>)` and nothing else.
# js_provider_ec2/credential.mojo: StaticKeys, Credentials (see
#     test_http_credential.mojo).
# A transport that raises is told by its text: `HttpError[TIMEOUT]` or
# `HttpError[CONNECT_TIMEOUT]` is ApiError.Timeout(); any other text is
# ApiError.Transport("the request failed (<KIND>)") with KIND the word between
# the brackets of `HttpError[<KIND>]`, or ApiError.Transport("the request
# failed") when the text has no brackets: the client's own words, never the
# transport's text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from aws_core import (
    AwsCredential,
    AwsEndpoint,
    FixedClock,
    Header,
    build_sigv4_signed_request,
)

from js_provider_ec2.error import ApiError
from js_provider_ec2.http_api import EC2_API_VERSION
from js_provider_ec2.launch import DescribeFilter, InstanceId, Tag
from js_provider_ec2.model import Region
from js_provider_ec2.script import (
    KEY_ID,
    NOW_SECONDS,
    REGION,
    SECRET,
    SESSION,
    Answer,
    client,
    form,
    header_of,
    param,
    url_of,
    xml,
)

comptime _FORM: String = "application/x-www-form-urlencoded; charset=utf-8"


def _answers(*items: Answer) -> List[Answer]:
    var out = List[Answer]()
    for item in items:
        out.append(item.copy())
    return out^


def _region() raises -> Region:
    return Region.new(REGION)


def _types_error(api_answers: List[Answer]) raises -> Optional[ApiError]:
    var c = client(api_answers)
    var region = _region()
    try:
        _ = c.api.instance_types(region)
    except e:
        return Optional[ApiError](e^)
    return Optional[ApiError]()


def _error_body(code: String) -> String:
    return (
        "<Response><Errors><Error><Code>"
        + code
        + "</Code><Message>private text</Message></Error></Errors><RequestID>0</RequestID></Response>"
    )


def test_a_request_carries_the_signature_of_what_it_sends() raises:
    """The signature of a request is the Signature Version 4 of exactly the
    method, host, path, headers and body the request carries, for the fixed key,
    the service and region and the clock's time: the same call signed again
    here gives the same headers. It catches a request signed over other bytes
    than it sends."""
    var c = client(_answers(Answer.ok(xml("DescribeInstanceTypesResponse", ""))))
    _ = c.api.instance_types(_region())
    var sent = c.script.sent()
    assert_equal(len(sent), 1)
    var request = sent[0].copy()
    var clock = FixedClock(NOW_SECONDS)
    var endpoint = AwsEndpoint.https("ec2.region-a.amazonaws.com")
    var expected = build_sigv4_signed_request(
        "POST",
        AwsCredential(KEY_ID, SECRET, SESSION),
        REGION,
        "ec2",
        endpoint,
        "/",
        _FORM,
        Span(request.body),
        List[Header](),
        clock,
    )
    var compared = 0
    for i in range(len(expected.headers)):
        var name = expected.headers[i].name
        var have = header_of(request, name)
        assert_true(Bool(have), name)
        assert_equal(have.value(), expected.headers[i].value, name)
        compared += 1
    # Host, content type, length, date, token and authorization at least.
    assert_true(compared >= 5)
    assert_true(Bool(header_of(request, "authorization")))


def test_an_xml_error_answer_is_its_code_whatever_the_status() raises:
    """An error answer is told by the cloud's code alone, whatever its HTTP
    status (a 4xx and a 5xx alike), in both XML shapes (`Response/Errors/Error`
    and `ErrorResponse/Error`): a throttle is throttled, a denial denied, any
    other code refused, and the message of the answer is in no error text. It
    catches an error mapped from the status and one that keeps the cloud's
    message."""
    var other = String(
        "<ErrorResponse><Error><Type>Sender</Type><Code>Blocked</Code><Message>private text</Message></Error></ErrorResponse>"
    )
    var statuses: List[Int] = [400, 500, 503, 403, 403]
    var codes: List[String] = [
        "InsufficientInstanceCapacity",
        "InsufficientInstanceCapacity",
        "RequestLimitExceeded",
        "UnauthorizedOperation",
        "Blocked",
    ]
    var bodies: List[String] = [
        _error_body("InsufficientInstanceCapacity"),
        _error_body("InsufficientInstanceCapacity"),
        _error_body("RequestLimitExceeded"),
        _error_body("UnauthorizedOperation"),
        other,
    ]
    for i in range(len(codes)):
        var found = _types_error(_answers(Answer.status(statuses[i], bodies[i])))
        assert_true(Bool(found), codes[i])
        var error = found.value().copy()
        assert_true(error == ApiError.answered(codes[i]), codes[i])
        assert_false(String(error).find("private text").or_else(-1) >= 0)
    var throttled = _types_error(_answers(Answer.status(503, _error_body("RequestLimitExceeded"))))
    assert_true(throttled.value().is_throttled())
    var denied = _types_error(_answers(Answer.status(403, _error_body("AuthFailure"))))
    assert_true(denied.value().is_denied())
    var refused = _types_error(_answers(Answer.status(400, _error_body("InvalidParameterValue"))))
    assert_true(refused.value().is_refused())


def test_an_error_answer_with_no_code_is_unreadable_with_its_status() raises:
    """An error answer with no code (a body that is not XML, an empty body, an
    XML document with no `Code`, or an empty `Code`) is unreadable and names its
    status. It catches an unreadable error turned into a refusal or a success."""
    var bodies: List[String] = [
        "<html><body>Bad Gateway</body></html>",
        "",
        "<Response><Errors/></Response>",
        "<Response><Errors><Error><Code> </Code></Error></Errors></Response>",
        "plain text <",
    ]
    for body in bodies:
        var found = _types_error(_answers(Answer.status(502, body)))
        assert_true(Bool(found), body)
        assert_true(
            found.value() == ApiError.Unreadable("an error answer with no code (HTTP 502)"),
            body,
        )


def test_a_transport_failure_is_told_by_kind_and_never_retried() raises:
    """A timeout of the transport is `ApiError.Timeout` and any other transport
    failure is a `Transport` error that holds the client's own words and no
    detail of the request, and neither is retried: one request is sent and the
    answers left in the script are not used. It catches a retry and a timeout
    told as a refusal."""
    var c = client(_answers(Answer.timeout(), Answer.ok("")))
    var timed_out = Optional[ApiError]()
    var region = _region()
    try:
        _ = c.api.instance_types(region)
    except e:
        timed_out = e^
    assert_true(timed_out.value() == ApiError.Timeout())
    assert_equal(len(c.script.sent()), 1)
    assert_equal(c.script.left(), 1)

    var texts: List[String] = [
        "HttpError[PEER_RESET]: connection reset by host-detail-one",
        "HttpError[BODY_TOO_LARGE]: more than the limit from host-detail-two",
        "HttpError[CONNECT_FAILED]: refused by host-detail-three",
    ]
    var words: List[String] = [
        "the request failed (PEER_RESET)",
        "the request failed (BODY_TOO_LARGE)",
        "the request failed (CONNECT_FAILED)",
    ]
    for i in range(len(texts)):
        var found = _types_error(_answers(Answer.fails(texts[i])))
        assert_true(found.value() == ApiError.Transport(words[i]), words[i])
    var bare = _types_error(_answers(Answer.fails("an odd failure at host-detail-four")))
    assert_true(bare.value() == ApiError.Transport("the request failed"))
    var connect_timeout = _types_error(_answers(Answer.fails("HttpError[CONNECT_TIMEOUT]: no answer")))
    assert_true(connect_timeout.value() == ApiError.Timeout())


def test_a_success_answer_that_is_not_a_document_is_unreadable() raises:
    """A success answer that is not a document (bytes that are not UTF-8, text
    that is not XML, an unclosed element, a mismatched end tag, an undefined
    entity, an empty body) is unreadable, never an empty list. It catches an
    answer that fails to parse read as nothing found."""
    var bodies = List[List[UInt8]]()
    var not_text = List[UInt8]()
    not_text.append(0xFF)
    not_text.append(0xFE)
    not_text.append(0x3C)
    bodies.append(not_text^)
    var texts: List[String] = ["just text", "<a><b>", "<a><b></a>", "<a>&nothing;</a>", ""]
    for text in texts:
        var bytes = List[UInt8]()
        bytes.extend(Span(text.as_bytes()))
        bodies.append(bytes^)
    for body in bodies:
        var c = client(_answers(Answer.bytes(200, body.copy())))
        var found = Optional[ApiError]()
        try:
            _ = c.api.describe_instances(DescribeFilter.Tags(List[Tag]()))
        except e:
            found = e^
        assert_true(Bool(found), String(len(body)))
        assert_true(found.value().is_unreadable(), String(len(body)))


def test_a_filter_value_with_special_characters_arrives_intact() raises:
    """A tag filter with a value of characters a form must escape (space, `&`,
    `=`, `%`, `+`, a non-ASCII letter) arrives intact. It catches a body built
    without escaping, which would split one parameter into two."""
    var c = client(_answers(Answer.ok(xml("DescribeInstancesResponse", ""))))
    var value = String("a b&c=d%e+f\u00e9")
    var tags = List[Tag]()
    tags.append(Tag("k", value))
    var rows = c.api.describe_instances(DescribeFilter.Tags(tags^))
    assert_equal(len(rows), 0)
    var sent = c.script.sent()
    var found = param(sent[0], "Filter.1.Value.1")
    assert_true(Bool(found))
    assert_equal(found.value(), value)
    # The name and the version are the two parameters in front.
    var pairs = form(sent[0])
    assert_equal(pairs[0].key, "Action")
    assert_equal(pairs[0].value, "DescribeInstances")
    assert_equal(pairs[1].key, "Version")
    assert_equal(pairs[1].value, EC2_API_VERSION)


def test_the_text_of_the_client_is_its_region() raises:
    """The text of the client names its region and nothing else, and a terminate
    of no ids still sends one request. It catches a text that prints the
    transport or the key."""
    var c = client(_answers(Answer.ok("")))
    assert_equal(String(c.api), "HttpEc2(region: region-a)")
    c.api.terminate_instances(List[InstanceId]())
    assert_equal(len(c.script.sent()), 1)
    assert_equal(url_of(c.script.sent()[0]), "https://ec2.region-a.amazonaws.com/")


def main() raises:
    test_a_request_carries_the_signature_of_what_it_sends()
    test_an_xml_error_answer_is_its_code_whatever_the_status()
    test_an_error_answer_with_no_code_is_unreadable_with_its_status()
    test_a_transport_failure_is_told_by_kind_and_never_retried()
    test_a_success_answer_that_is_not_a_document_is_unreadable()
    test_a_filter_value_with_special_characters_arrives_intact()
    test_the_text_of_the_client_is_its_region()
    print("test_http_wire: PASS")
