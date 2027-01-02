# =============================================================================
# js_server/port.mojo -- the job port: komira's HTTP server in front of the
# JSON gateway and the gRPC binding of the job service
# =============================================================================
#
# The job service's listener of the Rust server (crates/js-lease-server/src/
# listener.rs, `serve_both`, with the layers `job_api::gateway_over` puts on
# the job port: the bearer layer over the gateway and over the gRPC service).
# Here the port is komira's `HttpServer` on the job listener's address, stepped
# by the caller one poll at a time (komira's server is a poll loop on one
# thread, not an accept task and a task per connection), served by
# `serve_one_iteration_dispatch_chained` with
#
#   * a `MiddlewareChain` with none of its built-in layers: the Rust layer
#     stack of the job port holds the body limit (the gateway's), the bearer
#     layer and nothing else, so no CORS, tracing or logging is added here (a
#     raise that escapes the dispatcher is komira's sanitized 500);
#   * the user slot the `Bearer` middleware of js_job_service: an HTTP/1.1
#     request that presents no client's token is answered 401 with an empty
#     body before the gateway sees it;
#   * the dispatcher `js_gateway.Gateway` (any `CtxRequestDispatcher` here, so
#     the tests can watch what the port does);
#   * the gRPC dispatcher `G` (`js_job_service.grpc.JobGrpc` in the server; any
#     `GrpcDispatch` and `GrpcStreamDispatch` here): komira's h2 serve loop
#     runs no middleware chain, so `G` makes the bearer check itself, on the
#     `authorization` metadata, and answers UNAUTHENTICATED.
#
# One port serves both, as the Rust `serve_both` does: `h2_prior_knowledge` is
# on, so a plaintext connection that starts with the HTTP/2 preface is served
# as h2 (gRPC, to `G`) and any other as HTTP/1.1 (the bearer check and the
# gateway). Not ported: the Rust port also serves the JSON gateway on h2
# (an h2 request of a JSON content type reaches `G`, which refuses it), and
# TLS (the port is plain until TLS is ported).
#
# Each gRPC call holds a place of the server's `Drain` while `G` answers it
# (`CountedGrpc`), as each HTTP request does (`Counted`).
#
# The limits of the Rust listener map onto komira's `ConnectionLimits`
# (`connection_limits`):
#
#   max_connections   -> max_connections: at the cap the port stops accepting
#                        and the kernel queues the rest (the Rust slots);
#   header_timeout    -> header_timeout_ns: the head of a request, and the
#                        idle keep-alive time (hyper's header_read_timeout);
#   handshake_timeout -> handshake_timeout_ns (a TLS handshake: the port is
#                        plain until TLS is ported);
#   read_timeout      -> read_timeout_ns: a connection waiting to read with no
#                        progress (the Rust IoTimeout read stall);
#   write_timeout     -> write_timeout_ns: an answer that is not read (the
#                        Rust IoTimeout write stall);
#   max_requests      -> max_requests: the answer to the Nth request says
#                        `Connection: close`;
#   drain_timeout     -> drain_timeout_ns: how long a drain waits before it
#                        cuts the connections still open.
#
# A limit of komira's is off at 0 where the Rust one is a duration that may
# be 0 (a timeout that is already out); a limit of 0 ms maps to 1 ns, the
# nearest value that is on, and a limit too long to count in nanoseconds to
# `UInt64.MAX`, which is as good as none.
#
# What a drain waits for is the connection: komira's drain has no counter of
# requests, since a request is answered inside the step that reads it (the
# handler runs on the stepping thread), so a drain that begins between steps
# never finds a request half done, and the connection is the unit it waits
# for (`HttpServer.is_drained`). Each request still holds a place of the
# server's `Drain` while its handler runs (`Counted`), so `Drain.running()`
# reads the requests in flight from any other thread and a handler may ask it.
#
# The drain (`JobPort.drain`): `begin_drain` of the server (no new connection,
# an idle connection closed, a busy one answers once with `Connection:
# close`), then steps until `is_drained` or, once the drain timeout has passed
# on the clock it is given, until komira has cut the connections still open;
# it answers how many were open at that deadline. Not ported: the TLS
# acceptor, the peer address of a connection, and what the Rust loop does
# about a failed accept (komira's accept loop has its own).
# =============================================================================

