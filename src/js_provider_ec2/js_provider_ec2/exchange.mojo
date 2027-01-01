# =============================================================================
# exchange.mojo: what every call of the real client shares: one signed request
# over a transport, the error an answer or a failure of the transport is, the
# form an EC2 request is written as, and the walk over the pages of a list.
#
# The port of the common part of `http.rs` of the Rust crate js-provider-ec2.
#
# Endpoints. EC2 is `https://ec2.<region>.amazonaws.com/` (the Query protocol:
# a form-encoded POST, XML answers, signed for the service `ec2`). The Pricing
# API is `https://api.pricing.us-east-1.amazonaws.com/` and Service Quotas
# `https://servicequotas.<region>.amazonaws.com/` (JSON 1.1, the operation named
# in the `x-amz-target` header). They are the cloud's public endpoint patterns.
# A client built with an address of its own (a test's) sends every request there.
#
# Answers. A failure is told by the cloud's error code (the `Code` of an XML
# answer, the `__type` of a JSON one) and by nothing else; the cloud's message is
# never kept. An error answer with no code is `Unreadable`, a transport that
# timed out is `Timeout` and any other transport failure is `Transport`, in this
# package's words (`the request failed (<KIND>)`), never the transport's text.
#
# Retries. None: a call is made once and the caller decides. What differs from
# Rust: one lock covers the transport, the clock and the cached role credential
# of a client and is held for the length of a call, so the calls of a client
# run one after the other (they did in Rust, where the provider is the only
# caller). The lock is a `SpinMutex` (komira has no parking mutex), so a
# second thread that waits on a call in flight spins for its length.
# =============================================================================

from std.memory import ArcPointer

from aws_core import (
    AwsClock,
    AwsCredential,
    AwsEndpoint,
    AwsHttpTransport,
    CredentialHttpRequest,
    Header,
    HttpResult,
    build_sigv4_signed_request,
)
from json import JsonValue, parse_json_value
from sync import SpinMutex
from xml import XmlNode

from .credential import Credentials, RoleCredential, fetch_role
from .error import ApiError
from .model import Region
from .reading import find_text, parse_document, text_at, utf8_of

# The version of the EC2 Query API every form request names, as the cloud spells
# it (a protocol constant, the same one js-provider-ec2's EC2_API_VERSION names).
comptime EC2_API_VERSION: String = "2016-11-15"

# The content type of an EC2 request.
comptime FORM: StaticString = "application/x-www-form-urlencoded; charset=utf-8"

# The content type of a Pricing or Service Quotas request.
comptime JSON_TYPE: StaticString = "application/x-amz-json-1.1"

# The region the Pricing API is asked in.
comptime PRICING_REGION: StaticString = "us-east-1"


def _hex(n: UInt8) -> UInt8:
    if n < 10:
        return 0x30 + n
    return 0x41 + (n - 10)


