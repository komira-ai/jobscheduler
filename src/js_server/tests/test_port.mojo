# =============================================================================
# test_port.mojo: the job port on loopback, over raw sockets (js_server.port).
#
# The port of the cases of crates/js-lease-server/src/listener.rs (its tests
# and the notes of its module), listener_answer_tests.rs and job_api/
# wiring_tests.rs that concern the job port: a connection holds a slot and no
# slot means no accept, the answer to the max_requests-th request closes the
# connection, a client that sends no head is let go, serve returns after the
# cut connections are dropped, a refusal reaches a client that half-closed,
# and the bearer check is one for every request, with the 401 and its empty
# body. The server is stepped on this thread, a bounded number of times, and
# the client is a non-blocking socket of async_rt on the same thread, as
# komira's own tests of the connection limits drive its server: no test
# sleeps, and every time limit is crossed by moving a `ManualClock`.
#
# The behaviour each test holds:
#   * the limits of the server map onto komira's connection limits, field by
#     field, in nanoseconds, a limit of 0 ms as 1 ns and one too long to
#     count as the largest;
#   * a request that presents a client's token reaches the dispatcher with
#     that client in its context and holds a place of the server's drain
#     while it runs; the answer is the dispatcher's;
#   * no token, a token that is not a client's and a header that is not
#     `Bearer <token>` are answered 401 with an empty body and the dispatcher
#     is never reached;
#   * the refusal reaches a client that sent its body and shut its sending
#     side;
#   * an HTTP/2 preface is served as HTTP/2 (the server answers with its
#     SETTINGS frame, no HTTP/1.1 answer) and reaches no HTTP dispatcher
#     (this replaces the case that held it refused, h2 being off before the
#     gRPC binding; the wire cases of gRPC are in test_port_wire.mojo);
#   * with one slot a second connection is not accepted until the first ends;
#   * a connection that sends no head is dropped once the header timeout has
#     passed;
#   * the answer to the Nth request says `Connection: close` and the next is
#     not answered;
#   * a drain closes an idle connection, answers the request that was
#     in flight before it began and closes, refuses new requests of the
#     server's drain, and with a drain timeout out cuts the connection that
#     still holds a half-sent request, returning only when no connection is
#     left, and counting the one it cut;
#   * `Counted` holds a place on the chain-less path too, and `CountedGrpc`
#     holds one for a gRPC call (unary or streaming) and gives `G`'s clock and
#     kinds.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.socket_io import try_io_connect, try_io_read, try_io_write
from async_rt.reactor.socket_setup import (
    close_fd,
    inet_loopback_be,
    shutdown_write,
    sockaddr_in_bytes,
    socket_tcp_nonblocking,
)
from async_rt.runtime.blocking_runtime import BlockingRuntime
from atomic_alias import AtomicI64
from clock import Clock, ManualClock
from http_core.codec.types import HttpRequest, HttpResponse
from http_core.transport.grpc_emit import (
    GRPC_KIND_UNARY,
    GrpcDispatch,
    GrpcResponse,
    GrpcStreamDispatch,
    GrpcStreamResponse,
)
from http_core.transport.grpc_metadata import GrpcMetadata
from http_server.dispatch import CtxRequestDispatcher
from http_server.middleware import RequestContext
from http_server.server import HttpServerConfig

from async_rt.reactor.reactor import Reactor
from async_rt.runtime.runtime_trait import Runtime

from js_config.config import Limits
from js_job_service.bearer import caller_of
from js_job_service.testing import TOKEN_CI, TOKEN_OPS, clients
from js_server.drain import Drain
from js_server.port import Counted, CountedGrpc, JobPort, connection_limits

comptime _Rt = BlockingRuntime[NoopSink]
comptime _POLL_US = Int32(2_000)
comptime _STEPS = 400
comptime _MS = UInt64(1_000_000)


# =============================================================================
# The dispatcher the port serves, and what it saw.
# =============================================================================


struct _Seen(Movable):
    """What the dispatcher saw, in cells the test reads."""

    var calls: AtomicI64
    var running: AtomicI64
    var ci: AtomicI64

    def __init__(out self):
        self.calls = AtomicI64(Int64(0))
        self.running = AtomicI64(Int64(0))
        self.ci = AtomicI64(Int64(0))