from http_core.tls.s2n_shim import TlsConfig
from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import Reactor
from async_rt.runtime.blocking_runtime import BlockingRuntime
from async_rt.runtime.runtime_trait import Runtime
from clock import Clock
from http_core.codec.types import HttpRequest, HttpResponse
from http_core.transport.grpc_emit import (
    GrpcDispatch,
    GrpcResponse,
    GrpcStreamDispatch,
    GrpcStreamResponse,
)
from http_core.transport.grpc_metadata import GrpcMetadata
from http_server.conn_limits import ConnectionLimits
from http_server.dispatch import CtxRequestDispatcher
from http_server.middleware import MiddlewareChain, RequestContext
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig

from js_config.clients import Clients
from js_config.config import Limits
from js_job_service.bearer import Bearer

from js_server.drain import Drain

comptime _Rt = BlockingRuntime[NoopSink]
comptime _NS_PER_MS = UInt64(1_000_000)


def _nanos(ms: UInt64) -> UInt64:
    """`ms` milliseconds in nanoseconds: 1 for 0 (komira's 0 is no limit) and
    `UInt64.MAX` for a count too long to hold."""
    if ms == 0:
        return UInt64(1)
    if ms > UInt64.MAX // _NS_PER_MS:
        return UInt64.MAX
    return ms * _NS_PER_MS


def connection_limits(limits: Limits) -> ConnectionLimits:
    """The limits of one client's connections on the job port, from the
    server's `Limits` (see the module header for what each one does)."""
    return ConnectionLimits(
        max_connections=Int(limits.max_connections),
        max_requests=Int(limits.max_requests),
        header_timeout_ns=_nanos(limits.header_timeout_ms),
        handshake_timeout_ns=_nanos(limits.handshake_timeout_ms),
        read_timeout_ns=_nanos(limits.read_timeout_ms),
        write_timeout_ns=_nanos(limits.write_timeout_ms),
        drain_timeout_ns=_nanos(limits.drain_timeout_ms),
    )


struct Counted[D: CtxRequestDispatcher](CtxRequestDispatcher):
    """A dispatcher that holds a place of a `Drain` for each request it
    serves, from the moment it is handed the request until its answer is
    made. A request that arrives once the drain began is served all the same:
    komira read it before the drain, and the Rust server answers the request
    in flight."""

    var inner: Self.D
    """The dispatcher that answers."""
    var requests: Drain
    """The server's running requests (a copy shares its count)."""

    def __init__(out self, var inner: Self.D, requests: Drain):
        """Counts the requests of `inner` in `requests`."""
        self.inner = inner^
        self.requests = requests.copy()

    def dispatch[
        RT: Runtime
    ](
        mut self, mut reactor: Reactor[RT.Sink], var req: HttpRequest
    ) raises -> HttpResponse:
        """Serves `req` while it holds a place."""
        var place = self.requests.admit()
        var response = self.inner.dispatch[RT](reactor, req^)
        _ = place^
        return response^

    def dispatch_with_ctx[
        RT: Runtime
    ](
        mut self,
        mut reactor: Reactor[RT.Sink],
        mut req: HttpRequest,
        ctx: RequestContext,
    ) raises -> HttpResponse:
        """Serves `req` with its context while it holds a place."""
        var place = self.requests.admit()
        var response = self.inner.dispatch_with_ctx[RT](reactor, req, ctx)
        _ = place^
        return response^


