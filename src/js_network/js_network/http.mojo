# =============================================================================
# http.mojo: the transport of the Tailscale client: one blocking request per
# call, under a time limit, and the class of a status.
#
# The port of the `ureq` agent of `tailscale_api.rs` of `crates/js-lease-server/
# src/network`. Each call builds a fresh `HttpClient`, so no connection stays
# idle between calls; it reads no proxy setting (the package reads no
# environment variable), follows no redirect (a 3xx is an answer), reads at
# most `ANSWER_LIMIT` bytes of an answer, and is bound by the limit it was built
# with. `https` trusts komira's bundled public roots only, and `http` is for a
# loopback server (`parse_base` decides which hosts). The status is data: only a
# failure below HTTP raises, as a plain `Error` whose text the caller cuts.
#
# What differs from the Rust crate: a body that is not valid UTF-8 is read with
# the bad bytes replaced; the limit bounds the wait for the answer's head, as
# komira's client bounds it, and the body is read to its end after that.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client import (
    BufferedResponseBody,
    BytesBody,
    ClientResponse,
    ClientTlsConnector,
    EmptyBody,
    HeaderMap,
    HttpClient,
    HttpClientConfig,
    OUTBOUND_CEILING_NONE,
    SchemeConnector,
    TlsTrust,
    Url,
    build_request_with_body,
    outbound_budget_us,
)
from http_core.codec.types import HttpMethod
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

from .error import ApiFailure

# The most bytes of an answer that are read.
comptime ANSWER_LIMIT: Int = 8 * 1024 * 1024

comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Conn = SchemeConnector[KernelTcpConnector, _Tls]
comptime _Rt = BlockingRuntime[NoopSink]


struct Answer(Movable):
    """The status and the body of an answer."""

    # The HTTP status.
    var status: Int
    # The body, as text.
    var body: String

    def __init__(out self, status: Int, var body: String):
        self.status = status
        self.body = body^


def classify(status: Int) -> Optional[ApiFailure]:
    """The failure a status is: none for a 2xx, `rejected` for 400 to 499,
    `unavailable` for 500 to 599, and `unexpected` for any other."""
    if status >= 200 and status <= 299:
        return None
    if status >= 400 and status <= 499:
        return ApiFailure.rejected(status)
    if status >= 500 and status <= 599:
        return ApiFailure.unavailable(status)
    return ApiFailure.unexpected(status)


struct Exchange(Copyable, Movable):
    """The requests to one base address: `https` or plain `http`, each bound
    by `limit_ms` milliseconds."""

    var _https: Bool
    var _base: String
    var _limit_ms: Int

    def __init__(out self, https: Bool, var base: String, limit_ms: Int):
        """The exchange with `base` (`scheme://host[:port]`, no slash after
        it); `https` says whether it speaks TLS."""
        self._https = https
        self._base = base^
        self._limit_ms = limit_ms

    def limit_ms(self) -> Int:
        """The most one request may take, in milliseconds."""
        return self._limit_ms

    def send(
        self,
        method: HttpMethod,
        path: String,
        bearer: Optional[String],
        content_type: Optional[String],
        body: Optional[String],
    ) raises -> Answer:
        """One request: `method` of `path` (with a leading slash) on a fresh
        client, with the `authorization` header `bearer` when given, the
        `content-type` `content_type` when given, and `body` when given. Raises
        for a failure below HTTP: the connection, a timeout, an answer cut
        short or over the limit."""
        var conn = _Conn(plain=KernelTcpConnector.new())
        if self._https:
            tls_init()
            conn = _Conn(tls=_Tls(KernelTcpConnector.new(), TlsTrust.bundled(), None, False))
        var config = HttpClientConfig.defaults()
        config.max_response_body_bytes = ANSWER_LIMIT
        config.request_timeout_us = outbound_budget_us(self._limit_ms * 1000, OUTBOUND_CEILING_NONE)
        var client = HttpClient[_Conn](config, conn^)
        var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var url = Url.parse(self._base + path)
        var headers = HeaderMap()
        headers.append(String("accept"), String("application/json"))
        if bearer:
            headers.append(String("authorization"), bearer.value())
        if content_type:
            headers.append(String("content-type"), content_type.value())
        if body:
            var request = build_request_with_body[BytesBody](
                method, url^, headers^, BytesBody.from_str(body.value())
            )
            return _answer(client.send_buffered[_Rt, BytesBody](request^, reactor))
        var request = build_request_with_body[EmptyBody](method, url^, headers^, EmptyBody.new())
        return _answer(client.send_buffered[_Rt, EmptyBody](request^, reactor))


def _answer(var response: ClientResponse[BufferedResponseBody]) -> Answer:
    var bytes = response.body.take_bytes()
    return Answer(Int(response.status), String(from_utf8_lossy=Span(bytes)))
