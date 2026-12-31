# =============================================================================
# test_http_transport.mojo: the production transport, `HttpStsTransport`, against a loopback receiver.
#
# The Rust `UreqTransport` has no test of its own in crates/js-logmint; the properties its doc comment states (one request
# per call, no redirect, an HTTP error status an answer, the answer bounded, a failure of its kind only) are asserted here
# on komira's `http_client`. The STS is js_alert's `Receiver` on 127.0.0.1, which answers a fixed status and body and
# records the request; the endpoint is `http://127.0.0.1:<port>`, which the endpoint rule accepts for a loopback literal.
# Nothing dials anything else: the https call goes to a loopback port nothing listens on.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from async_rt.runtime.tcp_stream import TcpListener
from aws_core import Header
from clock import ManualClock
from js_alert import Receiver, ReceiverLeg

from js_logmint import (
    Bucket,
    Credential,
    HttpStsTransport,
    LogPrefix,
    MAX_RESPONSE_BYTES,
    MintError,
    MintRequest,
    RoleArn,
    STS_API_VERSION,
    StsEndpoint,
    StsMinter,
    StsRequest,
    TransportError,
    Unavailable,
)
from js_logmint.http_transport import transport_failure

comptime _Sts = StsMinter[HttpStsTransport, ManualClock]
comptime _SEC: UInt64 = 1_000_000_000
comptime _START: UInt64 = 1_800_000_000
comptime _LIMIT_NS: UInt64 = 5_000_000_000


def _answer() -> String:
    return (
        "<AssumeRoleResponse><AssumeRoleResult><Credentials><AccessKeyId>ASIAEXAMPLE</AccessKeyId>"
        + "<SecretAccessKey>minted-secret</SecretAccessKey><SessionToken>minted-token</SessionToken>"
        + "<Expiration>2027-01-15T09:00:00Z</Expiration></Credentials></AssumeRoleResult></AssumeRoleResponse>"
    )


def _closed_port() raises -> UInt16:
    """A loopback port nothing listens on: one a receiver held and let go."""
    var receiver = Receiver.start(200)
    return receiver.port()


struct _Mint(ReceiverLeg):
    """One mint over the HTTP transport, made on the thread that is not serving."""

    var minter: _Sts
    var request: MintRequest
    var credential: Optional[Credential]
    var error: Optional[MintError]

    def __init__(out self, var minter: _Sts, var request: MintRequest):
        self.minter = minter^
        self.request = request^
        self.credential = Optional[Credential]()
        self.error = Optional[MintError]()

    def run(mut self) raises:
        try:
            self.credential = Optional[Credential](self.minter.mint(self.request))
        except e:
            self.error = Optional[MintError](e)


def _leg(url: String, limit_ns: UInt64 = _LIMIT_NS) raises -> _Mint:
    var minter = _Sts(
        HttpStsTransport(limit_ns),
        ManualClock(start_ns=_START * _SEC),
        StsEndpoint.parse(url, "us-east-1"),
        RoleArn.new("arn:aws:iam::example:role/js-logs"),
        Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), (_START + 86_400) * _SEC),
    )
    return _Mint(minter^, MintRequest(Bucket.new("logs"), LogPrefix.new("a/b"), "host-1", UInt64(3600)))


def _mint_against(status: Int, body: String) raises -> _Mint:
    """One mint against a receiver that answers `status` and `body`."""
    var receiver = Receiver.start_with(status, body)
    var leg = _leg("http://" + receiver.addr())
    receiver.during(leg)
    assert_equal(len(receiver.requests()), 1)
    return leg^


