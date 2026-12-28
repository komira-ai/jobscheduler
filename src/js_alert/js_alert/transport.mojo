# =============================================================================
# transport.mojo: the one HTTP call the webhook sink and the watcher's status
# read share.
#
# The port of `agent` of crates/js-alert/src/http.rs, over komira's
# `http_client` (the Rust agent is ureq and rustls). Each call makes a fresh
# client, so no idle connection is held; no proxy is read; no redirect is
# followed (`send_buffered` runs no redirect layer); an HTTP error status is an
# answer, not a failure; an https URL trusts komira's bundled public roots and
# nothing else. What bounds a call: `limit_ns` is komira's request deadline
# (the dial, the write, the wait for the head of the answer and the read of
# its body: komira stamps the same absolute deadline on the body, so a receiver
# that sends the head and then withholds the body fails the call at `limit_ns`),
# and `max_body` is komira's cap on the bytes of the answer, which fails the call when the
# body is longer.
#
# A failure is a `TransportError` with a fixed sentence per stage: komira's own
# text may name the host or the URL, which a webhook URL, often a secret, must
# never reach an error.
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
    build_get_request,
    build_request_with_body,
)
from http_core.codec.types import HTTP_METHOD_POST, HttpMethod
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Conn = SchemeConnector[KernelTcpConnector, _Tls]
comptime _Rt = BlockingRuntime[NoopSink]


struct Header(Copyable, Movable):
    """One header of a request, or of a request a `Receiver` saw."""

    var name: String
    """The name, in the case it was given."""
    var value: String
    """The value."""

    def __init__(out self, name: String, value: String):
        """A header `name: value`."""
        self.name = name.copy()
        self.value = value.copy()


struct HttpAnswer(Movable):
    """What a server answered: the status and every byte of the body."""

    var status: Int
    """The HTTP status."""
    var body: List[UInt8]
    """The body."""

    def __init__(out self, status: Int, var body: List[UInt8]):
        """An answer of `status` with `body`."""
        self.status = status
        self.body = body^

    def text(self) -> String:
        """The body as UTF-8 text (a byte that is not UTF-8 reads as the
        replacement character)."""
        return String(from_utf8_lossy=Span(self.body))


struct TransportError(Copyable, Equatable, Movable, Writable):
    """Why a call made no answer. It writes its message, which holds no URL
    and no header."""

    var message: String
    """The words of the failure."""

    def __init__(out self, message: String):
        """An error that reads as `message`."""
        self.message = message.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether the messages are equal."""
        return self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        """Whether the messages differ."""
        return self.message != other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _connector(https: Bool) raises -> _Conn:
    """The kernel's TCP dial, plain or under TLS with the bundled roots."""
    if not https:
        return _Conn(plain=KernelTcpConnector.new())
    tls_init()
    var trust = TlsTrust.bundled()
    return _Conn(tls=_Tls(KernelTcpConnector.new(), trust^, None, False))


def _exchange[
    B: RequestBody
](mut client: HttpClient[_Conn], var request: ClientRequest[B]) raises -> HttpAnswer:
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var response = client.send_buffered[_Rt, B](request^, reactor)
    var status = Int(response.status)
    return HttpAnswer(status, response.body.take_bytes())


def _status_exchange[
    B: RequestBody
](mut client: HttpClient[_Conn], var request: ClientRequest[B]) raises -> Int:
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var response = client.send[_Rt, B](request^, reactor)
    return Int(response.status)


def http_status(
    url: String,
    https: Bool,
    limit_ns: UInt64,
    headers: List[Header],
    body: Optional[List[UInt8]],
) raises TransportError -> Int:
    """Like `http_call`, but returns the HTTP status alone: the body of the
    answer is never read, so a body of any size neither fails the call nor is
    held in memory (as Rust's `response.status()`).

    Raises a `TransportError` as `http_call` does, bar the body bound."""
    var stage = String("the URL cannot be dialled")
    try:
        var parsed = Url.parse(url)
        var map = HeaderMap()
        for ref header in headers:
            map.append(header.name.copy(), header.value.copy())
        var config = HttpClientConfig.defaults()
        var micros = Int(limit_ns // 1000)
        if micros < 1:
            micros = 1
        config.request_timeout_us = micros
        stage = String("the HTTP client could not be set up")
        var client = HttpClient[_Conn](config, _connector(https))
        stage = String("the HTTP call failed")
        if body:
            var request = build_request_with_body[BytesBody](
                HttpMethod(code=HTTP_METHOD_POST),
                parsed^,
                map^,
                BytesBody.from_bytes(body.value().copy()),
            )
            return _status_exchange(client, request^)
        return _status_exchange(client, build_get_request(parsed^, map^))
    except _:
        raise TransportError(stage)


def http_call(
    url: String,
    https: Bool,
    limit_ns: UInt64,
    headers: List[Header],
    body: Optional[List[UInt8]],
    max_body: Int,
) raises TransportError -> HttpAnswer:
    """One HTTP call: a GET when `body` is empty (`None`), a POST of its bytes
    otherwise, with `headers`. `https` is what `check` said of `url`. `limit_ns`
    bounds the call; an answer body over `max_body` bytes fails it (one of
    exactly `max_body` is read whole). Any HTTP status is an answer.

    Raises a `TransportError` for a URL that cannot be dialled, a dial, TLS or
    read that failed, or a body over the bound; its words never repeat the URL
    or a header."""
    var stage = String("the URL cannot be dialled")
    try:
        var parsed = Url.parse(url)
        var map = HeaderMap()
        for ref header in headers:
            map.append(header.name.copy(), header.value.copy())
        var config = HttpClientConfig.defaults()
        config.max_response_body_bytes = max_body
        var micros = Int(limit_ns // 1000)
        if micros < 1:
            micros = 1
        config.request_timeout_us = micros
        stage = String("the HTTP client could not be set up")
        var client = HttpClient[_Conn](config, _connector(https))
        stage = String("the HTTP call failed")
        if body:
            var request = build_request_with_body[BytesBody](
                HttpMethod(code=HTTP_METHOD_POST),
                parsed^,
                map^,
                BytesBody.from_bytes(body.value().copy()),
            )
            return _exchange(client, request^)
        return _exchange(client, build_get_request(parsed^, map^))
    except _:
        raise TransportError(stage)
