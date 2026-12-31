# =============================================================================
# http_api.mojo: the real client: one blocking request per call, under a time
# limit.
#
# The port of `http.rs` of the Rust crate js-provider-lambdalabs for the calls
# of this slice (the three reads and the terminate). Each call builds a fresh
# `HttpClient`, so no connection stays idle between calls; it reads no proxy
# setting (the package reads no environment variable), follows no redirect
# (a 3xx is an answer), reads at most 8 MiB of an answer, and is bound by the
# limit it was built with. `https` trusts the bundled public roots or the one
# bundle the caller names, never the host's store; plain `http` is accepted for
# a loopback address only, and `https` never falls back to it.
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
    retry_after_seconds,
)
from http_core.codec.types import HttpMethod
from http_core.tls import tls_init
from http_core.transport.kernel_tcp import KernelTcpConnector

from .api import LambdaApi
from .error import ApiError, cut
from .key import ApiKey
from .model import FirewallRuleset, Instance, InstanceId, InstanceTypeOffer, LaunchRequest, SshKey
from .wire import (
    error_parts,
    instances as read_instances,
    key_body,
    keys,
    launch_body,
    launched,
    offers as read_offers,
    one_instance,
    one_key,
    one_ruleset,
    ruleset_body,
    rulesets,
    terminate_body,
    terminated,
)

comptime _API: StaticString = "/api/v1"
# The most of an answer that is read.
comptime _ANSWER_LIMIT: Int = 8 * 1024 * 1024
# The most characters of a transport failure that an error quotes.
comptime _QUOTED: Int = 200
comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _Conn = SchemeConnector[KernelTcpConnector, _Tls]
comptime _Rt = BlockingRuntime[NoopSink]


struct SetupError(Copyable, Movable, Equatable, Writable):
    """Why a client cannot be built. `kind` is one of `BASE_URL`,
    `PLAIN_HTTP_NOT_LOOPBACK` and `CA_BUNDLE`. Written as the sentence of the
    kind."""

    # The kind of refusal.
    var kind: Int
    # The authority of the address (`PLAIN_HTTP_NOT_LOOPBACK`).
    var text: String
    # The bundle file (`CA_BUNDLE`).
    var path: String
    # Why the bundle was refused (`CA_BUNDLE`).
    var why: String

    # The base URL is not `scheme://host[:port]`.
    comptime BASE_URL: Int = 0
    # Plain http to an address that is not loopback.
    comptime PLAIN_HTTP_NOT_LOOPBACK: Int = 1
    # The CA bundle cannot be used.
    comptime CA_BUNDLE: Int = 2

    def __init__(out self, kind: Int, var text: String, var path: String, var why: String):
        self.kind = kind
        self.text = text^
        self.path = path^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.path == other.path
            and self.why == other.why
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the refusal."""
        if self.kind == Self.BASE_URL:
            writer.write("the base URL must be scheme://host[:port] with no path, user, query or fragment")
        elif self.kind == Self.PLAIN_HTTP_NOT_LOOPBACK:
            writer.write("plain http is accepted for a loopback address only, not ", self.text)
        else:
            writer.write(self.path, ": ", self.why)


def _base_url() -> SetupError:
    return SetupError(SetupError.BASE_URL, String(), String(), String())


# --- the address -------------------------------------------------------------------------


def _port(text: String) -> Bool:
    """Whether `text` is a port: one to five digits, at most 65535."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 5:
        return False
    var n = 0
    for b in bytes:
        if b < 0x30 or b > 0x39:
            return False
        n = n * 10 + Int(b - 0x30)
    return n <= 65535


def _v4(text: String) -> Optional[List[Int]]:
    """The four numbers of an IPv4 address in dotted form, as Rust reads one:
    each of one to three digits, no leading zero, at most 255."""
    var parts = text.split(".")
    if len(parts) != 4:
        return None
    var found = List[Int]()
    for part in parts:
        var bytes = part.as_bytes()
        if len(bytes) < 1 or len(bytes) > 3 or (len(bytes) > 1 and bytes[0] == 0x30):
            return None
        var n = 0
        for b in bytes:
            if b < 0x30 or b > 0x39:
                return None
            n = n * 10 + Int(b - 0x30)
        if n > 255:
            return None
        found.append(n)
    return found^


