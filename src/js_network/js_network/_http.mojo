# =============================================================================
# _http.mojo: the one HTTP call the Tailscale API makes: a GET, a POST or a
# DELETE of one URL, over komira's `http_client`.
#
# The port of the client of crates/js-lease-server/src/network/tailscale_api.rs
# (ureq and rustls in Rust). Each call makes a fresh client, so no idle
# connection is held; no proxy is read; no redirect is followed (the buffered
# send runs no redirect layer), so the credentials go to the one host named; an
# HTTP error status is an answer, not a failure; an https URL trusts komira's
# bundled public roots and nothing else. `limit_ns` is komira's deadline for the
# whole call, and `max_body` is komira's cap on the bytes of the answer (a body
# of exactly `max_body` bytes is read, one byte more fails the call).
#
# A failure is a `Transport` with one fixed sentence per stage: komira's own
# words may name the host or the URL.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client import (
    BytesBody,
    ClientRequest,
    ClientTlsConnector,
    HeaderMap,
    HttpClient,
    HttpClientConfig,
    RequestBody,
    SchemeConnector,
    TlsTrust,
    Url,
    build_delete_request,
    build_get_request,
    build_request_with_body,
)
from http_core.codec.types import HTTP_METHOD_POST, HttpMethod
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

from .mode import ApiFailure

comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Conn = SchemeConnector[KernelTcpConnector, _Tls]
comptime _Rt = BlockingRuntime[NoopSink]

comptime GET = 0
"""A GET with no body."""
comptime POST = 1
"""A POST of a body."""
comptime DELETE = 2
"""A DELETE with no body."""


struct Answer(Movable):
    """What a server answered: the status and every byte of the body."""

    var status: Int
    """The HTTP status."""
    var body: List[UInt8]
    """The body."""

    def __init__(out self, status: Int, var body: List[UInt8]):
        """An answer of `status` with `body`."""
        self.status = status
        self.body = body^


def _connector(https: Bool) raises -> _Conn:
    """The kernel's TCP dial, plain or under TLS with the bundled roots."""
    if not https:
        return _Conn(plain=KernelTcpConnector.new())
    tls_init()
    var trust = TlsTrust.bundled()
    return _Conn(tls=_Tls(KernelTcpConnector.new(), trust^, None, False))


def _exchange[B: RequestBody](mut client: HttpClient[_Conn], var request: ClientRequest[B]) raises -> Answer:
    """Sends `request` and reads the answer whole."""
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var response = client.send_buffered[_Rt, B](request^, reactor)
    var status = Int(response.status)
    return Answer(status, response.body.take_bytes())


def call(
    verb: Int,
    url: String,
    https: Bool,
    limit_ns: UInt64,
    names: List[String],
    values: List[String],
    body: List[UInt8],
    max_body: Int,
) raises ApiFailure -> Answer:
    """One HTTP call: `verb` (`GET`, `POST` of `body`, or `DELETE`) to `url`
    with the headers `names[i]: values[i]`. `https` says whether `url` is an
    https URL. `limit_ns` bounds the call and an answer body over `max_body`
    bytes fails it. Any HTTP status is an answer.

    Raises a `Transport` failure for a URL that cannot be dialled, a dial, TLS
    or read that failed, or a body over the bound; its words never repeat the
    URL or a header."""
    var stage = String("the URL cannot be dialled")
    try:
        var parsed = Url.parse(url)
        var map = HeaderMap()
        for i in range(len(names)):
            map.append(names[i].copy(), values[i].copy())
        var config = HttpClientConfig.defaults()
        config.max_response_body_bytes = max_body
        var micros = Int(limit_ns // 1000)
        if micros < 1:
            micros = 1
        config.request_timeout_us = micros
        stage = String("the HTTP client could not be set up")
        var client = HttpClient[_Conn](config, _connector(https))
        stage = String("the HTTP call failed")
        if verb == POST:
            var request = build_request_with_body[BytesBody](
                HttpMethod(code=HTTP_METHOD_POST),
                parsed^,
                map^,
                BytesBody.from_bytes(body.copy()),
            )
            return _exchange(client, request^)
        if verb == DELETE:
            return _exchange(client, build_delete_request(parsed^, map^))
        return _exchange(client, build_get_request(parsed^, map^))
    except _:
        raise ApiFailure.Transport(stage)
