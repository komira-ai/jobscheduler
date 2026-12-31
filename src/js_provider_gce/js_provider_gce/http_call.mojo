# =============================================================================
# http_call.mojo: the one request of the real client: the address it is made
# to, the token it carries, how an answer is read as JSON and how a failure is
# told.
#
# The port of `HttpGce::request` and the endpoints of `http.rs` of the Rust
# crate js-provider-gce. Every request carries the access token of the
# credential as a bearer token. A success is any 2xx whose body is JSON; a
# failure is told by the reason of the cloud's error answer and by nothing
# else, and the cloud's message is never kept. A call is made once and never
# retried; calls of one client are made one at a time, because they share one
# token cache.
#
# No written form, error or log line of this module holds an access token, a
# private key, an assertion or the boot payload of an instance.
# =============================================================================

from std.memory import ArcPointer

from async_rt.ops.waker_sink import NoopSink
from gcp_core import gcp_status_error
from http_client import (
    BytesBody,
    EmptyBody,
    HeaderMap,
    HttpClient,
    TlsTrust,
    Url,
    build_request_with_body,
)
from http_core.codec.types import HttpMethod
from json import JsonValue, parse_json_bytes
from sync import SpinMutex

from .credential import Credentials, TokenSource, TokenTime, token_failure, token_source
from .error import ApiError
from .http_error import classify
from .http_json import unreadable
from .transport import Conn, Rt, bundled_trust, client_config, connector

# The host of the Compute Engine API.
comptime _COMPUTE_HOST = "compute.googleapis.com"
# The host of the Cloud Billing Catalog API.
comptime _BILLING_HOST = "cloudbilling.googleapis.com"


struct SetupError(Copyable, Movable, Equatable, Writable):
    """Why a client cannot be built: the TLS roots or the transport of the
    token calls cannot be set up. Written as the sentence of the cause."""

    # What went wrong, in komira's words.
    var text: String

    def __init__(out self, var text: String):
        self.text = text^

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the cause."""
        writer.write("cannot set up the client: ", self.text)


struct Endpoints(Copyable, Movable):
    """Where the two APIs are: the cloud's public hosts over `https`, or one
    host and port over plain http (a loopback address, for a test)."""

    # The host of the Compute Engine API.
    var compute_host: String
    # The host of the Cloud Billing Catalog API.
    var billing_host: String
    # The port, or 0 for the scheme's own.
    var port: UInt16
    # Whether the requests are plain http.
    var plaintext: Bool

    def __init__(out self, var compute_host: String, var billing_host: String, port: UInt16, plaintext: Bool):
        self.compute_host = compute_host^
        self.billing_host = billing_host^
        self.port = port
        self.plaintext = plaintext

    @staticmethod
    def google() -> Self:
        """The cloud's public endpoints."""
        return Self(String(_COMPUTE_HOST), String(_BILLING_HOST), UInt16(0), False)

    @staticmethod
    def at(host: String, port: UInt16) -> Self:
        """Both APIs at `host` and `port` over plain http."""
        return Self(host, host, port, True)


def _hex_digit(n: Int) -> String:
    return chr(n + 48) if n < 10 else chr(n + 55)


def pct_encode(text: String) -> String:
    """`text` percent-encoded: letters, digits, `-`, `.`, `_` and `~` stay,
    every other byte is `%` and two upper-case hex digits."""
    var out = String()
    for b in text.as_bytes():
        var keep = (
            (b >= 0x30 and b <= 0x39)
            or (b >= 0x41 and b <= 0x5A)
            or (b >= 0x61 and b <= 0x7A)
            or b == 0x2D
            or b == 0x2E
            or b == 0x5F
            or b == 0x7E
        )
        if keep:
            out += chr(Int(b))
        else:
            out += String("%", _hex_digit(Int(b >> 4)), _hex_digit(Int(b & 0xF)))
    return out^


struct _Inner(Movable):
    """What the copies of one client share: the lock that serialises its calls
    and what the calls use."""

    var mutex: SpinMutex
    var endpoints: Endpoints
    var limit_ms: Int
    var trust: Optional[TlsTrust]
    var tokens: TokenSource

    def __init__(
        out self, var endpoints: Endpoints, limit_ms: Int, var trust: Optional[TlsTrust], var tokens: TokenSource
    ):
        self.mutex = SpinMutex()
        self.endpoints = endpoints^
        self.limit_ms = limit_ms
        self.trust = trust^
        self.tokens = tokens^


struct _Outcome(Movable):
    """What one exchange gave: the JSON of the answer or the error."""

    var error: Optional[ApiError]
    var json: Optional[JsonValue]

    def __init__(out self):
        self.error = Optional[ApiError]()
        self.json = Optional[JsonValue]()