struct CountedGrpc[G: GrpcDispatch & GrpcStreamDispatch](
    GrpcDispatch, GrpcStreamDispatch
):
    """A gRPC dispatcher that holds a place of a `Drain` for each call it
    answers, from the moment it is handed the call until the answer is made,
    as `Counted` does for an HTTP request. Its clock and its streaming kinds
    are `G`'s."""

    var inner: Self.G
    """The dispatcher that answers."""
    var requests: Drain
    """The server's running requests (a copy shares its count)."""

    def __init__(out self, var inner: Self.G, requests: Drain):
        """Counts the calls of `inner` in `requests`."""
        self.inner = inner^
        self.requests = requests.copy()

    def dispatch_grpc(
        mut self,
        path: String,
        content_type: String,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcResponse:
        """Answers the unary call while it holds a place."""
        var place = self.requests.admit()
        var response = self.inner.dispatch_grpc(path, content_type, metadata, request_body)
        _ = place^
        return response^

    def grpc_now_ns(self) -> UInt64:
        """`G`'s clock."""
        return self.inner.grpc_now_ns()

    def dispatch_grpc_stream(
        mut self,
        path: String,
        content_type: String,
        kind: UInt8,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcStreamResponse:
        """Answers the streaming call while it holds a place."""
        var place = self.requests.admit()
        var response = self.inner.dispatch_grpc_stream(
            path, content_type, kind, metadata, request_body
        )
        _ = place^
        return response^

    def grpc_stream_kind(self, path: String) -> UInt8:
        """`G`'s kind of `path`."""
        return self.inner.grpc_stream_kind(path)


def job_tls(cert_pem: String, key_pem: String) raises -> TlsConfig:
    """The TLS of the job port: `cert_pem` served with `key_pem`, offering
    HTTP/2 (gRPC) and HTTP/1.1 (the gateway) by ALPN. Raises what the TLS
    setup refuses (a pair that does not load)."""
    var tls = TlsConfig()
    tls.load_cert(cert_pem, key_pem)
    var alpn: List[String] = ["h2", "http/1.1"]
    tls.set_alpn_protocols(alpn)
    return tls^


struct JobPort[
    D: CtxRequestDispatcher, G: GrpcDispatch & GrpcStreamDispatch, C: Clock
](Movable):
    """The job port: a server on the job listener's address that serves
    HTTP/1.1 (the bearer check and the dispatcher `D` behind it) and gRPC over
    HTTP/2 with prior knowledge (`G`, which checks the bearer itself), whose
    connection limits are the server's `Limits` and whose time is read from
    `C`."""

    var _http: HttpServer[CountedGrpc[Self.G], Self.C]
    var _chain: MiddlewareChain
    var _bearer: Bearer
    var _dispatch: Counted[Self.D]
    var _requests: Drain
    var _drain_ns: UInt64

    def __init__(
        out self,
        limits: Limits,
        config: HttpServerConfig,
        var clients: Clients,
        var dispatcher: Self.D,
        var grpc: Self.G,
        var clock: Self.C,
        requests: Drain,
        var tls: Optional[TlsConfig] = None,
    ) raises:
        """Binds the listener `config` names (its limits are replaced by
        `limits`', and HTTP/2 with prior knowledge is turned on), and serves
        HTTP/1.1 to `dispatcher` behind the bearer check of `clients` and
        gRPC to `grpc`, counting each request and each call in `requests`.
        `grpc` holds the clients its own check admits: the same `clients`, as
        the caller gives both. With `tls` (`job_tls`) every connection is
        TLS, and ALPN picks HTTP/2 or HTTP/1.1. Raises what binding the
        listener raises."""
        var served = config
        served.h2_prior_knowledge = True
        served.limits = connection_limits(limits)
        self._http = HttpServer[CountedGrpc[Self.G], Self.C](
            config=served,
            router=Router(),
            grpc=CountedGrpc[Self.G](grpc^, requests),
            clock=clock^,
            tls_config=tls^,
        )
        self._chain = MiddlewareChain()
        self._bearer = Bearer(clients^)
        self._dispatch = Counted[Self.D](dispatcher^, requests)
        self._requests = requests.copy()
        self._drain_ns = served.limits.drain_timeout_ns

    def local_port(self) raises -> UInt16:
        """The port the listener is bound to (the kernel's, for port 0)."""
        return self._http.local_port()

    def connections(self) -> Int:
        """The connections open now."""
        return self._http.live_conn_count()

    def step(mut self, timeout_us: Int32) raises -> Int:
        """One poll of the server, waiting up to `timeout_us` microseconds:
        accepts, reads, serves the requests read and writes their answers.
        Answers the number of events it handled."""
        return self._http.serve_one_iteration_dispatch_chained[
            Counted[Self.D], Bearer, _Rt
        ](self._chain, self._bearer, self._dispatch, timeout_us)

    def drain[K: Clock](mut self, clock: K, timeout_us: Int32) raises -> Int:
        """Drains the port: the places of the server's `Drain` refuse new
        requests, the server accepts no more connections and ends the ones it
        has as they finish their request, and the connections still open once
        the drain timeout has passed on `clock` are cut. Steps (each waiting
        up to `timeout_us`) until no connection is left, and answers how many
        were open when the timeout passed (0 when none was)."""
        self._requests.begin()
        self._http.begin_drain()
        var now = clock.now_ns()
        var deadline = UInt64.MAX
        if self._drain_ns <= UInt64.MAX - now:
            deadline = now + self._drain_ns
        var cut = -1
        while not self._http.is_drained():
            if cut < 0 and clock.now_ns() >= deadline:
                cut = self._http.live_conn_count()
            _ = self.step(timeout_us)
        if cut < 0:
            return 0
        return cut
