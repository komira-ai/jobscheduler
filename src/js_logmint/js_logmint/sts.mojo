# =============================================================================
# sts.mojo: the production minter: one STS `AssumeRole` call per mint.
#
# The port of crates/js-logmint/src/sts.rs. The call is `POST {sts_endpoint}/` with the content type
# `application/x-www-form-urlencoded` and the body
# `Action=AssumeRole&Version=..&RoleArn=..&RoleSessionName=..&DurationSeconds=..&Policy=..`, every name and value
# percent-encoded, signed with AWS Signature Version 4 for the service `sts` in the endpoint's region with the mint key,
# by komira's `aws_core`. The session name is `js-` and the first 32 hex digits of the SHA-256 of the host's agent id
# (`host_segment`: an agent id may be longer than STS takes or hold characters it refuses), so the store's audit trail
# names the host.
#
# The answer is read by a small strict scanner, not an XML parser: the one `<Credentials>` element, and in it exactly one
# each of `AccessKeyId`, `SecretAccessKey`, `SessionToken` and `Expiration` (RFC 3339, read by komira's `datetime`), each
# a run of printable ASCII without `<` or `&`. A missing or malformed field, an `Expiration` less than
# `EXPIRY_MARGIN_SECS` from now, or a lifetime shorter than half of what was asked is a refused `MintError`: the minter
# never hands out a credential about to die. The credential's expiry is the answer's `Expiration`.
#
# What differs from the Rust crate: the transport is a trait of this package (`StsTransport`, whose production kind is
# `HttpStsTransport`) with the request and the answer as plain values; times are `UInt64` nanoseconds since the Unix
# epoch, read from a komira `Clock`; and a mint key komira's signer refuses (an empty secret, a key id with a space) is a
# refused `MintError` here, where Rust signs it and the STS answers 403.
# =============================================================================

from aws_core import AwsCredential, Header, SigV4SigningContext, sigv4_sign, uri_encode
from clock import Clock
from datetime import format_basic_datetime, parse_rfc3339

from ._rules import NS_PER_SEC, is_alnum
from .credential import Credential, MintRequest, Minter
from .endpoint import StsEndpoint
from .error import MintError, Refusal, TransportError, Unavailable
from .names import LogPrefix, RoleArn, host_segment
from .policy import policy

comptime STS_API_VERSION: String = "2011-06-15"
"""The version of the STS query API the call is made in: the identifier AWS defines for the API, which has the form of a
calendar date and must be sent exactly as AWS spells it."""

comptime EXPIRY_MARGIN_SECS: UInt64 = 60
"""The least time, in seconds, a minted credential must have left when it arrives."""

comptime _FORM = "application/x-www-form-urlencoded"
comptime _MAX_CODE_LEN = 64
comptime _MISSING = "the answer lacks a well-formed credential"
comptime _TOO_SHORT = "the credential expires within a minute or lives less than half of what was asked"
comptime _CANNOT_SIGN = "the mint key cannot sign a request"


@fieldwise_init
struct StsRequest(Copyable, Movable):
    """One request to the STS: the method, the full URL, the headers to send and the body."""

    var method: String
    """The method, `POST`."""
    var url: String
    """The URL."""
    var headers: List[Header]
    """The headers, in the order they are sent: their values are secrets (`authorization`, `x-amz-security-token`)."""
    var body: String
    """The body."""


@fieldwise_init
struct StsAnswer(Copyable, Movable):
    """What the STS answered: the status, whatever it is, and the body."""

    var status: Int
    """The HTTP status."""
    var body: List[UInt8]
    """The body."""


trait StsTransport(Movable, Deinitable):
    """One HTTP exchange with the STS. An implementation sends exactly one request, follows no redirect, and does not
    retry."""

    def send(mut self, request: StsRequest) raises TransportError -> StsAnswer:
        """Sends `request` and returns the answer, whatever its status. Raises a `TransportError` when no answer came."""
        ...


