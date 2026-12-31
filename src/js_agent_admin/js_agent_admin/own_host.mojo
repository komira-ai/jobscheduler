# =============================================================================
# own_host.mojo: the lease server's own-host routes and their client.
#
# The port of crates/js-agent/src/own_host.rs. A host reads itself (`GET
# /v1/hosts/<id>`), cordons itself (`POST /v1/hosts/<id>:cordon`, with a lease
# length in seconds, and with a holder when the verb names one) and lifts the
# cordon (`POST /v1/hosts/<id>:uncordon`). `Lease` and `HeldLease` are the
# routes as a trait, `HttpLease` the client over the agent's transport (the
# host's certificate presented in TLS), and `LeaseError` the four ways a call
# fails: the server has not heard the host, it refused with a code, it could
# not be reached, or its answer is not a host reading.
#
# Differences from Rust: a request limit is counted in whole milliseconds, the
# transport's unit, so the smallest limit is 1 ms; `HttpLease` has no token
# client (`over`), which the agent never uses.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from http_client import HeaderMap, Url, build_get_request
from json import JsonValue

from js_agent_core.transport import Answer, HttpTransport, REQUEST_LIMIT_MS, body_of
from js_client import JobError
from js_types import CordonHolder
from js_wire.codec import (
    DecodeError,
    begin_object,
    def_bool,
    end_object,
    expect_object,
    opt_string,
    opt_u64,
    opt_value,
    put_bool,
    put_string,
    put_u64,
    req_bool,
    req_string,
    req_u64,
    text_of,
)
from js_wire.run_result import Taint

comptime _Rt = BlockingRuntime[NoopSink]

comptime MAX_CORDON_SECS: UInt64 = 3600
"""The longest lease a cordon request asks for, in seconds: the server refuses
a longer one."""

comptime MAX_REQUEST_LIMIT_MS: UInt64 = 3_600_000
"""The longest time one request may be given, in milliseconds."""


def _duration_text(ms: UInt64) -> String:
    """`ms` as Rust writes a `Duration` with `{:?}`: `0ns`, `500ms`, `7200s`,
    `3600.5s`, `3600.001s`."""
    if ms == 0:
        return String("0ns")
    if ms < 1000:
        return String(ms) + "ms"
    var whole = ms // 1000
    var frac = ms % 1000
    if frac == 0:
        return String(whole) + "s"
    var digits = String(frac)
    while digits.byte_length() < 3:
        var joined = "0" + digits
        digits = joined^
    while digits.endswith("0"):
        var shorter = String(digits[byte=0 : digits.byte_length() - 1])
        digits = shorter^
    return String(whole) + "." + digits + "s"


struct RequestLimitOutOfRange(Copyable, Movable, Writable):
    """A request limit of zero or more than an hour."""

    var millis: UInt64
    """The limit that was asked for, in milliseconds."""

    def __init__(out self, millis: UInt64):
        """The refusal of `millis`."""
        self.millis = millis

    def write_to(self, mut writer: Some[Writer]):
        """Writes the range and the value given."""
        writer.write(
            "a request limit must be more than zero and at most ",
            _duration_text(MAX_REQUEST_LIMIT_MS),
            ", not ",
            _duration_text(self.millis),
        )


struct RequestLimit(Copyable, Movable, Equatable):
    """How long one request to the lease server may take, connect and TLS
    included: more than zero and at most an hour."""

    var _ms: UInt64

    def __init__(out self, *, _ms: UInt64):
        """The limit of `_ms`; `new` checks the range."""
        self._ms = _ms

    @staticmethod
    def new(ms: UInt64) raises RequestLimitOutOfRange -> RequestLimit:
        """The limit of `ms` milliseconds; refused when it is zero or past an
        hour."""
        if ms == 0 or ms > MAX_REQUEST_LIMIT_MS:
            raise RequestLimitOutOfRange(ms)
        return RequestLimit(_ms=ms)

    @staticmethod
    def default() -> RequestLimit:
        """The limit the agent's own requests have."""
        return RequestLimit(_ms=REQUEST_LIMIT_MS)

    def millis(self) -> UInt64:
        """The limit in milliseconds."""
        return self._ms

    def __eq__(self, other: Self) -> Bool:
        return self._ms == other._ms

    def __ne__(self, other: Self) -> Bool:
        return self._ms != other._ms


