# =============================================================================
# sender.mojo: one try of a callback (sections 5.3 to 5.6 of
# docs/design/job-retry-and-completion-callback.md): a bare POST with an empty
# body and the three Standard Webhooks headers, over https, to an address the
# `AddressRule` admitted, and what the answer means (`CallbackAnswer`).
#
# The port of crates/js-callback/src/sender.rs onto komira's `http_client`
# (the Rust sender is ureq and rustls).
#
#   * Resolve, check, then connect to the checked address. A try reads an
#     address literal itself, or asks the `Resolve` once, and judges every
#     address of the answer: any denied address refuses the try
#     (`FailureClass.RefusedAddress`) and nothing is dialled. It then dials the
#     first IPv4 address of the answer on the URL's port through komira's
#     `JudgedAddressConnector`, which dials exactly that address and keeps the
#     URL's host for the TLS name, so a name that answers differently at the
#     dial cannot reach another address. An answer with no IPv4 address is
#     `Failed`: komira's `http_client` dials IPv4 only.
#   * No proxy, no redirect, no body read, a time limit. The client is made
#     fresh for each try, reads no proxy setting, follows no redirect (komira's
#     `send` runs none: a 3xx is an answer, and a failure), never reads the
#     answer's body, and bounds the request and the TLS handshake by `limit_ns`
#     (the lookup is bounded by its resolver).
#   * The answer classes. 2xx delivers, 410 abandons, and anything else fails:
#     another status, a timeout, a refused connection, a redirect, a name that
#     does not resolve, or an address the rule refused, the last with its own
#     class. The store decides when a failed call is tried again.
#
# The request carries no User-Agent, as the Rust sender's does not: its client
# config sets `default_user_agent` to `None`. What differs from Rust: the port
# writes no log line.
#
# Because `JudgedAddressConnector` is made with its one address, the sender asks
# a `TcpSource` for a plain TCP connector at each try that reaches a dial.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client import (
    ClientTlsConnector,
    EmptyBody,
    HeaderMap,
    HttpClient,
    HttpClientConfig,
    JudgedAddressConnector,
    TlsTrust,
    Url,
    build_request_with_body,
)
from http_core.codec.types import HTTP_METHOD_POST, HttpMethod
from http_core.tls import tls_init
from http_core.transport.io_stream import Connector
from http_core.transport.kernel_tcp import KernelTcpConnector
from js_types import CallbackAnswer, FailureClass, SigningKey
from net.dns import IpAddr as NetIpAddr

from .address import AddressRule
from .ip import IpAddr
from .resolve import Resolve
from .sign import sign
from .url import CallbackUrl

comptime _Rt = BlockingRuntime[NoopSink]
# The address family of an IPv4 address in komira's `net.dns.IpAddr`.
comptime _AF_INET = Int32(2)


def _swap32(value: UInt32) -> UInt32:
    """`value` with its four bytes reversed: komira's `net.dns.IpAddr` holds an
    IPv4 address with its first octet in the lowest byte, `IpAddr` with the
    first octet in the highest."""
    return (
        ((value & 0xFF) << 24)
        | ((value & 0xFF00) << 8)
        | ((value >> 8) & 0xFF00)
        | (value >> 24)
    )


trait TcpSource(Movable, Deinitable):
    """What makes the plain TCP connector a try dials through, under TLS."""

    comptime Tcp: Connector
    # The connector of one try.

    def make(mut self) raises -> Self.Tcp:
        """A connector for one try that reaches a dial."""
        ...


struct KernelTcpSource(TcpSource, Movable, Deinitable):
    """The kernel's TCP dial: the source the server passes."""

    comptime Tcp = KernelTcpConnector

    def __init__(out self):
        """The kernel's TCP dial."""
        pass

    def make(mut self) raises -> KernelTcpConnector:
        """A kernel TCP connector."""
        return KernelTcpConnector.new()


def _failed() -> CallbackAnswer:
    return CallbackAnswer.Failed(FailureClass.Failed)


def _answer_of(status: Int) -> CallbackAnswer:
    """What an answer with `status` means. The body is never read."""
    if status >= 200 and status <= 299:
        return CallbackAnswer.Delivered()
    if status == 410:
        return CallbackAnswer.Abandoned()
    return _failed()