struct _Probe(CtxRequestDispatcher):
    """Answers `probe`, and notes how many places of the drain were held
    while it ran and whether the caller was the client `ci`."""

    var seen: ArcPointer[_Seen]
    var requests: Drain

    def __init__(out self, seen: ArcPointer[_Seen], requests: Drain):
        self.seen = seen.copy()
        self.requests = requests.copy()

    def dispatch[
        RT: Runtime
    ](
        mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest
    ) raises -> HttpResponse:
        _ = self.seen[].calls.fetch_add(Int64(1))
        self.seen[].running.store(Int64(self.requests.running()))
        return HttpResponse.ok(String("probe"))

    def dispatch_with_ctx[
        RT: Runtime
    ](
        mut self,
        mut reactor: Reactor[RT.Sink],
        mut req: HttpRequest,
        ctx: RequestContext,
    ) raises -> HttpResponse:
        _ = self.seen[].calls.fetch_add(Int64(1))
        self.seen[].running.store(Int64(self.requests.running()))
        var who = caller_of(ctx)
        if who and who.value().name == "ci":
            self.seen[].ci.store(Int64(1))
        return HttpResponse.ok(String("probe"))


struct _GrpcProbe(GrpcDispatch, GrpcStreamDispatch):
    """Answers OK with an empty body, and notes how many places of the drain
    were held while it ran; its clock reads 42."""

    var seen: ArcPointer[_Seen]
    var requests: Drain

    def __init__(out self, seen: ArcPointer[_Seen], requests: Drain):
        self.seen = seen.copy()
        self.requests = requests.copy()

    def dispatch_grpc(
        mut self,
        path: String,
        content_type: String,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcResponse:
        _ = self.seen[].calls.fetch_add(Int64(1))
        self.seen[].running.store(Int64(self.requests.running()))
        return GrpcResponse(
            List[UInt8](), UInt16(200), UInt8(0), String(), String("application/grpc"), True
        )

    def grpc_now_ns(self) -> UInt64:
        return UInt64(42)

    def dispatch_grpc_stream(
        mut self,
        path: String,
        content_type: String,
        kind: UInt8,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcStreamResponse:
        _ = self.seen[].calls.fetch_add(Int64(1))
        self.seen[].running.store(Int64(self.requests.running()))
        return GrpcStreamResponse.unimplemented()

    def grpc_stream_kind(self, path: String) -> UInt8:
        if path == "/s":
            return UInt8(1)
        return GRPC_KIND_UNARY


# =============================================================================
# One port, and the clients of one thread.
# =============================================================================


struct _Link(Movable):
    var port: JobPort[_Probe, _GrpcProbe, ManualClock]
    var clock: ManualClock
    var seen: ArcPointer[_Seen]
    var requests: Drain

    def __init__(out self, limits: Limits) raises:
        var clock = ManualClock()
        var seen = ArcPointer[_Seen](_Seen())
        var requests = Drain()
        self.port = JobPort[_Probe, _GrpcProbe, ManualClock](
            limits,
            HttpServerConfig.default_ephemeral(),
            clients(),
            _Probe(seen.copy(), requests),
            _GrpcProbe(seen.copy(), requests),
            clock.copy(),
            requests,
        )
        self.clock = clock^
        self.seen = seen^
        self.requests = requests^

    def accept(mut self, connections: Int) raises:
        """Steps until the port holds `connections` connections."""
        for _ in range(_STEPS):
            _ = self.port.step(_POLL_US)
            if self.port.connections() == connections:
                return
        raise Error("the port did not reach its connections")


struct _Client(Movable):
    """A non-blocking loopback client of the port."""

    var fd: Int32
    var got: List[UInt8]
    var eof: Bool

    def __init__(out self, port: UInt16) raises:
        self.fd = socket_tcp_nonblocking()
        self.got = List[UInt8]()
        self.eof = False
        var addr = sockaddr_in_bytes(inet_loopback_be(), port)
        var r = try_io_connect(self.fd, Span[UInt8](addr))
        if not (r.is_ready() or r.is_in_progress()):
            close_fd(self.fd)
            self.fd = Int32(-1)
            raise Error("connect() failed")

    def __deinit__(deinit self):
        if self.fd >= 0:
            close_fd(self.fd)

    def close(mut self):
        """Closes the client's end."""
        if self.fd >= 0:
            close_fd(self.fd)
            self.fd = Int32(-1)

    def send(mut self, text: String) raises:
        var bytes = List[UInt8](text.as_bytes())
        var r = try_io_write(self.fd, Span(bytes))
        if not r.is_ready() or Int(r.value()) != len(bytes):
            raise Error("the client could not send its bytes")

    def half_close(mut self) raises:
        """Ends what the client sends."""
        shutdown_write(self.fd)

    def pull(mut self):
        """Reads what has arrived; notes the end of the stream."""
        if self.fd < 0:
            return
        var buf = List[UInt8](length=65536, fill=UInt8(0))
        while True:
            var r = try_io_read(self.fd, Span(buf))
            if r.is_would_block():
                return
            if not r.is_ready() or Int(r.value()) == 0:
                self.eof = True
                return
            for i in range(Int(r.value())):
                self.got.append(buf[i])

    def text(self) -> String:
        var out = String()
        for i in range(len(self.got)):
            out += chr(Int(self.got[i]))
        return out^

    def answers(self) -> Int:
        """How many answers have arrived."""
        var text = self.text()
        var n = 0
        var at = text.find("HTTP/1.1 ").or_else(-1)
        while at >= 0:
            n += 1
            at = text.find("HTTP/1.1 ", at + 1).or_else(-1)
        return n


def _request(token: String, path: String = "/v1/jobs/j1") -> String:
    return (
        "GET " + path + " HTTP/1.1\r\nHost: t\r\nAuthorization: Bearer " + token + "\r\n\r\n"
    )


def _serve(mut link: _Link, mut client: _Client, answers: Int) raises:
    """Steps the port until `client` has `answers` answers or its stream ends."""
    for _ in range(_STEPS):
        _ = link.port.step(_POLL_US)
        client.pull()
        if client.answers() >= answers or client.eof:
            return
    raise Error("the port did not answer")


def _still(mut link: _Link, mut client: _Client) raises:
    """Steps the port a fixed number of times, for what must not happen."""
    for _ in range(40):
        _ = link.port.step(_POLL_US)
        client.pull()


def _body(text: String) -> String:
    var at = text.find("\r\n\r\n").or_else(-1)
    if at < 0:
        return String()
    return String(text[byte = at + 4 :])


# =============================================================================
# The limits
# =============================================================================


def test_the_limits_of_the_server_map_onto_the_connection_limits() raises:
    var limits = Limits.default()
    limits.max_connections = 7
    limits.handshake_timeout_ms = 11
    limits.header_timeout_ms = 12
    limits.read_timeout_ms = 13
    limits.write_timeout_ms = 14
    limits.max_requests = 15
    limits.drain_timeout_ms = 16
    var mapped = connection_limits(limits)
    assert_equal(mapped.max_connections, 7)
    assert_equal(mapped.handshake_timeout_ns, UInt64(11) * _MS)
    assert_equal(mapped.header_timeout_ns, UInt64(12) * _MS)
    assert_equal(mapped.read_timeout_ns, UInt64(13) * _MS)
    assert_equal(mapped.write_timeout_ns, UInt64(14) * _MS)
    assert_equal(mapped.max_requests, 15)
    assert_equal(mapped.drain_timeout_ns, UInt64(16) * _MS)


def test_a_limit_of_nothing_is_the_least_time_and_a_huge_one_is_the_most() raises:
    var limits = Limits.default()
    limits.header_timeout_ms = 0
    limits.drain_timeout_ms = UInt64.MAX
    var mapped = connection_limits(limits)
    assert_equal(mapped.header_timeout_ns, UInt64(1))
    assert_equal(mapped.drain_timeout_ns, UInt64.MAX)
    limits.drain_timeout_ms = UInt64.MAX // _MS
    assert_equal(connection_limits(limits).drain_timeout_ns, (UInt64.MAX // _MS) * _MS)


# =============================================================================
# The bearer check, in front of the dispatcher
# =============================================================================


def test_a_request_with_a_clients_token_reaches_the_dispatcher_holding_a_place() raises:
    var link = _Link(Limits.default())
    var client = _Client(link.port.local_port())
    client.send(_request(String(TOKEN_CI)))
    _serve(link, client, 1)
    var text = client.text()
    assert_true(text.startswith("HTTP/1.1 200 OK\r\n"), text)
    assert_equal(_body(text), "probe")
    assert_equal(Int(link.seen[].calls.load()), 1)
    assert_equal(Int(link.seen[].ci.load()), 1)
    assert_equal(Int(link.seen[].running.load()), 1)
    assert_equal(link.requests.running(), 0)


def test_the_operators_token_is_a_clients_token_too() raises:
    var link = _Link(Limits.default())
    var client = _Client(link.port.local_port())
    client.send(_request(String(TOKEN_OPS)))
    _serve(link, client, 1)
    assert_true(client.text().startswith("HTTP/1.1 200 OK\r\n"))
    assert_equal(Int(link.seen[].ci.load()), 0)
    assert_equal(Int(link.seen[].calls.load()), 1)


def test_a_request_with_no_token_is_401_with_an_empty_body_and_reaches_nothing() raises:
    var link = _Link(Limits.default())
    var client = _Client(link.port.local_port())
    client.send("GET /v1/jobs/j1 HTTP/1.1\r\nHost: t\r\n\r\n")
    _serve(link, client, 1)
    var text = client.text()
    assert_true(text.startswith("HTTP/1.1 401 Unauthorized\r\n"), text)
    assert_true(text.find("content-length: 0").or_else(-1) > 0, text)
    assert_equal(_body(text), "")
    assert_equal(Int(link.seen[].calls.load()), 0)


def test_a_token_that_is_no_clients_and_a_header_that_is_no_bearer_are_401() raises:
    var link = _Link(Limits.default())
    var wrong = _Client(link.port.local_port())
    wrong.send(_request("not-a-clients-token-0123456789"))
    _serve(link, wrong, 1)
    assert_true(wrong.text().startswith("HTTP/1.1 401 Unauthorized\r\n"))
    assert_equal(_body(wrong.text()), "")
    var basic = _Client(link.port.local_port())
    basic.send("GET /v1/jobs/j1 HTTP/1.1\r\nHost: t\r\nAuthorization: Basic " + String(TOKEN_CI) + "\r\n\r\n")
    _serve(link, basic, 1)
    assert_true(basic.text().startswith("HTTP/1.1 401 Unauthorized\r\n"))
    assert_equal(_body(basic.text()), "")
    assert_equal(Int(link.seen[].calls.load()), 0)


def test_a_refusal_before_the_body_reaches_a_client_that_half_closed() raises:
    var link = _Link(Limits.default())
    var client = _Client(link.port.local_port())
    client.send(
        "POST /v1/jobs HTTP/1.1\r\nHost: t\r\nContent-Length: 15\r\n\r\n"
        + '{"host_id":"h"}'
    )
    client.half_close()
    _serve(link, client, 1)
    var text = client.text()
    assert_true(text.startswith("HTTP/1.1 401 Unauthorized\r\n"), text)
    assert_equal(client.answers(), 1)
    assert_equal(Int(link.seen[].calls.load()), 0)


def test_an_http2_preface_is_served_as_http2_and_reaches_no_http_dispatcher() raises:
    """The server answers the preface with its SETTINGS frame (type 4), not
    with an HTTP/1.1 answer, and the HTTP dispatcher is never reached."""
    var link = _Link(Limits.default())
    var client = _Client(link.port.local_port())
    client.send("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    for _ in range(_STEPS):
        _ = link.port.step(_POLL_US)
        client.pull()
        if len(client.got) >= 9 or client.eof:
            break
    assert_true(len(client.got) >= 9, "the server sent a frame")
    assert_equal(Int(client.got[3]), 4)
    assert_equal(client.answers(), 0)
    assert_equal(Int(link.seen[].calls.load()), 0)


def test_counted_grpc_holds_a_place_for_each_call_and_gives_the_clock_and_kinds_of_the_dispatcher() raises:
    var seen = ArcPointer[_Seen](_Seen())
    var requests = Drain()
    var counted = CountedGrpc[_GrpcProbe](_GrpcProbe(seen, requests), requests)
    var none = GrpcMetadata()
    var answered = counted.dispatch_grpc("/u", "application/grpc", none, List[UInt8]())
    assert_equal(Int(answered.grpc_status), 0)
    assert_equal(Int(seen[].running.load()), 1)
    assert_equal(requests.running(), 0)
    var streamed = counted.dispatch_grpc_stream("/s", "application/grpc", UInt8(1), none, List[UInt8]())
    assert_equal(Int(streamed.grpc_status), 12)
    assert_equal(Int(seen[].running.load()), 1)
    assert_equal(requests.running(), 0)
    assert_equal(counted.grpc_now_ns(), UInt64(42))
    assert_equal(Int(counted.grpc_stream_kind("/s")), 1)
    assert_equal(Int(counted.grpc_stream_kind("/u")), Int(GRPC_KIND_UNARY))
    requests.begin()
    var late = counted.dispatch_grpc("/u", "application/grpc", none, List[UInt8]())
    assert_equal(Int(late.grpc_status), 0)
    assert_equal(Int(seen[].running.load()), 0)


def test_counted_holds_a_place_on_the_chainless_path_too() raises:
    var seen = ArcPointer[_Seen](_Seen())
    var requests = Drain()
    var counted = Counted[_Probe](_Probe(seen, requests), requests)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var response = counted.dispatch[_Rt](reactor, HttpRequest())
    assert_equal(Int(response.status), 200)
    assert_equal(Int(seen[].running.load()), 1)
    assert_equal(requests.running(), 0)
    requests.begin()
    var late = counted.dispatch[_Rt](reactor, HttpRequest())
    assert_equal(Int(late.status), 200)
    assert_equal(Int(seen[].running.load()), 0)


# =============================================================================
# The slots, the head, the request cap
# =============================================================================


def test_a_connection_holds_a_slot_and_no_slot_means_no_accept() raises:
    var limits = Limits.default()
    limits.max_connections = 1
    var link = _Link(limits)
    var first = _Client(link.port.local_port())
    link.accept(1)
    var second = _Client(link.port.local_port())
    first.send(_request(String(TOKEN_CI)))
    second.send(_request(String(TOKEN_CI)))
    _serve(link, first, 1)
    _still(link, second)
    assert_equal(link.port.connections(), 1)
    assert_equal(second.answers(), 0)
    assert_equal(Int(link.seen[].calls.load()), 1)
    first.close()
    _serve(link, second, 1)
    assert_true(second.text().startswith("HTTP/1.1 200 OK\r\n"))
    assert_equal(Int(link.seen[].calls.load()), 2)


def test_a_connection_that_sends_no_head_is_dropped_after_the_header_timeout() raises:
    var limits = Limits.default()
    limits.header_timeout_ms = 1000
    var link = _Link(limits)
    var client = _Client(link.port.local_port())
    link.accept(1)
    link.clock.advance_ns(999 * _MS)
    _still(link, client)
    assert_equal(link.port.connections(), 1)
    assert_false(client.eof)
    link.clock.advance_ns(1 * _MS)
    for _ in range(_STEPS):
        _ = link.port.step(_POLL_US)
        client.pull()
        if client.eof:
            break
    assert_true(client.eof)
    assert_equal(link.port.connections(), 0)


def test_the_answer_to_the_last_request_a_connection_may_have_closes_it() raises:
    var limits = Limits.default()
    limits.max_requests = 2
    var link = _Link(limits)
    var client = _Client(link.port.local_port())
    client.send(
        _request(String(TOKEN_CI), "/a")
        + _request(String(TOKEN_CI), "/b")
        + _request(String(TOKEN_CI), "/c")
    )
    for _ in range(_STEPS):
        _ = link.port.step(_POLL_US)
        client.pull()
        if client.eof:
            break
    assert_true(client.eof)
    assert_equal(client.answers(), 2)
    var text = client.text()
    var second = text.find("HTTP/1.1 ", 1).or_else(-1)
    assert_equal(String(text[byte=0:second]).find("connection: close").or_else(-1), -1)
    assert_true(String(text[byte=second:]).find("connection: close").or_else(-1) > 0, text)
    assert_equal(Int(link.seen[].calls.load()), 2)


# =============================================================================
# The drain
# =============================================================================


struct _Ticking(Clock):
    """The clock of a drain that waits: each reading moves a `ManualClock`
    on by a millisecond, so a loop that reads it sees a deadline pass in a
    number of readings that does not depend on the machine."""

    var inner: ManualClock

    def __init__(out self, var inner: ManualClock):
        self.inner = inner^

    def now_ns(self) -> UInt64:
        self.inner.advance_ns(_MS)
        return self.inner.now_ns()


def test_a_drain_with_no_connection_returns_at_once_having_cut_nothing() raises:
    var link = _Link(Limits.default())
    assert_equal(link.port.drain(_Ticking(link.clock.copy()), _POLL_US), 0)
    assert_true(link.requests.draining())
    assert_false(Bool(link.requests.admit()))


def test_a_drain_closes_an_idle_connection_and_cuts_nothing() raises:
    var link = _Link(Limits.default())
    var client = _Client(link.port.local_port())
    link.accept(1)
    assert_equal(link.port.drain(link.clock.copy(), _POLL_US), 0)
    assert_equal(link.port.connections(), 0)
    client.pull()
    assert_true(client.eof)


def test_a_drain_answers_the_request_in_flight_then_closes() raises:
    var link = _Link(Limits.default())
    var client = _Client(link.port.local_port())
    link.accept(1)
    client.send(_request(String(TOKEN_CI)))
    assert_equal(link.port.drain(link.clock.copy(), _POLL_US), 0)
    client.pull()
    var text = client.text()
    assert_true(text.startswith("HTTP/1.1 200 OK\r\n"), text)
    assert_equal(_body(text), "probe")
    assert_true(client.eof)
    assert_equal(link.port.connections(), 0)
    assert_equal(Int(link.seen[].calls.load()), 1)


def test_serve_returns_after_the_cut_connections_are_dropped() raises:
    var limits = Limits.default()
    limits.drain_timeout_ms = 0
    var link = _Link(limits)
    var client = _Client(link.port.local_port())
    link.accept(1)
    client.send("GET /v1/jobs/j1 HTTP/1.1\r\nHost: t\r\n")
    _still(link, client)
    assert_equal(link.port.connections(), 1)
    var cut = link.port.drain(_Ticking(link.clock.copy()), _POLL_US)
    assert_equal(cut, 1)
    assert_equal(link.port.connections(), 0)
    client.pull()
    assert_true(client.eof)
    assert_equal(client.answers(), 0)
    assert_equal(Int(link.seen[].calls.load()), 0)


def main() raises:
    test_the_limits_of_the_server_map_onto_the_connection_limits()
    print("test_the_limits_of_the_server_map_onto_the_connection_limits: PASS")
    test_a_limit_of_nothing_is_the_least_time_and_a_huge_one_is_the_most()
    print("test_a_limit_of_nothing_is_the_least_time_and_a_huge_one_is_the_most: PASS")
    test_a_request_with_a_clients_token_reaches_the_dispatcher_holding_a_place()
    print("test_a_request_with_a_clients_token_reaches_the_dispatcher_holding_a_place: PASS")
    test_the_operators_token_is_a_clients_token_too()
    print("test_the_operators_token_is_a_clients_token_too: PASS")
    test_a_request_with_no_token_is_401_with_an_empty_body_and_reaches_nothing()
    print("test_a_request_with_no_token_is_401_with_an_empty_body_and_reaches_nothing: PASS")
    test_a_token_that_is_no_clients_and_a_header_that_is_no_bearer_are_401()
    print("test_a_token_that_is_no_clients_and_a_header_that_is_no_bearer_are_401: PASS")
    test_a_refusal_before_the_body_reaches_a_client_that_half_closed()
    print("test_a_refusal_before_the_body_reaches_a_client_that_half_closed: PASS")
    test_an_http2_preface_is_served_as_http2_and_reaches_no_http_dispatcher()
    print("test_an_http2_preface_is_served_as_http2_and_reaches_no_http_dispatcher: PASS")
    test_counted_grpc_holds_a_place_for_each_call_and_gives_the_clock_and_kinds_of_the_dispatcher()
    print("test_counted_grpc_holds_a_place_for_each_call_and_gives_the_clock_and_kinds_of_the_dispatcher: PASS")
    test_counted_holds_a_place_on_the_chainless_path_too()
    print("test_counted_holds_a_place_on_the_chainless_path_too: PASS")
    test_a_connection_holds_a_slot_and_no_slot_means_no_accept()
    print("test_a_connection_holds_a_slot_and_no_slot_means_no_accept: PASS")
    test_a_connection_that_sends_no_head_is_dropped_after_the_header_timeout()
    print("test_a_connection_that_sends_no_head_is_dropped_after_the_header_timeout: PASS")
    test_the_answer_to_the_last_request_a_connection_may_have_closes_it()
    print("test_the_answer_to_the_last_request_a_connection_may_have_closes_it: PASS")
    test_a_drain_with_no_connection_returns_at_once_having_cut_nothing()
    print("test_a_drain_with_no_connection_returns_at_once_having_cut_nothing: PASS")
    test_a_drain_closes_an_idle_connection_and_cuts_nothing()
    print("test_a_drain_closes_an_idle_connection_and_cuts_nothing: PASS")
    test_a_drain_answers_the_request_in_flight_then_closes()
    print("test_a_drain_answers_the_request_in_flight_then_closes: PASS")
    test_serve_returns_after_the_cut_connections_are_dropped()
    print("test_serve_returns_after_the_cut_connections_are_dropped: PASS")