def percent_encode(text: String) -> String:
    """`text` with every byte but the unreserved ones (`A-Z a-z 0-9 - _ . ~`)
    written as `%XX`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        var keep = (
            (b >= 0x41 and b <= 0x5A)
            or (b >= 0x61 and b <= 0x7A)
            or (b >= 0x30 and b <= 0x39)
            or b == 0x2D
            or b == 0x5F
            or b == 0x2E
            or b == 0x7E
        )
        if keep:
            out.append(b)
        else:
            out.append(0x25)
            out.append(_hex(b >> 4))
            out.append(_hex(b & 0x0F))
    return String(from_utf8_lossy=Span(out))


struct Form(Copyable, Movable):
    """The parameters of an EC2 Query request, in the order they are sent."""

    var _names: List[String]
    var _values: List[String]

    def __init__(out self, action: String):
        """A request of `action`, with the version of the protocol."""
        self._names = List[String]()
        self._values = List[String]()
        self.add("Action", action)
        self.add("Version", EC2_API_VERSION)

    def add(mut self, key: String, value: String):
        """Adds the parameter `key` with `value`."""
        self._names.append(key)
        self._values.append(value)

    def add_if(mut self, key: String, value: Optional[String]):
        """Adds the parameter `key` when there is a value."""
        if value:
            self.add(key, value.value())

    def body(self) -> List[UInt8]:
        """The form as the body of a request: the names and values
        percent-encoded."""
        var text = String()
        for i in range(len(self._names)):
            if i > 0:
                text += "&"
            text += percent_encode(self._names[i]) + "=" + percent_encode(self._values[i])
        var out = List[UInt8]()
        out.extend(Span(text.as_bytes()))
        return out^


struct Pager(Movable):
    """The walk over the pages of one list: the token of the page being read."""

    var token: Optional[String]

    def __init__(out self):
        self.token = Optional[String]()

    def next(mut self, token: Optional[String]) raises ApiError -> Bool:
        """Takes the token of the page just read; true when there is another
        page to read. Raises `Incomplete` when the cloud answers the token it
        was just given: the walk never ends short in silence."""
        if not token:
            return False
        if self.token and self.token.value() == token.value():
            raise ApiError.Incomplete()
        self.token = token.copy()
        return True


def next_token(ref answer: XmlNode) -> Optional[String]:
    """The token of the next page of an EC2 answer, when it has one."""
    var token = text_at(answer, "nextToken")
    if token and token.value().byte_length() > 0:
        return token
    return Optional[String]()


def _transport_error(text: String) -> ApiError:
    """The error a failed exchange is, from the failure text of the transport
    (`HttpError[<KIND>]: ...`)."""
    var open = text.find("HttpError[").or_else(-1)
    if open >= 0:
        var start = open + 10
        var close = text.find("]", start).or_else(-1)
        if close >= 0:
            var kind = String(text[byte=start:close])
            if kind == "TIMEOUT" or kind == "CONNECT_TIMEOUT":
                return ApiError.Timeout()
            return ApiError.Transport("the request failed (" + kind + ")")
    return ApiError.Transport("the request failed")


def _json_code(body: List[UInt8]) -> Optional[String]:
    """The code of a JSON error answer: the `__type` after its last `#`."""
    var text = utf8_of(body)
    if not text:
        return Optional[String]()
    try:
        var answer = parse_json_value(text.value())
        var kind = answer.get("__type").as_string()
        var hash = kind.rfind("#").or_else(-1)
        if hash >= 0:
            return Optional[String](String(kind[byte = hash + 1 :]))
        return Optional[String](kind)
    except:
        return Optional[String]()


def _xml_code(body: List[UInt8]) -> Optional[String]:
    """The `Code` of an XML error answer (`Response/Errors/Error/Code`, or the
    `Error/Code` of an `ErrorResponse`)."""
    try:
        var root = parse_document(body)
        return find_text(root, "Code")
    except:
        return Optional[String]()


def _refusal(status: Int, body: List[UInt8], json: Bool) -> ApiError:
    """The error an answer that is not a success is: the cloud's error code when
    the body names one, else an unreadable answer. The message of the answer is
    never kept."""
    var code = _json_code(body) if json else _xml_code(body)
    if code and code.value().byte_length() > 0:
        return ApiError.answered(code.value())
    return ApiError.Unreadable("an error answer with no code (HTTP " + String(status) + ")")


struct _State[X: AwsHttpTransport, K: AwsClock & Movable & Deinitable](Movable):
    """What the calls of a client share: the transport, the clock and the role
    credential last fetched, behind one lock."""

    var mutex: SpinMutex
    var transport: Self.X
    var clock: Self.K
    var role: Optional[RoleCredential]

    def __init__(out self, var transport: Self.X, var clock: Self.K):
        self.mutex = SpinMutex()
        self.transport = transport^
        self.clock = clock^
        self.role = Optional[RoleCredential]()


def _credential[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](credentials: Credentials, mut state: _State[X, K]) raises ApiError -> AwsCredential:
    """The credential to sign with now: the given key, or the role credential
    kept while it has more than five minutes to live, else a new one."""
    if credentials.is_keys():
        return credentials.keys().value().credential()
    var now = state.clock.now_unix_seconds()
    if state.role and state.role.value().is_kept(now):
        return state.role.value().credential.copy()
    var fetched = fetch_role(state.transport)
    if not fetched:
        raise ApiError.NoCredential()
    state.role = fetched.copy()
    return fetched.value().credential.copy()


def _endpoint(base: Optional[AwsEndpoint], host: String) raises ApiError -> AwsEndpoint:
    """Where a request for `host` goes: the address the client was given, else
    the cloud's own."""
    if base:
        return base.value().copy()
    try:
        return AwsEndpoint.https(host)
    except:
        raise ApiError.Transport("the request cannot be addressed")