struct CordonView(Copyable, Movable):
    """A cordon as the server reports it."""

    var expires_at_ms: UInt64
    """When the cordon ends, in milliseconds since the Unix epoch."""
    var expires_in_ms: Optional[UInt64]
    """The time left, when the server says."""
    var holder: Optional[String]
    """Who holds the cordon; none for a request that named no holder."""

    def __init__(out self, expires_at_ms: UInt64, var expires_in_ms: Optional[UInt64], var holder: Optional[String]):
        """A cordon of the given parts."""
        self.expires_at_ms = expires_at_ms
        self.expires_in_ms = expires_in_ms^
        self.holder = holder^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> CordonView:
        """The cordon of the object `{"expires_at_ms"}` with the optional
        `expires_in_ms` and `holder`."""
        expect_object(v, "cordon")
        return CordonView(req_u64(v, "expires_at_ms"), opt_u64(v, "expires_in_ms"), opt_string(v, "holder"))


struct HostReading(Copyable, Movable):
    """What the server says of one host."""

    var id: String
    """The host's id."""
    var state: String
    """The host's state (`live`, ...)."""
    var epoch: UInt64
    """The host's epoch."""
    var session_started_ms: Optional[UInt64]
    """When the agent's session began, when the server says."""
    var leases: UInt64
    """The number of leases the host holds."""
    var lease: Optional[String]
    """The lease the host is running, when it runs one."""
    var releasing: Bool
    """Whether the host is giving a lease back."""
    var mark: Optional[String]
    """Why the host is set aside, when it is."""
    var cordon: Optional[CordonView]
    """The cordon in force, when there is one."""
    var taint: Optional[Taint]
    """The taint the host reported, when it did."""
    var agent_version: Optional[String]
    """The agent's version, when the server says."""
    var runtime: Optional[String]
    """The container runtime the agent uses, when the server says."""

    def __init__(out self, var id: String):
        """A live host of epoch 1 that holds nothing and is set aside by
        nothing."""
        self.id = id^
        self.state = String("live")
        self.epoch = 1
        self.session_started_ms = None
        self.leases = 0
        self.lease = None
        self.releasing = False
        self.mark = None
        self.cordon = None
        self.taint = None
        self.agent_version = None
        self.runtime = None

    @staticmethod
    def new(id: String) -> HostReading:
        """A live host of epoch 1 that holds nothing and is set aside by
        nothing."""
        return HostReading(id.copy())

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> HostReading:
        """The reading of the object that has `id`, `state`, `epoch`, `leases`
        and `releasing`, and the optional rest."""
        expect_object(v, "host")
        var reading = HostReading(req_string(v, "id"))
        reading.state = req_string(v, "state")
        reading.epoch = req_u64(v, "epoch")
        reading.session_started_ms = opt_u64(v, "session_started_ms")
        reading.leases = req_u64(v, "leases")
        reading.lease = opt_string(v, "lease")
        reading.releasing = req_bool(v, "releasing")
        reading.mark = opt_string(v, "mark")
        var cordon = opt_value(v, "cordon")
        if cordon:
            reading.cordon = Optional[CordonView](CordonView.from_json(cordon.value()))
        var taint = opt_value(v, "taint")
        if taint:
            reading.taint = Optional[Taint](Taint.from_json(taint.value()))
        reading.agent_version = opt_string(v, "agent_version")
        reading.runtime = opt_string(v, "runtime")
        return reading^


struct Cordoned(Copyable, Movable):
    """The answer to a cordon request."""

    var already_cordoned: Bool
    """Whether a cordon was in force when the server was asked."""
    var held_by_other: Bool
    """Whether the cordon in force is another holder's."""
    var host: HostReading
    """The host as the server reads it after the call."""

    def __init__(out self, already_cordoned: Bool, held_by_other: Bool, var host: HostReading):
        """An answer of the given parts."""
        self.already_cordoned = already_cordoned
        self.held_by_other = held_by_other
        self.host = host^


struct Uncordoned(Copyable, Movable):
    """The answer to an uncordon request."""

    var lifted: Bool
    """Whether the call lifted a cordon."""
    var held_by_other: Bool
    """Whether a cordon in force is another holder's, so it was left."""
    var host: HostReading
    """The host as the server reads it after the call."""

    def __init__(out self, lifted: Bool, held_by_other: Bool, var host: HostReading):
        """An answer of the given parts."""
        self.lifted = lifted
        self.held_by_other = held_by_other
        self.host = host^


