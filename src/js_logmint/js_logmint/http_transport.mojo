# =============================================================================
# http_transport.mojo: the production `StsTransport`: one HTTP call on komira's `http_client` per request.
#
# The port of `UreqTransport` of crates/js-logstore/src/ureq_transport.rs, in the shape of js_alert's `http_call`. Each
# call makes a fresh client, so no idle connection is held; no proxy is read; no redirect is followed (`send_buffered` runs
# no redirect layer); an HTTP error status is an answer, not a failure; an https URL trusts komira's bundled public roots
# and nothing else. What bounds a call: `limit_ns` is komira's request deadline (the dial, the write, the wait for the head
# of the answer and the read of its body), and `MAX_RESPONSE_BYTES` is komira's cap on the bytes of the answer, which fails
# the call when the body is longer.
#
# A failure is a `TransportError` of its kind only: komira's own text may name the host or the URL, which the error never
# repeats. `transport_failure` reads the kind out of komira's text.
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
    build_request_with_body,
)
from http_core.codec.types import HTTP_METHOD_POST, HttpMethod
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

from .error import TransportError
from .sts import StsAnswer, StsRequest, StsTransport

comptime MAX_RESPONSE_BYTES: Int = 2 * 1024 * 1024
"""The most bytes of an answer's body the transport reads: an STS answer is far under it. A longer body is
`TransportError.TooLarge`; one of exactly this many is read whole."""

comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Conn = SchemeConnector[KernelTcpConnector, _Tls]
comptime _Rt = BlockingRuntime[NoopSink]


def transport_failure(text: String) -> TransportError:
    """The kind of failure komira's `http_client` text `text` names: a timeout of the dial or of the call, a body over the
    bound, a connection that could not be made or broke (named by its kind), or `TransportError.Exchange` for any other.
    The text itself is not kept."""
    if "TIMEOUT" in text:
        return TransportError.Timeout
    if "BODY_TOO_LARGE" in text:
        return TransportError.TooLarge
    if "connect failed" in text or "CONNECT_FAILED" in text:
        return TransportError.io("ConnectFailed")
    if "IO_ERROR" in text:
        return TransportError.io("IoError")
    if "EOF_MID_RESPONSE" in text:
        return TransportError.io("UnexpectedEof")
    if "RETRYABLE_TRANSPORT" in text:
        return TransportError.io("ConnectionReset")
    return TransportError.Exchange


def _connector(https: Bool) raises -> _Conn:
    """The kernel's TCP dial, plain or under TLS with the bundled roots."""
    if not https:
        return _Conn(plain=KernelTcpConnector.new())
    tls_init()
    var trust = TlsTrust.bundled()
    return _Conn(tls=_Tls(KernelTcpConnector.new(), trust^, None, False))


def _exchange[B: RequestBody](mut client: HttpClient[_Conn], var request: ClientRequest[B]) raises -> StsAnswer:
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var response = client.send_buffered[_Rt, B](request^, reactor)
    var status = Int(response.status)
    return StsAnswer(status, response.body.take_bytes())


struct HttpStsTransport(StsTransport, Movable):
    """The transport over komira's `http_client`: one POST per call, a fresh client each time, bounded by the limit it is
    made with."""

    var _limit_ns: UInt64

    def __init__(out self, limit_ns: UInt64):
        """A transport whose every exchange is answered or fails within `limit_ns` nanoseconds."""
        self._limit_ns = limit_ns

    def send(mut self, request: StsRequest) raises TransportError -> StsAnswer:
        """Posts `request.body` to `request.url` with the request's headers, and returns the status and the body whatever
        the status is. Raises `TransportError.Request` for a method other than `POST` or a URL komira cannot dial, and
        otherwise the kind of the failure (`transport_failure`)."""
        if request.method != "POST":
            raise TransportError.Request
        var parsed_ok = False
        try:
            var parsed = Url.parse(request.url)
            var map = HeaderMap()
            for ref header in request.headers:
                map.append(header.name.copy(), header.value.copy())
            var config = HttpClientConfig.defaults()
            config.max_response_body_bytes = MAX_RESPONSE_BYTES
            var micros = Int(self._limit_ns // 1000)
            if micros < 1:
                micros = 1
            config.request_timeout_us = micros
            parsed_ok = True
            var client = HttpClient[_Conn](config, _connector(request.url.startswith("https://")))
            var call = build_request_with_body[BytesBody](
                HttpMethod(code=HTTP_METHOD_POST),
                parsed^,
                map^,
                BytesBody.from_bytes(List[UInt8](request.body.as_bytes())),
            )
            return _exchange(client, call^)
        except e:
            if not parsed_ok:
                raise TransportError.Request
            raise transport_failure(String(e))
