# =============================================================================
# script.mojo: the support module of the tests of the real client: a transport
# that answers from a script and keeps what it was sent, a wall clock a test
# moves, a client over both with fixed keys, and the readers of a request.
#
# The port of `tests/http/script.rs` of the Rust crate js-provider-ec2. It is
# part of the package, as `rig.mojo` is, because a Mojo test program cannot
# import another test program. A `Script` and a `WallClock` are handles: a copy
# is the same script and the same time.
# =============================================================================

from std.memory import ArcPointer

from aws_core import AwsClock, AwsHttpTransport, CredentialHttpRequest, HttpResult
from json import JsonValue, parse_json_value
from sync import SpinMutex

from .credential import Credentials, StaticKeys
from .http_api import HttpEc2
from .launch import Tag
from .model import Region

# The key id of the fixed keys.
comptime KEY_ID: String = "AKIAEXAMPLE"

# The secret of the fixed keys.
comptime SECRET: String = "example-secret-access-key"

# The session token of the fixed keys.
comptime SESSION: String = "example-session-token"

# The region of the client.
comptime REGION: String = "region-a"

# The address of the instance metadata service.
comptime IMDS: String = "http://169.254.169.254"

# The seconds since the epoch of the fixed clock: 2026-11-05 01:01:01 UTC.
comptime NOW_SECONDS: Int = 1_793_836_800 + 3_661

# The directory of the documented answers.
comptime _FIXTURES: String = "src/js_provider_ec2/tests/fixtures/api/"


struct Answer(Copyable, Movable):
    """What the transport answers to one request: a status and a body, or a
    failure."""

    # Whether the transport fails with `text` instead of answering.
    var fails_with: Optional[String]
    var code: Int
    var payload: List[UInt8]

    def __init__(out self, code: Int, var payload: List[UInt8], var fails_with: Optional[String]):
        self.code = code
        self.payload = payload^
        self.fails_with = fails_with^

    @staticmethod
    def ok(body: String) -> Self:
        """An answer with status 200 and the text `body`."""
        return Self.status(200, body)

    @staticmethod
    def status(code: Int, body: String) -> Self:
        """An answer with status `code` and the text `body`."""
        var bytes = List[UInt8]()
        bytes.extend(Span(body.as_bytes()))
        return Self(code, bytes^, Optional[String]())

    @staticmethod
    def bytes(code: Int, var body: List[UInt8]) -> Self:
        """An answer with status `code` and the bytes `body`."""
        return Self(code, body^, Optional[String]())

    @staticmethod
    def fails(text: String) -> Self:
        """No answer: the transport raises `text`."""
        return Self(0, List[UInt8](), Optional[String](text))

    @staticmethod
    def timeout() -> Self:
        """No answer: the transport raises a timeout."""
        return Self.fails("HttpError[TIMEOUT]: request timed out")


struct _ScriptState(Movable):
    var mutex: SpinMutex
    var answers: List[Answer]
    var next: Int
    var sent: List[CredentialHttpRequest]

    def __init__(out self, var answers: List[Answer]):
        self.mutex = SpinMutex()
        self.answers = answers^
        self.next = 0
        self.sent = List[CredentialHttpRequest]()


struct Script(AwsHttpTransport, Copyable, Movable):
    """A transport that gives its answers in order and keeps every request it
    was sent."""

    var _state: ArcPointer[_ScriptState]

    def __init__(out self, answers: List[Answer]):
        self._state = ArcPointer[_ScriptState](_ScriptState(answers.copy()))

    def sent(self) -> List[CredentialHttpRequest]:
        """Every request sent so far, in order."""
        ref state = self._state[]
        state.mutex.lock()
        var out = state.sent.copy()
        state.mutex.unlock()
        return out^

    def left(self) -> Int:
        """The answers not yet given."""
        ref state = self._state[]
        state.mutex.lock()
        var n = len(state.answers) - state.next
        state.mutex.unlock()
        return n

    def push(self, var answers: List[Answer]):
        """Adds answers at the end of the script."""
        ref state = self._state[]
        state.mutex.lock()
        for answer in answers:
            state.answers.append(answer.copy())
        state.mutex.unlock()

    def send(mut self, req: CredentialHttpRequest) raises -> HttpResult:
        ref state = self._state[]
        state.mutex.lock()
        state.sent.append(req.copy())
        if state.next >= len(state.answers):
            state.mutex.unlock()
            raise Error("the script has no answer for a request")
        var answer = state.answers[state.next].copy()
        state.next += 1
        state.mutex.unlock()
        if answer.fails_with:
            raise Error(answer.fails_with.value())
        return HttpResult(answer.code, answer.payload.copy())


struct _Time(Movable):
    var mutex: SpinMutex
    var seconds: Int

    def __init__(out self, seconds: Int):
        self.mutex = SpinMutex()
        self.seconds = seconds


struct WallClock(AwsClock, Copyable, Movable, Deinitable):
    """A wall clock a test moves: a copy reads the same time."""

    var _time: ArcPointer[_Time]

    def __init__(out self, seconds: Int):
        self._time = ArcPointer[_Time](_Time(seconds))

    @staticmethod
    def fixed() -> Self:
        """A clock at `NOW_SECONDS`."""
        return Self(NOW_SECONDS)

    def advance(self, seconds: Int):
        """Moves the clock on by `seconds`."""
        ref time = self._time[]
        time.mutex.lock()
        time.seconds += seconds
        time.mutex.unlock()

    def now_unix_seconds(mut self) -> Int:
        ref time = self._time[]
        time.mutex.lock()
        var now = time.seconds
        time.mutex.unlock()
        return now