def _exchange(mut inner: _Inner, billing: Bool, method: String, path: String, query: String, body: Optional[String]) -> _Outcome:
    """One request on a fresh client, under the lock of `inner`: the token,
    the request, the answer read."""
    var outcome = _Outcome()
    var token: String
    try:
        # The token's call runs on a runtime of its own; the request below has another.
        var token_rt = Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref token_reactor = token_rt.reactor()
        token = inner.tokens.access_token[Rt](token_reactor)
    except e:
        outcome.error = Optional[ApiError](token_failure(String(e)))
        return outcome^
    var status = 0
    var answer = List[UInt8]()
    try:
        var host = inner.endpoints.compute_host.copy()
        if billing:
            host = inner.endpoints.billing_host.copy()
        var url: Url
        if inner.endpoints.plaintext:
            url = Url.http(host.copy(), inner.endpoints.port, path.copy())
        else:
            url = Url.https(host.copy(), inner.endpoints.port, path.copy())
        url.query = query.copy()
        var headers = HeaderMap()
        headers.append(String("authorization"), String("Bearer ", token))
        headers.append(String("accept"), String("application/json"))
        var client = HttpClient[Conn](
            client_config(inner.limit_ms), connector(not inner.endpoints.plaintext, inner.trust)
        )
        var rt = Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        if body:
            headers.append(String("content-type"), String("application/json"))
            var request = build_request_with_body[BytesBody](
                HttpMethod.post(), url^, headers^, BytesBody.from_str(body.value())
            )
            var response = client.send_buffered[Rt, BytesBody](request^, reactor)
            status = Int(response.status)
            answer = response.body.take_bytes()
        elif method == "DELETE":
            var request = build_request_with_body[BytesBody](
                HttpMethod.delete(), url^, headers^, BytesBody.from_bytes(List[UInt8]())
            )
            var response = client.send_buffered[Rt, BytesBody](request^, reactor)
            status = Int(response.status)
            answer = response.body.take_bytes()
        else:
            var request = build_request_with_body[EmptyBody](HttpMethod.get(), url^, headers^, EmptyBody.new())
            var response = client.send_buffered[Rt, EmptyBody](request^, reactor)
            status = Int(response.status)
            answer = response.body.take_bytes()
    except e:
        outcome.error = Optional[ApiError](classify(String(e)))
        return outcome^
    if status >= 200 and status < 300:
        try:
            outcome.json = Optional[JsonValue](parse_json_bytes(answer))
        except:
            outcome.error = Optional[ApiError](unreadable("the answer is not JSON"))
        return outcome^
    outcome.error = Optional[ApiError](classify(String(gcp_status_error(method, String("Request"), status, answer))))
    return outcome^


struct Cloud(Copyable, Movable):
    """The two APIs of the cloud as one client: a request to either, with the
    credential's token, whose answer is JSON. A copy is the same client."""

    var _inner: ArcPointer[_Inner]

    def __init__(out self, var inner: _Inner):
        self._inner = ArcPointer[_Inner](inner^)

    @staticmethod
    def new(
        credentials: Credentials, var endpoints: Endpoints, limit_ms: Int, time: TokenTime
    ) raises SetupError -> Self:
        """A client calling `endpoints` with `credentials`, each call bound by
        `limit_ms` milliseconds, reading the clock of `time`.

        Raises `SetupError` when the TLS roots or the token transport cannot
        be set up."""
        try:
            var trust = Optional[TlsTrust]()
            if not endpoints.plaintext or credentials.token_is_https():
                trust = Optional[TlsTrust](bundled_trust())
            var tokens = token_source(credentials, limit_ms, time, trust)
            return Self(_Inner(endpoints^, limit_ms, trust^, tokens^))
        except e:
            raise SetupError(String(e))

    def send(
        self, method: String, billing: Bool, path: String, query: String, body: Optional[String]
    ) raises ApiError -> JsonValue:
        """One request of `method` to `path` of the Cloud Billing API (or of
        Compute Engine) with `query` (already percent-encoded) and `body` as
        JSON: the JSON of the answer when it is a success.

        Raises the error the failure is: `NoCredential` or `Timeout` for a
        token that cannot be had, `Timeout` or `Transport` for a call that did
        not get an answer, the error of an error answer, `Unreadable` for a
        success that is not JSON."""
        ref inner = self._inner[]
        inner.mutex.lock()
        var outcome = _exchange(inner, billing, method, path, query, body)
        inner.mutex.unlock()
        if outcome.error:
            raise outcome.error.take()
        return outcome.json.take()

    def get_compute(self, path: String, query: String) raises ApiError -> JsonValue:
        """A GET of `path` of the Compute Engine API."""
        return self.send(String("GET"), False, path, query, Optional[String]())

    def get_billing(self, path: String, query: String) raises ApiError -> JsonValue:
        """A GET of `path` of the Cloud Billing Catalog API."""
        return self.send(String("GET"), True, path, query, Optional[String]())