def _half_ns(ttl_secs: UInt64) -> UInt64:
    """Half of `ttl_secs` seconds in nanoseconds, exactly; at most what a `UInt64` holds."""
    if ttl_secs > UInt64.MAX // (NS_PER_SEC // 2):
        return UInt64.MAX
    return ttl_secs * (NS_PER_SEC // 2)


def _utf8(body: List[UInt8]) -> Optional[String]:
    """The text of `body`, or none when it is not UTF-8."""
    var text = String(from_utf8_lossy=Span(body))
    var bytes = text.as_bytes()
    if len(bytes) != len(body):
        return Optional[String]()
    for i in range(len(bytes)):
        if bytes[i] != body[i]:
            return Optional[String]()
    return Optional[String](text^)


def _error_code(body: List[UInt8]) -> String:
    """The `<Code>` of an STS error body when it is 1 to 64 ASCII letters and digits, and otherwise empty."""
    var text = String(from_utf8_lossy=Span(body))
    var open = text.find("<Code>").or_else(-1)
    if open < 0:
        return String("")
    var start = open + 6
    var end = text.find("</Code>", start).or_else(-1)
    if end < 0:
        return String("")
    var code = String(text[byte=start:end])
    var bytes = code.as_bytes()
    if len(bytes) > _MAX_CODE_LEN:
        return String("")
    for i in range(len(bytes)):
        if not is_alnum(bytes[i]):
            return String("")
    return code^


def _refusal(status: Int, body: List[UInt8]) -> MintError:
    """The error an answer other than 200 is, from its status and STS error code: a 400 `Throttling`, a 429 and a 5xx are
    unavailable, anything else is refused."""
    var code = _error_code(body)
    if (status == 400 and code == "Throttling") or status == 429 or (status >= 500 and status <= 599):
        return MintError.unavailable(Unavailable.status(status, code))
    return MintError.refused(Refusal.status(status, code))


def _element(text: String, name: String) -> Optional[String]:
    """What the one element `name` of `text` holds; none when `text` has none or more than one."""
    var open = "<" + name + ">"
    var close = "</" + name + ">"
    var at = text.find(open).or_else(-1)
    if at < 0:
        return Optional[String]()
    var rest = String(text[byte = at + open.byte_length() : text.byte_length()])
    var end = rest.find(close).or_else(-1)
    if end < 0:
        return Optional[String]()
    var after = String(rest[byte = end + close.byte_length() : rest.byte_length()])
    if after.find(open).or_else(-1) >= 0:
        return Optional[String]()
    return Optional[String](String(rest[byte=0:end]))


def _plain(value: String) -> Bool:
    """Whether `value` is a field's value the scanner takes: printable ASCII without `<` or `&`, at least one byte."""
    var bytes = value.as_bytes()
    if len(bytes) == 0:
        return False
    for i in range(len(bytes)):
        var b = bytes[i]
        if b <= UInt8(32) or b >= UInt8(127) or b == UInt8(ord("<")) or b == UInt8(ord("&")):
            return False
    return True


def _field(inner: String, name: String) -> Optional[String]:
    """The value of the one field `name` of `inner`, when it is plain."""
    var value = _element(inner, name)
    if value and _plain(value.value()):
        return value^
    return Optional[String]()


def _expires_ns(seconds: Int, nanos: Int) -> UInt64:
    """The instant `seconds` and `nanos` after the epoch in nanoseconds: 0 before the epoch, and at most what a `UInt64`
    holds."""
    if seconds < 0:
        return UInt64(0)
    var secs = UInt64(seconds)
    if secs > (UInt64.MAX - UInt64(nanos)) // NS_PER_SEC:
        return UInt64.MAX
    return secs * NS_PER_SEC + UInt64(nanos)


def _credential(body: List[UInt8]) -> Optional[Credential]:
    """The credential of a successful answer's body, or none when it lacks a well-formed one."""
    var text = _utf8(body)
    if not text:
        return Optional[Credential]()
    var inner = _element(text.value(), "Credentials")
    if not inner:
        return Optional[Credential]()
    var expiration = _field(inner.value(), "Expiration")
    var key_id = _field(inner.value(), "AccessKeyId")
    var secret = _field(inner.value(), "SecretAccessKey")
    var token = _field(inner.value(), "SessionToken")
    if not (expiration and key_id and secret and token):
        return Optional[Credential]()
    try:
        var at = parse_rfc3339(expiration.value(), truncate_fraction=True)
        return Optional[Credential](
            Credential(
                key_id.value(),
                secret.value(),
                Optional[String](token.value().copy()),
                _expires_ns(at.seconds, at.nanos),
            )
        )
    except _:
        return Optional[Credential]()


struct StsMinter[T: StsTransport, C: Clock](Minter, Movable, Writable):
    """The minter that calls the store's STS: one `AssumeRole` per mint, never retried."""

    var _transport: Self.T
    var _clock: Self.C
    var _endpoint: StsEndpoint
    var _role_arn: RoleArn
    var _key: Credential

    def __init__(
        out self,
        var transport: Self.T,
        var clock: Self.C,
        var endpoint: StsEndpoint,
        var role_arn: RoleArn,
        var key: Credential,
    ):
        """A minter that assumes `role_arn` at `endpoint` over `transport`, signing with the mint key `key` at the times
        `clock` reads."""
        self._transport = transport^
        self._clock = clock^
        self._endpoint = endpoint^
        self._role_arn = role_arn^
        self._key = key^

    def _request(self, request: MintRequest, prefix: LogPrefix) raises MintError -> StsRequest:
        """The signed `AssumeRole` request for `request`, whose session policy allows the host's own prefix `prefix`."""
        var body = (
            "Action=AssumeRole&Version="
            + uri_encode(STS_API_VERSION)
            + "&RoleArn="
            + uri_encode(self._role_arn.as_str())
            + "&RoleSessionName="
            + uri_encode(host_segment(request.host))
            + "&DurationSeconds="
            + uri_encode(String(request.ttl_secs))
            + "&Policy="
            + uri_encode(policy(request.bucket, prefix))
        )
        var headers = List[Header]()
        headers.append(Header(String("content-type"), String(_FORM)))
        headers.append(Header(String("host"), self._endpoint.host()))
        try:
            var date = format_basic_datetime(Int(self._clock.now_ns() // NS_PER_SEC))
            var token = String("")
            if self._key.session_token:
                token = self._key.session_token.value().copy()
            var context = SigV4SigningContext(
                AwsCredential(self._key.access_key_id.copy(), self._key.secret_access_key.copy(), token^),
                self._endpoint.region(),
                String("sts"),
                date,
            )
            var signed = sigv4_sign(String("POST"), String("/"), headers, body.as_bytes(), context)
            for ref added in signed.headers_to_add:
                headers.append(added.copy())
        except _:
            raise MintError.refused(Refusal.answer(_CANNOT_SIGN))
        return StsRequest(String("POST"), self._endpoint.url(), headers^, body^)

    def mint(mut self, request: MintRequest) raises MintError -> Credential:
        """A credential for `request`'s host from one signed `AssumeRole` call. Raises an unavailable `MintError` for a
        transport failure, a 400 `Throttling`, a 429 or a 5xx, and a refused one for any other status, an answer without a
        well-formed credential, and a credential that expires within a minute or lives less than half of what was asked."""
        var prefix = request.host_prefix()
        var call = self._request(request, prefix)
        var answer: StsAnswer
        try:
            answer = self._transport.send(call)
        except failure:
            raise MintError.unavailable(Unavailable.transport(failure))
        if answer.status != 200:
            raise _refusal(answer.status, answer.body)
        var found = _credential(answer.body)
        if not found:
            raise MintError.refused(Refusal.answer(_MISSING))
        var credential = found.take()
        var now = self._clock.now_ns()
        var left = UInt64(0)
        if credential.expires_at_ns > now:
            left = credential.expires_at_ns - now
        if left < EXPIRY_MARGIN_SECS * NS_PER_SEC or left < _half_ns(request.ttl_secs):
            raise MintError.refused(Refusal.answer(_TOO_SHORT))
        return credential^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the endpoint, the role and the mint key's id: never the key's secret or token."""
        writer.write(
            "StsMinter { endpoint: ",
            self._endpoint,
            ", role_arn: ",
            self._role_arn.as_str(),
            ", key: ",
            self._key,
            ", .. }",
        )