struct Client(Movable):
    """A client over a script and a clock."""

    var api: HttpEc2[Script, WallClock]
    var script: Script
    var clock: WallClock

    def __init__(out self, var api: HttpEc2[Script, WallClock], var script: Script, var clock: WallClock):
        self.api = api^
        self.script = script^
        self.clock = clock^


def client_over(var credentials: Credentials, answers: List[Answer], clock: WallClock) raises -> Client:
    """A client of region `REGION` with `credentials` and `clock`, over a script
    of `answers`."""
    var script = Script(answers)
    var api = HttpEc2[Script, WallClock].new(Region.new(REGION), credentials^, script.copy(), clock.copy())
    return Client(api^, script^, clock.copy())


def client_in(region: String, answers: List[Answer]) raises -> Client:
    """A client of `region` with the fixed keys and the fixed clock, over a
    script of `answers`."""
    var script = Script(answers)
    var clock = WallClock.fixed()
    var keys = StaticKeys.new(KEY_ID, SECRET, Optional[String](SESSION))
    var api = HttpEc2[Script, WallClock].new(Region.new(region), Credentials.Keys(keys^), script.copy(), clock.copy())
    return Client(api^, script^, clock^)


def client(answers: List[Answer]) raises -> Client:
    """A client of `REGION` with the fixed keys and the fixed clock, over a
    script of `answers`."""
    return client_in(REGION, answers)


# --- the readers of a request -------------------------------------------------


def url_of(request: CredentialHttpRequest) -> String:
    """`scheme://host[:port]target`, the port left out when it is the scheme's
    own."""
    var out = request.scheme + "://" + request.host
    var own = (request.scheme == "http" and request.port == 80) or (request.scheme == "https" and request.port == 443)
    if not own:
        out += ":" + String(request.port)
    return out + request.target


def header_of(request: CredentialHttpRequest, name: String) -> Optional[String]:
    """The value of the first header called `name`, matched without regard to
    case."""
    var wanted = name.lower()
    for i in range(len(request.headers)):
        if request.headers[i].name.lower() == wanted:
            return Optional[String](request.headers[i].value)
    return Optional[String]()


def body_text(request: CredentialHttpRequest) -> String:
    """The body as text."""
    return String(from_utf8_lossy=Span(request.body))


def _nibble(b: UInt8) -> Int:
    if b >= 0x30 and b <= 0x39:
        return Int(b - 0x30)
    if b >= 0x41 and b <= 0x46:
        return Int(b - 0x41) + 10
    if b >= 0x61 and b <= 0x66:
        return Int(b - 0x61) + 10
    return -1


def _unescape(text: String) -> String:
    """`text` with its `%XX` escapes undone."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var at = 0
    while at < len(bytes):
        if bytes[at] == 0x25 and at + 2 < len(bytes) and _nibble(bytes[at + 1]) >= 0 and _nibble(bytes[at + 2]) >= 0:
            out.append(UInt8(_nibble(bytes[at + 1]) * 16 + _nibble(bytes[at + 2])))
            at += 3
        else:
            out.append(bytes[at])
            at += 1
    return String(from_utf8_lossy=Span(out))


def form(request: CredentialHttpRequest) -> List[Tag]:
    """The parameters of a form request, decoded, in the order sent."""
    var out = List[Tag]()
    for pair in body_text(request).split("&"):
        var text = String(pair)
        var eq = text.find("=").or_else(-1)
        if eq < 0:
            continue
        out.append(Tag(_unescape(String(text[byte=:eq])), _unescape(String(text[byte = eq + 1 :]))))
    return out^


def param(request: CredentialHttpRequest, name: String) -> Optional[String]:
    """The value of the first parameter `name` of a form request."""
    for pair in form(request):
        if pair.key == name:
            return Optional[String](pair.value)
    return Optional[String]()


def has_param(request: CredentialHttpRequest, name: String) -> Bool:
    """Whether a form request has the parameter `name`."""
    return Bool(param(request, name))


def param_is(request: CredentialHttpRequest, name: String, value: String) -> Bool:
    """Whether a form request has the parameter `name` with `value`."""
    var found = param(request, name)
    return Bool(found) and found.value() == value


def signed_headers(request: CredentialHttpRequest) -> List[String]:
    """The names of the headers a request was signed with."""
    var out = List[String]()
    var authorization = header_of(request, "authorization")
    if not authorization:
        return out^
    var text = authorization.value()
    var at = text.find("SignedHeaders=").or_else(-1)
    if at < 0:
        return out^
    var rest = String(text[byte = at + 14 :])
    var end = rest.find(",").or_else(-1)
    if end >= 0:
        var head = String(rest[byte=:end])
        rest = head^
    for name in rest.split(";"):
        out.append(String(name))
    return out^


def json_body(request: CredentialHttpRequest) raises -> JsonValue:
    """The body of a JSON request."""
    return parse_json_value(body_text(request))


def xml(root: String, body: String) -> String:
    """An XML answer: `body` inside the root element `root`, after the
    declaration and a request id of zeros."""
    return (
        '<?xml version="1.0" encoding="UTF-8"?>\n<'
        + root
        + ">\n<requestId>00000000-0000-0000-0000-000000000000</requestId>\n"
        + body
        + "\n</"
        + root
        + ">"
    )


def fixture(name: String) raises -> String:
    """The text of the documented answer `name` (under tests/fixtures/api)."""
    with open(_FIXTURES + name, "r") as f:
        return f.read()


def ok_fixture(name: String) raises -> Answer:
    """An answer with status 200 and the text of the fixture `name`."""
    return Answer.ok(fixture(name))


def failing_fixture(status: Int, name: String) raises -> Answer:
    """An answer with status `status` and the text of the fixture `name`."""
    return Answer.status(status, fixture(name))