def test_a_mint_over_http_sends_one_signed_post_and_reads_the_credential() raises:
    """Asserts that a mint over the HTTP transport sends exactly one `POST` to `/` of the endpoint, with the
    `content-type`, the `host` of the loopback authority, `x-amz-date` `20270115T080000Z` and an `authorization` of
    `AWS4-HMAC-SHA256` for the key `AKIDMINT` in `us-east-1`, and the form body of the call; and that the answer's
    credential comes back whole, with its expiry. Catches a transport that drops the headers or the body, sends a second
    request, or reads the answer wrongly."""
    var receiver = Receiver.start_with(200, _answer())
    var leg = _leg("http://" + receiver.addr())
    receiver.during(leg)
    assert_false(Bool(leg.error))
    assert_true(
        leg.credential.value()
        == Credential("ASIAEXAMPLE", "minted-secret", Optional[String]("minted-token"), (_START + 3600) * _SEC)
    )
    var seen = receiver.requests()
    assert_equal(len(seen), 1)
    assert_equal(seen[0].method, "POST")
    assert_equal(seen[0].path, "/")
    assert_equal(seen[0].header("content-type").value(), "application/x-www-form-urlencoded")
    assert_equal(seen[0].header("host").value(), receiver.addr())
    assert_equal(seen[0].header("x-amz-date").value(), "20270115T080000Z")
    assert_true(
        seen[0]
        .header("authorization")
        .value()
        .startswith("AWS4-HMAC-SHA256 Credential=AKIDMINT/20270115/us-east-1/sts/aws4_request, SignedHeaders=")
    )
    assert_true(seen[0].body.startswith("Action=AssumeRole&Version=" + STS_API_VERSION + "&RoleArn=arn%3Aaws%3Aiam"))
    assert_true("&RoleSessionName=js-4a1796ac493525ff45c4e74eef19d7a3&DurationSeconds=3600&Policy=" in seen[0].body)


def test_an_http_error_status_is_an_answer_and_a_redirect_is_not_followed() raises:
    """Asserts that over the HTTP transport a 503 `ServiceUnavailable` is `Unavailable` with its status and code, a 403
    `AccessDenied` is `Refused`, and a 302 is `Refused` with its status (the receiver saw one request: nothing followed
    it). Catches a transport that turns an error status into a failure, or follows a redirect with a signed body."""
    var down = _mint_against(503, "<Error><Code>ServiceUnavailable</Code></Error>")
    assert_true(down.error.value() == MintError.unavailable(Unavailable.status(503, "ServiceUnavailable")))
    var denied = _mint_against(403, "<Error><Code>AccessDenied</Code></Error>")
    assert_equal(String(denied.error.value()), "the STS refused the mint: status 403, code `AccessDenied`")
    var moved = _mint_against(302, "")
    assert_equal(String(moved.error.value()), "the STS refused the mint: status 302, code ``")


def test_an_answer_is_read_up_to_the_bound_and_no_further() raises:
    """Asserts that an answer body of exactly `MAX_RESPONSE_BYTES` is read whole (a 403 with that many bytes is `Refused`
    with its status and an empty code) and that one byte more fails the call with `TransportError.TooLarge`, which is
    `Unavailable`. Catches a transport with no bound on the answer, or one off by a byte."""
    assert_equal(MAX_RESPONSE_BYTES, 2 * 1024 * 1024)
    var whole = _mint_against(403, String("x") * MAX_RESPONSE_BYTES)
    assert_equal(String(whole.error.value()), "the STS refused the mint: status 403, code ``")
    var over = _mint_against(403, String("x") * (MAX_RESPONSE_BYTES + 1))
    assert_true(over.error.value() == MintError.unavailable(Unavailable.transport(TransportError.TooLarge)))


def test_a_call_that_gets_no_answer_fails_with_its_kind_only() raises:
    """Asserts that a call to a loopback port nothing listens on fails `Unavailable` with a `the connection failed (..)`
    text that holds no address (komira's text of a refused dial reads as `ConnectFailed`), that an https call to such a port fails the same way (the TLS client is built and dials),
    and that a listener that holds the connection and never answers the call fails it with `TransportError.Timeout` at
    the limit the transport was made with. Catches a failure that repeats the URL, and a call with no deadline."""
    var port = _closed_port()
    var refused = _leg("http://127.0.0.1:" + String(Int(port)))
    refused.run()
    var text = String(refused.error.value())
    assert_equal(text, "the STS is unavailable: the connection failed (ConnectFailed)")
    assert_false("127.0.0.1" in text, text)

    var transport = HttpStsTransport(_LIMIT_NS)
    var secure = StsRequest("POST", "https://127.0.0.1:" + String(Int(port)) + "/", List[Header](), "a=b")
    var failed = False
    try:
        _ = transport.send(secure)
    except e:
        failed = True
        assert_false("127.0.0.1" in String(e), String(e))
    assert_true(failed, "an https call to a closed port was answered")

    var instant = HttpStsTransport(0)
    var plain = StsRequest("POST", "http://127.0.0.1:" + String(Int(port)) + "/", List[Header](), "a=b")
    var given_up = False
    try:
        _ = instant.send(plain)
    except e:
        given_up = True
    assert_true(given_up, "a call with no time to spend was answered")

    var listener = TcpListener.bind_loopback(port=UInt16(0), backlog=Int32(4))
    var silent = _leg("http://127.0.0.1:" + String(Int(listener.local_port())), limit_ns=200_000_000)
    silent.run()
    _ = listener^
    assert_true(
        silent.error.value() == MintError.unavailable(Unavailable.transport(TransportError.Timeout)),
        String(silent.error.value()),
    )