struct LeaseError(Copyable, Movable, Equatable, Writable):
    """Why a call to the lease server failed, in four kinds. It writes as the
    Rust `Display` does; `text` is the server's code of a refusal and the
    words of the other kinds."""

    comptime _UNKNOWN_HOST: Int = 0
    comptime _REFUSED: Int = 1
    comptime _UNREACHABLE: Int = 2
    comptime _UNUSABLE: Int = 3

    var kind: Int
    """Which kind of failure this is."""
    var text: String
    """The server's code (a refusal) or the words of the failure."""

    def __init__(out self, kind: Int, var text: String):
        """A failure of `kind` with `text`."""
        self.kind = kind
        self.text = text^

    @staticmethod
    def unknown_host() -> LeaseError:
        """The server has not heard this host say hello since it started."""
        return LeaseError(Self._UNKNOWN_HOST, String())

    @staticmethod
    def refused(code: String) -> LeaseError:
        """The server refused with `code`."""
        return LeaseError(Self._REFUSED, code.copy())

    @staticmethod
    def unreachable(text: String) -> LeaseError:
        """The server could not be reached."""
        return LeaseError(Self._UNREACHABLE, text.copy())

    @staticmethod
    def unusable(text: String) -> LeaseError:
        """The server answered, and the answer is not understood."""
        return LeaseError(Self._UNUSABLE, text.copy())

    def is_unknown_host(self) -> Bool:
        """Whether the server has not heard the host."""
        return self.kind == Self._UNKNOWN_HOST

    def is_refused(self) -> Bool:
        """Whether the server refused with a code."""
        return self.kind == Self._REFUSED

    def is_unreachable(self) -> Bool:
        """Whether the server could not be reached."""
        return self.kind == Self._UNREACHABLE

    def is_unusable(self) -> Bool:
        """Whether the answer is not understood."""
        return self.kind == Self._UNUSABLE

    def write_to(self, mut writer: Some[Writer]):
        """Writes the failure as the Rust `Display` does."""
        if self.kind == Self._UNKNOWN_HOST:
            writer.write(
                "unknown host (409 unknown-host): the lease server has not heard this host say hello since it started"
            )
        elif self.kind == Self._REFUSED:
            writer.write("refused: ", self.text)
        else:
            writer.write(self.text)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


trait Lease(Movable, Deinitable):
    """The own-host routes of the lease server for one host."""

    def cordon(mut self, lease_secs: UInt64) raises LeaseError -> Cordoned:
        """Cordons the host for `lease_secs`, naming no holder."""
        ...

    def uncordon(mut self) raises LeaseError -> Uncordoned:
        """Lifts the host's cordon, whoever holds it."""
        ...

    def host(mut self) raises LeaseError -> HostReading:
        """Reads the host."""
        ...


trait HeldLease(Lease):
    """The routes with a named holder, which the verb uses."""

    def cordon_held(
        mut self, lease_secs: UInt64, holder: CordonHolder, take_over: Bool
    ) raises LeaseError -> Cordoned:
        """Cordons the host for `lease_secs` as `holder`; with `take_over` a
        cordon in force becomes the holder's."""
        ...

    def uncordon_held(mut self, holder: CordonHolder) raises LeaseError -> Uncordoned:
        """Lifts the cordon when `holder` holds it."""
        ...


def _code(body: Optional[JsonValue]) -> Optional[String]:
    """The `error` code of a reply's body, when it has one."""
    if not body:
        return None
    try:
        return opt_string(body.value(), "error")
    except:
        return None


def _answer(reply: Answer) raises LeaseError -> JsonValue:
    """The body of a 200 reply; the failure of any other status."""
    if reply.status == 200:
        if not reply.body:
            raise LeaseError.unusable("the answer is not understood: the body is not JSON")
        return reply.body.value().copy()
    var code = _code(reply.body)
    if reply.status == 409 and code and code.value() == "unknown-host":
        raise LeaseError.unknown_host()
    if code:
        raise LeaseError.refused(code.value())
    raise LeaseError.refused("http-" + String(reply.status))


def _not_understood(e: DecodeError) -> LeaseError:
    return LeaseError.unusable("the answer is not understood: " + String(e))