def _post[
    T: Connector
](
    var tcp: T,
    address: IpAddr,
    var trust: TlsTrust,
    limit_ns: UInt64,
    url: CallbackUrl,
    key: SigningKey,
    webhook_id: String,
    timestamp: UInt64,
) raises -> Int:
    """POSTs an empty body to `url` over TLS, dialling `address` through `tcp`,
    and gives the status of the answer."""
    var micros = Int(limit_ns // 1000)
    if micros < 1:
        micros = 1
    var headers = HeaderMap()
    headers.append(String("webhook-id"), webhook_id.copy())
    headers.append(String("webhook-timestamp"), String(timestamp))
    headers.append(String("webhook-signature"), sign(key, webhook_id, timestamp))
    var config = HttpClientConfig.defaults()
    config.request_timeout_us = micros
    # The bare signed POST of the Rust sender: no User-Agent line.
    config.default_user_agent = None
    var request = build_request_with_body[EmptyBody](
        HttpMethod(code=HTTP_METHOD_POST),
        Url.parse(url.as_str()),
        headers^,
        EmptyBody.new(),
        config,
    )
    tls_init()
    var tls = ClientTlsConnector[T](tcp^, trust^)
    tls.set_handshake_deadline_us(Int64(micros))
    var judged = JudgedAddressConnector[ClientTlsConnector[T]](
        tls^, NetIpAddr(_AF_INET, _swap32(address.low32()))
    )
    var client = HttpClient[JudgedAddressConnector[ClientTlsConnector[T]]](
        config, judged^
    )
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var response = client.send[_Rt, EmptyBody](request^, reactor)
    return Int(response.status)


struct Sender[R: Resolve, S: TcpSource](Movable, Deinitable):
    """What tries a callback: a client that takes no proxy, follows no
    redirect, reads no answer's body and connects only to addresses its rule
    admitted."""

    var _limit_ns: UInt64
    var _rule: AddressRule
    var _resolver: Self.R
    var _trust: TlsTrust
    var _source: Self.S

    def __init__(
        out self,
        limit_ns: UInt64,
        var rule: AddressRule,
        var resolver: Self.R,
        var trust: TlsTrust,
        var source: Self.S,
    ):
        """A sender whose tries each take at most `limit_ns` nanoseconds, that
        connects only where `rule` admits, asks `resolver` for a name's
        addresses, trusts certificates that chain to `trust`, and dials through
        the connectors `source` makes. The server passes 10 s, its rule,
        `SystemResolver`, `TlsTrust.bundled()` and `KernelTcpSource`; a test
        passes a rule that admits loopback, a fake resolver and its own
        authority."""
        self._limit_ns = limit_ns
        self._rule = rule^
        self._resolver = resolver^
        self._trust = trust^
        self._source = source^

    def send(
        mut self,
        url: CallbackUrl,
        key: SigningKey,
        webhook_id: String,
        timestamp: UInt64,
    ) -> CallbackAnswer:
        """Tries the callback once: POSTs to `url` an empty body with the
        headers `webhook-id` (`webhook_id`), `webhook-timestamp` (`timestamp`,
        seconds since the epoch) and `webhook-signature` (`sign` under `key`),
        and says what the answer means."""
        var found = List[IpAddr]()
        var literal = url.literal()
        if literal:
            found.append(literal.value().copy())
        else:
            var within = self._limit_ns
            if within < 1:
                within = 1
            try:
                found = self._resolver.resolve(url.host(), within)
            except _:
                return _failed()
        for ref one in found:
            if not self._rule.admits(one):
                return CallbackAnswer.Failed(FailureClass.RefusedAddress)
        var dial = Optional[IpAddr]()
        for ref one in found:
            if not one.is_v6():
                dial = Optional[IpAddr](one.copy())
                break
        if not dial:
            return _failed()
        try:
            var tcp = self._source.make()
            var status = _post(
                tcp^,
                dial.value(),
                self._trust.copy(),
                self._limit_ns,
                url,
                key,
                webhook_id,
                timestamp,
            )
            return _answer_of(status)
        except _:
            return _failed()