def _hex_group(text: String) -> Int:
    """The value of a group of one to four hex digits, or -1."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 4:
        return -1
    var n = 0
    for b in bytes:
        var digit = -1
        if b >= 0x30 and b <= 0x39:
            digit = Int(b - 0x30)
        elif b >= 0x61 and b <= 0x66:
            digit = Int(b - 0x61) + 10
        elif b >= 0x41 and b <= 0x46:
            digit = Int(b - 0x41) + 10
        if digit < 0:
            return -1
        n = n * 16 + digit
    return n


def _groups(text: String) -> Optional[List[Int]]:
    """The 16-bit groups written by `text`, a run of colon separated hex
    groups that may end in an IPv4 address; none when it is not one."""
    var found = List[Int]()
    if text.byte_length() == 0:
        return found^
    var parts = text.split(":")
    for i in range(len(parts)):
        var part = String(parts[i])
        if i == len(parts) - 1 and part.find(".").or_else(-1) >= 0:
            var v4 = _v4(part)
            if not v4:
                return None
            found.append(v4.value()[0] * 256 + v4.value()[1])
            found.append(v4.value()[2] * 256 + v4.value()[3])
            continue
        var group = _hex_group(part)
        if group < 0:
            return None
        found.append(group)
    return found^


def _is_v6_loopback(text: String) -> Bool:
    """Whether `text` is an IPv6 address, as Rust reads one, that is `::1`."""
    var halves = text.split("::")
    if len(halves) > 2:
        return False
    var found = List[Int]()
    if len(halves) == 1:
        var all = _groups(String(halves[0]))
        if not all or len(all.value()) != 8:
            return False
        found = all.take()
    else:
        var head = _groups(String(halves[0]))
        var tail = _groups(String(halves[1]))
        if not head or not tail or len(head.value()) + len(tail.value()) > 7:
            return False
        found = head.take()
        for _ in range(8 - len(found) - len(tail.value())):
            found.append(0)
        found.extend(tail.take())
    if len(found) != 8:
        return False
    for i in range(7):
        if found[i] != 0:
            return False
    return found[7] == 1


def _loopback(authority: String) -> Bool:
    """Whether `authority` is a loopback address: a socket address or an
    address, as Rust's `SocketAddr` and `IpAddr` read them, in `127.0.0.0/8`
    or `::1`. A name is not one, nor is `0.0.0.0`."""
    var bytes = authority.as_bytes()
    if len(bytes) > 0 and bytes[0] == 0x5B:
        var close = authority.find("]").or_else(-1)
        if close < 0 or close + 1 >= len(bytes) or bytes[close + 1] != 0x3A:
            return False
        if not _port(String(authority[byte = close + 2 : authority.byte_length()])):
            return False
        return _is_v6_loopback(String(authority[byte=1:close]))
    var colons = 0
    for b in bytes:
        if b == 0x3A:
            colons += 1
    if colons >= 2:
        return _is_v6_loopback(authority)
    var host = authority
    if colons == 1:
        var at = authority.find(":").or_else(-1)
        if not _port(String(authority[byte = at + 1 : authority.byte_length()])):
            return False
        host = String(authority[byte=0:at])
    var v4 = _v4(host)
    return Bool(v4) and v4.value()[0] == 127


struct ParsedBase(Copyable, Movable):
    """A base URL that was accepted."""

    # Whether the client speaks TLS.
    var https: Bool
    # `scheme://authority`, with no slash after it.
    var base: String

    def __init__(out self, https: Bool, var base: String):
        self.https = https
        self.base = base^


def parse_base(url: String) raises SetupError -> ParsedBase:
    """The scheme and the base of the URL `url`: `https://` or `http://`, one
    trailing `/` dropped, an authority that is not empty and holds no control
    character, space, `/`, `?`, `#`, `@` or `\\`. Plain http needs a loopback
    authority.

    Raises `SetupError`: `BASE_URL` for a text that is not `scheme://host[:port]`,
    `PLAIN_HTTP_NOT_LOOPBACK` (quoting the authority) for plain http to
    another address."""
    var https = False
    var rest = String()
    if url.startswith("https://"):
        https = True
        rest = String(url[byte = 8 : url.byte_length()])
    elif url.startswith("http://"):
        rest = String(url[byte = 7 : url.byte_length()])
    else:
        raise _base_url()
    var authority = rest
    if rest.endswith("/"):
        authority = String(rest[byte = 0 : rest.byte_length() - 1])
    if authority.byte_length() == 0:
        raise _base_url()
    for b in authority.as_bytes():
        if b < 0x20 or b == 0x7F or b == 0x20 or b == 0x2F or b == 0x3F or b == 0x23 or b == 0x40 or b == 0x5C:
            raise _base_url()
    if not https and not _loopback(authority):
        raise SetupError(SetupError.PLAIN_HTTP_NOT_LOOPBACK, authority, String(), String())
    var scheme = "https" if https else "http"
    return ParsedBase(https, String(scheme, "://", authority))


def _ca_reason(path: String, text: String) -> String:
    """What is wrong with the bundle at `path`, from komira's text
    (`TlsTrust: <path> cannot be read: <why>` or `TlsTrust: <path>: no
    certificate found`), as the words that follow `<path>: `."""
    var read = String(" cannot be read: ")
    var at = text.find(read).or_else(-1)
    if at >= 0:
        return String(text[byte = at + read.byte_length() : text.byte_length()])
    if text.endswith(": no certificate found"):
        return "no certificate found"
    return text


# --- the client --------------------------------------------------------------------------


struct _Answer(Movable):
    """The status, the wait asked for and the body of an answer."""

    var status: Int
    var retry_after: Optional[Int]
    var body: List[UInt8]

    def __init__(out self, status: Int, var retry_after: Optional[Int], var body: List[UInt8]):
        self.status = status
        self.retry_after = retry_after^
        self.body = body^


def _answer(var response: ClientResponse[BufferedResponseBody]) -> _Answer:
    var wait = Optional[Int]()
    var seconds = retry_after_seconds(response.headers)
    if seconds:
        wait = Optional[Int](Int(seconds.value()))
    return _Answer(Int(response.status), wait^, response.body.take_bytes())


struct HttpApi(LambdaApi, Copyable, Movable, Writable):
    """The Lambda Cloud API over HTTP: one blocking request per call, under the
    limit the client was built with. Written as `HttpApi { base: "<base>", .. }`,
    never with the key."""

    var _https: Bool
    var _base: String
    var _authorization: String
    var _limit_ms: Int
    var _trust: Optional[TlsTrust]

    def __init__(
        out self,
        https: Bool,
        var base: String,
        var authorization: String,
        limit_ms: Int,
        var trust: Optional[TlsTrust],
    ):
        self._https = https
        self._base = base^
        self._authorization = authorization^
        self._limit_ms = limit_ms
        self._trust = trust^

    @staticmethod
    def connect(
        base_url: String, key: ApiKey, ca_bundle: Optional[String], limit_ms: Int
    ) raises SetupError -> HttpApi:
        """A client for the API at `base_url` that sends `key` as a bearer
        token and bounds each call by `limit_ms` milliseconds. For `https` the
        client trusts the certificates in the PEM file `ca_bundle` or, with
        none, komira's bundled public roots; the bundle is read here, and
        never for plain http.

        Raises `SetupError` when the address or the bundle cannot be used."""
        var parsed = parse_base(base_url)
        var trust = Optional[TlsTrust]()
        if parsed.https:
            try:
                tls_init()
                if ca_bundle:
                    trust = Optional[TlsTrust](TlsTrust.from_pem_file(ca_bundle.value()))
                else:
                    trust = Optional[TlsTrust](TlsTrust.bundled())
            except e:
                var path = ca_bundle.value() if ca_bundle else String("the bundled public roots")
                raise SetupError(SetupError.CA_BUNDLE, String(), path, _ca_reason(path, String(e)))
        return HttpApi(parsed.https, parsed.base.copy(), key.authorization(), limit_ms, trust^)

    def base(self) -> String:
        """The base the client talks to: `http://host:port` or
        `https://host:port`."""
        return self._base

    def limit_ms(self) -> Int:
        """The most one call may take, in milliseconds."""
        return self._limit_ms

    def write_to(self, mut writer: Some[Writer]):
        """Writes the client's base address and nothing of its key."""
        writer.write("HttpApi { base: ", String('"', self._base, '"'), ", .. }")

    def _headers(self, post: Bool) raises -> HeaderMap:
        var headers = HeaderMap()
        headers.append(String("authorization"), self._authorization.copy())
        headers.append(String("accept"), String("application/json"))
        if post:
            headers.append(String("content-type"), String("application/json"))
        return headers^

    def _exchange(self, path: String, body: Optional[String]) raises -> _Answer:
        """One request: a GET, or a POST of `body`, on a fresh client."""
        var conn = _Conn(plain=KernelTcpConnector.new())
        if self._https:
            conn = _Conn(tls=_Tls(KernelTcpConnector.new(), self._trust.value().copy(), None, False))
        var config = HttpClientConfig.defaults()
        config.max_response_body_bytes = _ANSWER_LIMIT
        config.request_timeout_us = outbound_budget_us(self._limit_ms * 1000, OUTBOUND_CEILING_NONE)
        var client = HttpClient[_Conn](config, conn^)
        var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var url = Url.parse(self._base + String(_API) + path)
        if body:
            var request = build_request_with_body[BytesBody](
                HttpMethod.post(), url^, self._headers(True), BytesBody.from_str(body.value())
            )
            return _answer(client.send_buffered[_Rt, BytesBody](request^, reactor))
        var request = build_request_with_body[EmptyBody](HttpMethod.get(), url^, self._headers(False), EmptyBody.new())
        return _answer(client.send_buffered[_Rt, EmptyBody](request^, reactor))

    def _send(self, path: String, body: Optional[String]) raises ApiError -> String:
        """The text of the answer to a request, when it is a 2xx; else the
        error of the answer."""
        var answer: Optional[_Answer]
        try:
            answer = Optional[_Answer](self._exchange(path, body))
        except e:
            raise ApiError.Transport(cut(String(e), _QUOTED))
        var text = String(from_utf8_lossy=Span(answer.value().body))
        var status = answer.value().status
        if status >= 200 and status < 300:
            return text
        var parts = error_parts(text)
        if status == 429:
            raise ApiError.RateLimited(answer.value().retry_after.copy(), parts.request_id.copy())
        raise ApiError.Api(status, parts.code.copy(), parts.request_id.copy())

    def read_instances(self) raises ApiError -> List[Instance]:
        """`list_instances`."""
        return self.list_instances()

    def read_instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        """`instance_types`."""
        return self.instance_types()

    def instance_types(self) raises ApiError -> List[InstanceTypeOffer]:
        """`GET /api/v1/instance-types`."""
        return read_offers(self._send("/instance-types", None))

    def list_instances(self) raises ApiError -> List[Instance]:
        """`GET /api/v1/instances`."""
        return read_instances(self._send("/instances", None))

    def get_instance(self, id: InstanceId) raises ApiError -> Instance:
        """`GET /api/v1/instances/{id}`. An answer for another instance than
        the one asked for is `Malformed`."""
        var found = one_instance(self._send("/instances/" + id.as_str(), None))
        # A caller that terminates what it read must be sure it read the one it
        # asked for.
        if found.id != id:
            raise ApiError.Malformed("the answer is for another instance than the one asked for")
        return found^

    def terminate(self, id: InstanceId) raises ApiError -> List[InstanceId]:
        """`POST /api/v1/instance-operations/terminate` of one instance."""
        return terminated(self._send("/instance-operations/terminate", Optional[String](terminate_body(id))))

    def launch(self, request: LaunchRequest) raises ApiError -> List[InstanceId]:
        """`POST /api/v1/instance-operations/launch`: the ids the answer lists."""
        return launched(self._send("/instance-operations/launch", Optional[String](launch_body(request))))

    def list_firewall_rulesets(self) raises ApiError -> List[FirewallRuleset]:
        """`GET /api/v1/firewall-rulesets`."""
        return rulesets(self._send("/firewall-rulesets", None))

    def create_firewall_ruleset(self, region: String, name: String) raises ApiError -> FirewallRuleset:
        """`POST /api/v1/firewall-rulesets` of a ruleset with no rules."""
        return one_ruleset(self._send("/firewall-rulesets", Optional[String](ruleset_body(region, name))))

    def list_ssh_keys(self) raises ApiError -> List[SshKey]:
        """`GET /api/v1/ssh-keys`."""
        return keys(self._send("/ssh-keys", None))

    def create_ssh_key(self, name: String) raises ApiError -> SshKey:
        """`POST /api/v1/ssh-keys` of a name alone, which has the API make the
        pair."""
        return one_key(self._send("/ssh-keys", Optional[String](key_body(name))))