def _cordoned(body: JsonValue) raises LeaseError -> Cordoned:
    try:
        return Cordoned(req_bool(body, "already_cordoned"), def_bool(body, "held_by_other"), HostReading.from_json(body))
    except e:
        raise _not_understood(e)


def _uncordoned(body: JsonValue) raises LeaseError -> Uncordoned:
    try:
        return Uncordoned(req_bool(body, "lifted"), def_bool(body, "held_by_other"), HostReading.from_json(body))
    except e:
        raise _not_understood(e)


def _reading(body: JsonValue) raises LeaseError -> HostReading:
    try:
        return HostReading.from_json(body)
    except e:
        raise _not_understood(e)


struct HttpLease(HeldLease):
    """The own-host routes over the agent's transport: the host's certificate
    is presented in TLS, and nothing else says who asks."""

    var _t: HttpTransport
    var _host: String

    def __init__(out self, var transport: HttpTransport, host: String):
        """The routes of `host` over `transport`; `connect` makes one."""
        self._t = transport^
        self._host = host.copy()

    @staticmethod
    def connect(
        server: String,
        host_cert: String,
        host_key: String,
        ca_cert: Optional[String],
        host: String,
        limit: RequestLimit,
    ) raises JobError -> HttpLease:
        """Checks `--server`, the certificate and key and `--ca-cert`, and
        builds the client for `host`; nothing is dialled until the first call.

        Raises a `FLAG` `JobError` naming the flag that cannot be used."""
        return HttpLease(HttpTransport.connect(server, host_cert, host_key, ca_cert, limit.millis()), host)

    def _path(self, verb: String) -> String:
        """The route of the host, or of `verb` on it."""
        if verb.byte_length() == 0:
            return "/v1/hosts/" + self._host
        return "/v1/hosts/" + self._host + ":" + verb

    def _post(mut self, verb: String, body: String) raises LeaseError -> JsonValue:
        """The body of the 200 reply to a POST of `body` to `verb`."""
        var reply: Answer
        try:
            reply = self._t.post(self._path(verb), body)
        except e:
            raise LeaseError.unreachable(String(e))
        return _answer(reply)

    def _get(mut self) raises LeaseError -> JsonValue:
        """The body of the 200 reply to a GET of the host."""
        var reply: Answer
        try:
            var request = build_get_request(Url.parse(self._t._base + self._path(String())), HeaderMap())
            ref reactor = self._t._rt.reactor()
            var response = self._t._http.send_buffered[_Rt](request^, reactor)
            reply = Answer(Int(response.status), body_of(response.body.bytes_ref()), None)
        except e:
            raise LeaseError.unreachable("cannot talk to " + self._t._base + ": " + String(e))
        return _answer(reply)

    def cordon(mut self, lease_secs: UInt64) raises LeaseError -> Cordoned:
        """POSTs the lease length to the cordon route, naming no holder."""
        var buf = List[UInt8]()
        var sep = begin_object(buf)
        put_u64(buf, sep, "lease_secs", lease_secs)
        end_object(buf)
        return _cordoned(self._post("cordon", text_of(buf)))

    def uncordon(mut self) raises LeaseError -> Uncordoned:
        """POSTs `{}` to the uncordon route."""
        return _uncordoned(self._post("uncordon", "{}"))

    def host(mut self) raises LeaseError -> HostReading:
        """GETs the host."""
        return _reading(self._get())

    def cordon_held(
        mut self, lease_secs: UInt64, holder: CordonHolder, take_over: Bool
    ) raises LeaseError -> Cordoned:
        """POSTs the lease length and the holder (and `take_over` when asked)
        to the cordon route."""
        var buf = List[UInt8]()
        var sep = begin_object(buf)
        put_u64(buf, sep, "lease_secs", lease_secs)
        put_string(buf, sep, "holder", String(holder.as_str()))
        if take_over:
            put_bool(buf, sep, "take_over", True)
        end_object(buf)
        return _cordoned(self._post("cordon", text_of(buf)))

    def uncordon_held(mut self, holder: CordonHolder) raises LeaseError -> Uncordoned:
        """POSTs the holder to the uncordon route."""
        var buf = List[UInt8]()
        var sep = begin_object(buf)
        put_string(buf, sep, "holder", String(holder.as_str()))
        end_object(buf)
        return _uncordoned(self._post("uncordon", text_of(buf)))
