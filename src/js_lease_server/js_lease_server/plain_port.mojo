# =============================================================================
# plain_port.mojo: a plain HTTP/1.1 listener, stepped by its caller.
#
# The port of `serve(listener, None, ...)` of crates/js-lease-server/src/
# listener.rs, the listener with no TLS and no bearer check that serves the
# readiness route, the metrics route and a `--listen` without TLS. It has the
# shape of `js_server.port.JobPort` (komira's `HttpServer` on one address, one
# poll per `step`, a `drain` that ends the connections) without the bearer
# layer.
#
# Difference from the Rust code: komira's server is a poll loop on one thread
# (the caller's), not an accept task and a task per connection.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from clock import Clock
from http_core.transport.grpc_emit import NoopGrpcDispatch
from http_server.dispatch import RequestDispatcher
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig

from js_config.address import SocketAddr
from js_config.config import Limits
from js_server.port import connection_limits

comptime _Rt = BlockingRuntime[NoopSink]


def ip_be_of(addr: SocketAddr) raises -> UInt32:
    """The IPv4 address of `addr` in network byte order, as the listeners
    bind it. Raises for an address that is not IPv4 (the start refuses those
    before any listener is bound)."""
    if not addr.is_ipv4():
        raise Error("not an IPv4 address: " + addr.ip_text())
    var ip_be = UInt32(0)
    var shift = UInt32(0)
    for part in addr.ip_text().split("."):
        ip_be |= UInt32(atol(String(part))) << shift
        shift += 8
    return ip_be


def bind_config(addr: SocketAddr, limits: Limits) raises -> HttpServerConfig:
    """The configuration of a listener on the IPv4 address `addr` with the
    server's `limits` (HTTP/2 stays off, as on the job port)."""
    var config = HttpServerConfig.default_ephemeral()
    config.bind_addr_be = ip_be_of(addr)
    config.port = addr.port()
    config.h2_prior_knowledge = False
    config.limits = connection_limits(limits)
    return config


struct PlainPort[D: RequestDispatcher, C: Clock](Movable):
    """An HTTP/1.1 server on one address, answering with the dispatcher `D`."""

    var _http: HttpServer[NoopGrpcDispatch, Self.C]
    var _dispatch: Self.D
    var _drain_ns: UInt64

    def __init__(
        out self,
        addr: SocketAddr,
        limits: Limits,
        var dispatcher: Self.D,
        var clock: Self.C,
    ) raises:
        """Binds `addr` and serves `dispatcher`. Raises what binding raises."""
        var config = bind_config(addr, limits)
        self._drain_ns = config.limits.drain_timeout_ns
        self._http = HttpServer[NoopGrpcDispatch, Self.C](
            config=config,
            router=Router(),
            grpc=NoopGrpcDispatch(),
            clock=clock^,
        )
        self._dispatch = dispatcher^

    def local_port(self) raises -> UInt16:
        """The port the listener is bound to (the kernel's, for port 0)."""
        return self._http.local_port()

    def connections(self) -> Int:
        """The connections open now."""
        return self._http.live_conn_count()

    def step(mut self, timeout_us: Int32) raises -> Int:
        """One poll of the server, waiting up to `timeout_us` microseconds:
        accepts, reads, serves the requests read and writes their answers."""
        return self._http.serve_one_iteration_dispatch[Self.D, _Rt](
            self._dispatch, timeout_us
        )

    def drain[K: Clock](mut self, clock: K, timeout_us: Int32) raises -> Int:
        """Drains the port: no new connection, each one ended as it finishes
        its request, the ones still open once the drain timeout has passed on
        `clock` cut. Answers how many were open when the timeout passed."""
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
