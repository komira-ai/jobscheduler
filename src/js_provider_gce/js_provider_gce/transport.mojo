# =============================================================================
# transport.mojo: the connector, the runtime and the client configuration
# every request of the real client is made over.
#
# One connector type serves both schemes of komira's `http_client`: plain
# `http` (the metadata server, a loopback address) and `https` (the cloud),
# chosen when the connector is made. An `https` connector trusts komira's
# bundled public roots and nothing else, never the host's store. Each call of
# the client builds its own `HttpClient`, so no connection stays open between
# calls; no proxy variable is read, no redirect is followed (a 3xx is an
# answer), and at most 8 MiB of an answer is read.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client import (
    ClientTlsConnector,
    HttpClientConfig,
    OUTBOUND_CEILING_NONE,
    SchemeConnector,
    TlsTrust,
    outbound_budget_us,
)
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

# The TLS half of the connector.
comptime Tls = ClientTlsConnector[KernelTcpConnector]
# The connector of every request: plain or TLS.
comptime Conn = SchemeConnector[KernelTcpConnector, Tls]
# The runtime a blocking call is driven on.
comptime Rt = BlockingRuntime[NoopSink]
# The most of an answer that is read.
comptime ANSWER_LIMIT: Int = 8 * 1024 * 1024


def bundled_trust() raises -> TlsTrust:
    """The public roots komira bundles, after the TLS library is started."""
    tls_init()
    return TlsTrust.bundled()


def connector(https: Bool, trust: Optional[TlsTrust]) raises -> Conn:
    """A connector for `https` (trusting `trust`, which must be there) or for
    plain `http`."""
    if https:
        return Conn(tls=Tls(KernelTcpConnector.new(), trust.value().copy(), None, False))
    return Conn(plain=KernelTcpConnector.new())


def client_config(limit_ms: Int) -> HttpClientConfig:
    """The configuration of a client whose every call is bound by `limit_ms`
    milliseconds and reads at most `ANSWER_LIMIT` bytes of an answer."""
    var config = HttpClientConfig.defaults()
    config.max_response_body_bytes = ANSWER_LIMIT
    config.request_timeout_us = outbound_budget_us(limit_ms * 1000, OUTBOUND_CEILING_NONE)
    return config^