def _run[
    X: AwsHttpTransport, K: AwsClock & Movable & Deinitable
](
    credentials: Credentials,
    base: Optional[AwsEndpoint],
    mut state: _State[X, K],
    host: String,
    region: String,
    service: String,
    content_type: String,
    extra: List[Header],
    body: List[UInt8],
    json: Bool,
) raises ApiError -> List[UInt8]:
    """One signed request over the state's transport: the body of the answer
    when it is a success."""
    var credential = _credential(credentials, state)
    var endpoint = _endpoint(base, host)
    var request: CredentialHttpRequest
    try:
        request = build_sigv4_signed_request(
            "POST", credential, region, service, endpoint, "/", content_type, Span(body), extra, state.clock
        )
    except:
        raise ApiError.Transport("the request cannot be signed")
    var answer: HttpResult
    try:
        answer = state.transport.send(request)
    except e:
        raise _transport_error(String(e))
    if answer.status >= 200 and answer.status < 300:
        return answer.body.copy()
    raise _refusal(answer.status, answer.body, json)


struct Exchange[X: AwsHttpTransport, K: AwsClock & Movable & Deinitable](Copyable, Movable):
    """The signed requests of a client of one region over a transport. A copy
    shares the transport, the clock and the credential cache."""

    var region: Region
    var _credentials: Credentials
    var _base: Optional[AwsEndpoint]
    var _state: ArcPointer[_State[Self.X, Self.K]]

    def __init__(
        out self,
        var region: Region,
        var credentials: Credentials,
        var base: Optional[AwsEndpoint],
        var transport: Self.X,
        var clock: Self.K,
    ):
        self.region = region^
        self._credentials = credentials^
        self._base = base^
        self._state = ArcPointer[_State[Self.X, Self.K]](_State[Self.X, Self.K](transport^, clock^))

    def now_seconds(self) -> Int:
        """The clock's time, in seconds since the Unix epoch."""
        ref state = self._state[]
        state.mutex.lock()
        var now = state.clock.now_unix_seconds()
        state.mutex.unlock()
        return now

    def send(
        self,
        host: String,
        region: String,
        service: String,
        content_type: String,
        extra: List[Header],
        body: List[UInt8],
        json: Bool,
    ) raises ApiError -> List[UInt8]:
        """One signed POST to `host` (signed for `region` and `service`) with
        `extra` headers and `body`: the body of the answer when it is a
        success."""
        ref state = self._state[]
        state.mutex.lock()
        try:
            var out = _run(self._credentials, self._base, state, host, region, service, content_type, extra, body, json)
            state.mutex.unlock()
            return out^
        except e:
            state.mutex.unlock()
            raise e^

    def ec2(self, region: String, form: Form) raises ApiError -> List[UInt8]:
        """An EC2 call in `region`: the body of the answer."""
        return self.send(
            "ec2." + region + ".amazonaws.com", region, "ec2", String(FORM), List[Header](), form.body(), False
        )

    def query(self, region: String, form: Form) raises ApiError -> XmlNode:
        """An EC2 call in `region` whose answer is XML: the root element."""
        return parse_document(self.ec2(region, form))

    def json(self, host: String, region: String, service: String, operation: String, body: JsonValue) raises ApiError -> JsonValue:
        """A JSON call of `operation` to `host`: the answer."""
        var extra = List[Header]()
        extra.append(Header("x-amz-target", operation))
        var bytes = List[UInt8]()
        bytes.extend(Span(body.serialize().as_bytes()))
        var answer = self.send(host, region, service, String(JSON_TYPE), extra, bytes, True)
        var text = utf8_of(answer)
        if not text:
            raise ApiError.Unreadable("the answer is not JSON")
        try:
            return parse_json_value(text.value())
        except:
            raise ApiError.Unreadable("the answer is not JSON")