def test_an_answer_cut_short_is_an_unavailable_connection_failure() raises:
    """Asserts that a receiver that promises 100 bytes, sends 5 and hangs up fails the mint `Unavailable` with the
    transport failure `the connection failed (UnexpectedEof)`, not a credential read from half an answer. Catches a
    transport that hands back a body that ends early as if it were whole."""
    var receiver = Receiver.start_cut(200, 100, "short")
    var leg = _leg("http://" + receiver.addr())
    receiver.during(leg)
    assert_equal(String(leg.error.value()), "the STS is unavailable: the connection failed (UnexpectedEof)")


def test_a_request_the_transport_cannot_send_is_a_request_error() raises:
    """Asserts that a method other than `POST` and a URL that is not one are each `TransportError.Request`, and that
    nothing is dialled for them. Catches a transport that sends what it was not built for."""
    var transport = HttpStsTransport(_LIMIT_NS)
    var receiver = Receiver.start(200)
    var wrong_method = StsRequest("GET", "http://" + receiver.addr() + "/", List[Header](), "")
    var not_a_url = StsRequest("POST", "no scheme here", List[Header](), "")
    var failures = List[TransportError]()
    try:
        _ = transport.send(wrong_method)
    except e:
        failures.append(e)
    try:
        _ = transport.send(not_a_url)
    except e:
        failures.append(e)
    assert_equal(len(failures), 2)
    assert_true(failures[0] == TransportError.Request)
    assert_true(failures[1] == TransportError.Request)
    assert_equal(len(receiver.requests()), 0)


def test_komiras_failure_texts_are_read_for_their_kind_only() raises:
    """Asserts how the text of a komira `http_client` failure is read: a timeout of the call or of the dial is
    `Timeout`, an over-long body is `TooLarge`, a refused dial, a failed read, a body that ends early and a connection
    reset are each a `the connection failed (<kind>)` of their own kind, and any other text is `Exchange`; and that the
    text itself, which may name a host, is not kept. Catches a classification that turns a timeout into a refusal, and
    a failure that carries a host name."""
    assert_true(transport_failure("HttpError[TIMEOUT]: no answer from host-1.example") == TransportError.Timeout)
    assert_true(transport_failure("HttpError[CONNECT_TIMEOUT]: dial") == TransportError.Timeout)
    assert_true(transport_failure("HttpError[BODY_TOO_LARGE]: more") == TransportError.TooLarge)
    assert_true(transport_failure("TcpStream.connect: connect failed (errno=111)") == TransportError.io("ConnectFailed"))
    assert_true(transport_failure("HttpError[CONNECT_FAILED]: host-1.example") == TransportError.io("ConnectFailed"))
    assert_true(transport_failure("HttpError[IO_ERROR]: errno 5") == TransportError.io("IoError"))
    assert_true(transport_failure("HttpError[EOF_MID_RESPONSE: short body - CL=100 got=5]: collect_body") == TransportError.io("UnexpectedEof"))
    assert_true(transport_failure("HttpError[RETRYABLE_TRANSPORT]: reset") == TransportError.io("ConnectionReset"))
    assert_true(transport_failure("HttpError[TLS_VERIFY_FAILED]: host-1.example") == TransportError.Exchange)
    assert_false("host-1" in String(transport_failure("HttpError[CONNECT_FAILED]: host-1.example")))


def main() raises:
    test_a_mint_over_http_sends_one_signed_post_and_reads_the_credential()
    test_an_http_error_status_is_an_answer_and_a_redirect_is_not_followed()
    test_an_answer_is_read_up_to_the_bound_and_no_further()
    test_a_call_that_gets_no_answer_fails_with_its_kind_only()
    test_an_answer_cut_short_is_an_unavailable_connection_failure()
    test_a_request_the_transport_cannot_send_is_a_request_error()
    test_komiras_failure_texts_are_read_for_their_kind_only()
    print("test_http_transport: PASS")
