# =============================================================================
# transport.mojo: how the agent reaches the server: one POST of a JSON body,
# one answer.
#
# The port of crates/js-agent/src/transport.rs and of the part of js-client's
# `Client` the agent uses (`connect_with_identity`, `post`), on komira's
# `http_client` (step K31):
#
# - The server is `--server`, checked as js-client checks it
#   (`js_client.ServerUrl`), and must be `https://`: the host identity is a
#   client certificate, which exists only in a TLS handshake.
# - TLS trusts the `--ca-cert` file only or, without one, komira's bundled
#   roots, never the host's store; the host's certificate and key are read
#   again from their files before each request (hostkeeper renews them in
#   place), and a pair that cannot be read or does not go together keeps the
#   one in use.
# - Every request is limited to `REQUEST_LIMIT_MS`, connect and TLS included,
#   and its answer to the wire's reply budget (`REPLY_BODY_BUDGET`, 1 MiB).
# - The answer is its status, its body as JSON (none when it is empty or not
#   JSON) and its `Retry-After` in whole seconds (the date form reads as
#   absent). A transport error and a body that cannot be read are the same
#   failure: the server could not be reached or went away.
#
# The answer's text leaves the body out: a welcome holds the session secret.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client import (
    BytesBody,
    ClientIdentity,
    ClientTlsConnector,
    HeaderMap,
    HttpClient,
    HttpClientConfig,
    TlsTrust,
    Url,
    build_request_with_body,
    method_post,
    outbound_budget_us,
    retry_after_seconds,
)
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector
from json import JsonValue

from js_client import JobError, ServerUrl
from js_wire.codec import parse_document_bytes
from js_wire.limits import REPLY_BODY_BUDGET


comptime REQUEST_LIMIT_MS: UInt64 = 10_000
"""The longest the agent waits for one answer. A heartbeat answered later than
this is close to the server's grace period anyway."""

comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Rt = BlockingRuntime[NoopSink]


struct Answer(Copyable, Movable, Writable):
    """What the server answered. Its text leaves the body out."""

    # The HTTP status.
    var status: Int
    # The body as JSON; none when it was empty or not JSON.
    var body: Optional[JsonValue]
    # The wait a `Retry-After` header asked for, in milliseconds (whole
    # seconds on the wire).
    var retry_after_ms: Optional[UInt64]

    def __init__(out self, status: Int, var body: Optional[JsonValue], retry_after_ms: Optional[UInt64]):
        """The answer of the given parts."""
        self.status = status
        self.body = body^
        self.retry_after_ms = retry_after_ms

    def write_to(self, mut writer: Some[Writer]):
        """Writes the status and the wait, with the body redacted."""
        writer.write("Answer { status: ", self.status, ", body: <redacted>, retry_after_ms: ")
        if self.retry_after_ms:
            writer.write(self.retry_after_ms.value())
        else:
            writer.write("none")
        writer.write(" }")


def body_of(bytes: List[UInt8]) -> Optional[JsonValue]:
    """The JSON of an answer's body; none when it is empty or not JSON."""
    if len(bytes) == 0:
        return None
    try:
        return parse_document_bytes(bytes)
    except:
        return None


trait Transport(Movable, Deinitable):
    """A carrier of the agent's messages. The first implementation is
    `HttpTransport`; a test supplies a scripted one."""

    def post(mut self, path: String, body: String) raises -> Answer:
        """Sends the JSON text `body` to `path` and returns the answer, whatever
        its status. Raises a short reason the server could not be reached; it
        never holds the key."""
        ...


def _identity_error(text: String, cert: String) -> JobError:
    """The flag a refusal of the host's certificate or key names: komira's
    text names the file, never its bytes."""
    if text.find(cert + " ").or_else(-1) >= 0:
        return JobError.flag_error(String("--host-cert"), text)
    return JobError.flag_error(String("--host-key"), text)


struct HttpTransport(Transport):
    """The server over HTTP/1.1 and TLS, presenting the host's certificate.
    It holds the client of the key's files and has no text of its own."""

    var _http: HttpClient[_Tls]
    var _rt: _Rt
    var _base: String

    def __init__(out self, var http: HttpClient[_Tls], var rt: _Rt, base: String):
        """A transport of the given parts; `connect` makes one."""
        self._http = http^
        self._rt = rt^
        self._base = base.copy()

    @staticmethod
    def connect(
        server: String,
        host_cert: String,
        host_key: String,
        ca_cert: Optional[String],
        limit_ms: UInt64 = REQUEST_LIMIT_MS,
    ) raises JobError -> HttpTransport:
        """Checks `--server`, the host's certificate and key and `--ca-cert`,
        and builds the transport; nothing is dialled until the first post.

        Raises a `FLAG` `JobError` naming `--server` (not a URI, or not
        `https://`), `--ca-cert`, `--host-cert` or `--host-key`."""
        var url = ServerUrl.parse(server)
        if not url.https:
            raise JobError.flag_error(
                String("--server"), "the host identity is a client certificate, presented only over https://"
            )
        var trust = Optional[TlsTrust]()
        try:
            tls_init()
            trust = TlsTrust.bundled()
            if ca_cert:
                trust = TlsTrust.from_pem_file(ca_cert.value())
        except e:
            raise JobError.flag_error(String("--ca-cert"), String(e))
        var tls = Optional[_Tls]()
        try:
            var identity = ClientIdentity(host_cert.copy(), host_key.copy())
            tls = _Tls(KernelTcpConnector.new(), trust.take(), Optional[ClientIdentity](identity^))
        except e:
            raise _identity_error(String(e), host_cert)
        var config = HttpClientConfig.defaults()
        config.request_timeout_us = outbound_budget_us(Int(limit_ms) * 1000, config.context_ceiling_us)
        config.max_response_body_bytes = REPLY_BODY_BUDGET
        var http = HttpClient[_Tls](config=config, connector=tls.take())
        var rt = Optional[_Rt]()
        try:
            rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        except e:
            raise JobError.unreached(String(e))
        return HttpTransport(http^, rt.take(), url.base)

    def post(mut self, path: String, body: String) raises -> Answer:
        """POSTs `body` as `application/json` to `path` on the server."""
        try:
            var headers = HeaderMap()
            headers.append("Content-Type", "application/json")
            var request = build_request_with_body(
                method_post(), Url.parse(self._base + path), headers^, BytesBody.from_str(body)
            )
            ref reactor = self._rt.reactor()
            var response = self._http.send_buffered[_Rt](request^, reactor)
            var wait = retry_after_seconds(response.headers)
            var retry_after_ms = Optional[UInt64]()
            if wait:
                retry_after_ms = min(wait.value(), UInt64.MAX // 1000) * 1000
            return Answer(Int(response.status), body_of(response.body.bytes_ref()), retry_after_ms)
        except e:
            raise Error("cannot talk to " + self._base + ": " + String(e))
