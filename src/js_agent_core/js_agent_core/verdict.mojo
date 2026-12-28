# =============================================================================
# verdict.mojo: how the status and code of the server's answer to a hello or a
# heartbeat read, what of a refusal body the session keeps, and the lines it
# gives the operator.
#
# The port of crates/js-agent/src/session/verdict.rs, refused_body.rs,
# session/reason.rs, session/note.rs and session/fatal.rs.
#
# The answers that end the agent, each a refusal only the operator can
# resolve: 401 with any code (no host certificate the server verified); 403
# `unknown-pool`, `host-bound`, `host-listed`, `shape-not-accepted`,
# `host-contract`, `execution-mismatch` and `certificate-host-mismatch`; 400
# `unsupported-protocol`. A 409 and a 403 `session-mismatch` say the server
# lost the session. A 200 went through. Every other answer is retried.
#
# The refusal body's members are each held to the wire's rules for a refusal
# (`Refused.validate`) before they are kept; the server's text is never
# repeated as it came. Text that fails reads as `unreadable` (the code) or as
# absent (the others).
#
# The lines are Rust's texts word for word. None holds a session secret.
# The notes of the whole-node lease (preparing, refused, restoring) are not
# here: a session of this port does not follow the lease (see session.mojo).
# =============================================================================

from json import JsonValue

from js_types.accel_vocab import same_optional
from js_wire import ProtocolRange, Refused
from js_wire.codec import opt_string, opt_value
from js_wire.refusal import (
    EXECUTION_MISMATCH,
    HOST_BOUND,
    HOST_CONTRACT,
    HOST_LISTED,
    SESSION_MISMATCH,
    SHAPE_NOT_ACCEPTED,
    UNKNOWN_POOL,
    UNSUPPORTED_PROTOCOL,
)


comptime UNREADABLE_CODE: StaticString = "unreadable"
"""The code shown when the server's refusal has none the agent can print."""
comptime CERTIFICATE_HOST_MISMATCH: StaticString = "certificate-host-mismatch"
"""The 403 code of a host certificate that names another host."""


struct Verdict(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """How an answer's status and code read."""

    var _v: UInt8

    comptime Done = Verdict(_v=0)
    """The message went through."""
    comptime Conflict = Verdict(_v=1)
    """The server and the agent disagree about the session."""
    comptime Retry = Verdict(_v=2)
    """Try again later."""
    comptime Fatal = Verdict(_v=3)
    """Do not try again."""

    def __init__(out self, *, _v: UInt8):
        """The verdict of the given byte."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


def _operator_403(code: String) -> Bool:
    """Whether a 403 of `code` names something only the operator can change."""
    return (
        code == UNKNOWN_POOL
        or code == HOST_BOUND
        or code == HOST_LISTED
        or code == SHAPE_NOT_ACCEPTED
        or code == HOST_CONTRACT
        or code == EXECUTION_MISMATCH
        or code == CERTIFICATE_HOST_MISMATCH
    )


def verdict(status: Int, code: String) -> Verdict:
    """The verdict on an answer of `status` whose body carries `code`."""
    if status == 200:
        return Verdict.Done
    if status == 409 or (status == 403 and code == SESSION_MISMATCH):
        return Verdict.Conflict
    if status == 401 or (status == 400 and code == UNSUPPORTED_PROTOCOL):
        return Verdict.Fatal
    if status == 403 and _operator_403(code):
        return Verdict.Fatal
    return Verdict.Retry


def _member(body: Optional[JsonValue], name: StaticString) -> Optional[String]:
    """The string member `name` of an object body; none when the body is not an
    object or the member is absent or not a string."""
    if not body or not body.value().is_object():
        return None
    try:
        return opt_string(body.value(), name)
    except:
        return None


def code_of(body: Optional[JsonValue]) -> String:
    """The `error` code of a refusal body, held to the wire's rules for a code;
    `unreadable` when it has none that passes."""
    var code = _member(body, "error").or_else(String())
    try:
        Refused(code.copy(), None, None, None).validate()
    except:
        return String(UNREADABLE_CODE)
    return code^


def supported_of(body: Optional[JsonValue], code: String) -> Optional[ProtocolRange]:
    """The majors a refusal body names under `supported`, when they are a sane
    range and `code` is a plain code."""
    if not body or not body.value().is_object():
        return None
    var range: ProtocolRange
    try:
        var stated = opt_value(body.value(), "supported")
        if not stated:
            return None
        range = ProtocolRange.from_json(stated.value())
    except:
        return None
    try:
        Refused(code.copy(), range, None, None).validate()
    except:
        return None
    return range


def field_of(body: Optional[JsonValue], code: String) -> Optional[String]:
    """The capability a refusal body names under `field`, when it is a plain
    token."""
    var field = _member(body, "field")
    try:
        Refused(code.copy(), None, field.copy(), None).validate()
    except:
        return None
    return field^


def reason_of(body: Optional[JsonValue], code: String) -> Optional[String]:
    """The condition a refusal body names under `reason`, when it is a plain
    token."""
    var reason = _member(body, "reason")
    try:
        Refused(code.copy(), None, None, reason.copy()).validate()
    except:
        return None
    return reason^


struct Reason(Copyable, Movable, Equatable, Writable):
    """Why an exchange did not go through: the server could not be reached
    (`why`), it answered a status and code, or the answer or the message to
    send failed its checks (the wire code)."""

    var _v: UInt8
    var why: String
    var status: Int
    var code: String

    comptime _UNREACHABLE: UInt8 = 0
    comptime _STATUS: UInt8 = 1
    comptime _UNUSABLE: UInt8 = 2

    def __init__(out self, *, _v: UInt8, var why: String, status: Int, var code: String):
        """The reason of the given parts."""
        self._v = _v
        self.why = why^
        self.status = status
        self.code = code^

    @staticmethod
    def unreachable(var why: String) -> Reason:
        """The server could not be reached, or went away before it answered."""
        return Reason(_v=Self._UNREACHABLE, why=why^, status=0, code=String())

    @staticmethod
    def of_status(status: Int, var code: String) -> Reason:
        """The server answered with this status and code."""
        return Reason(_v=Self._STATUS, why=String(), status=status, code=code^)

    @staticmethod
    def unusable(code: String) -> Reason:
        """The answer, or the message to send, failed its checks."""
        return Reason(_v=Self._UNUSABLE, why=String(), status=0, code=code.copy())

    def is_unreachable(self) -> Bool:
        """Whether the server could not be reached."""
        return self._v == Self._UNREACHABLE

    def is_status(self) -> Bool:
        """Whether the server answered a status that is retried."""
        return self._v == Self._STATUS

    def is_unusable(self) -> Bool:
        """Whether a message failed its checks."""
        return self._v == Self._UNUSABLE

    def __eq__(self, other: Self) -> Bool:
        return (
            self._v == other._v
            and self.why == other.why
            and self.status == other.status
            and self.code == other.code
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<why>`, `status <status> (<code>)` or `unusable message
        (<code>)`."""
        if self._v == Self._UNREACHABLE:
            writer.write(self.why)
        elif self._v == Self._STATUS:
            writer.write("status ", self.status, " (", self.code, ")")
        else:
            writer.write("unusable message (", self.code, ")")


struct Note(Copyable, Movable, Equatable, Writable):
    """Something the operator may want to read in the log. None of them holds
    a session secret."""

    var _v: UInt8
    var epoch: UInt64
    var interval_ms: UInt64
    var code: String
    var what: String
    var reason: Reason
    var commands: Int
    var told: Bool

    comptime _REGISTERED: UInt8 = 0
    comptime _LOST: UInt8 = 1
    comptime _RETRYING: UInt8 = 2
    comptime _IGNORED: UInt8 = 3
    comptime _BUSY: UInt8 = 4
    comptime _DRAINING: UInt8 = 5

    def __init__(out self, v: UInt8):
        """A note of kind `v` with every part empty."""
        self._v = v
        self.epoch = 0
        self.interval_ms = 0
        self.code = String()
        self.what = String()
        self.reason = Reason.unreachable(String())
        self.commands = 0
        self.told = False

    @staticmethod
    def registered(epoch: UInt64, interval_ms: UInt64) -> Note:
        """The server welcomed the host."""
        var note = Note(Self._REGISTERED)
        note.epoch = epoch
        note.interval_ms = interval_ms
        return note^

    @staticmethod
    def lost(var code: String) -> Note:
        """The server no longer holds the session; the agent says hello
        again."""
        var note = Note(Self._LOST)
        note.code = code^
        return note^

    @staticmethod
    def retrying(what: String, var reason: Reason) -> Note:
        """An exchange (`hello` or `heartbeat`) failed and will be tried
        again."""
        var note = Note(Self._RETRYING)
        note.what = what.copy()
        note.reason = reason^
        return note^

    @staticmethod
    def ignored(commands: Int) -> Note:
        """A heartbeat answer carried commands, which this agent does not act
        on: it runs no jobs."""
        var note = Note(Self._IGNORED)
        note.commands = commands
        return note^

    @staticmethod
    def busy() -> Note:
        """The job worker had no room for a heartbeat answer, which was
        dropped; the server sends what it said again."""
        return Note(Self._BUSY)

    @staticmethod
    def draining(told: Bool) -> Note:
        """The host announced that it is draining; `told` when the server
        acknowledged it."""
        var note = Note(Self._DRAINING)
        note.told = told
        return note^

    def is_registered(self) -> Bool:
        """Whether this is the note of a welcome."""
        return self._v == Self._REGISTERED

    def is_busy(self) -> Bool:
        """Whether this is the note of a reply the worker had no room for."""
        return self._v == Self._BUSY

    def __eq__(self, other: Self) -> Bool:
        return (
            self._v == other._v
            and self.epoch == other.epoch
            and self.interval_ms == other.interval_ms
            and self.code == other.code
            and self.what == other.what
            and self.reason == other.reason
            and self.commands == other.commands
            and self.told == other.told
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the line Rust's `Note` displays."""
        if self._v == Self._REGISTERED:
            writer.write("registered, epoch ", self.epoch, ", heartbeat every ", self.interval_ms, "ms")
        elif self._v == Self._LOST:
            writer.write("the server lost the session (", self.code, ")")
        elif self._v == Self._RETRYING:
            writer.write(self.what, " failed: ", self.reason)
        elif self._v == Self._IGNORED:
            writer.write("ignoring ", self.commands, " command(s): this agent runs no jobs")
        elif self._v == Self._BUSY:
            writer.write("the job worker is busy: an answer was dropped and will be sent again")
        elif self.told:
            writer.write("draining: the server was told")
        else:
            writer.write("draining: the server could not be told")


@fieldwise_init
struct Fatal(Copyable, Movable, Equatable, Writable):
    """The server's answer ends the agent: it will not have this host, and the
    answer will not change by asking again."""

    # The message refused: `hello` or `heartbeat`.
    var what: String
    # The HTTP status.
    var status: Int
    # The server's code, such as `host-bound`, or `unreadable`.
    var code: String
    # The majors the server speaks, when it said so (`unsupported-protocol`).
    var supported: Optional[ProtocolRange]
    # The capability at fault, when the server named one.
    var field: Optional[String]
    # Which condition failed, when the server named one.
    var reason: Optional[String]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.what == other.what
            and self.status == other.status
            and self.code == other.code
            and same_optional(self.supported, other.supported)
            and same_optional(self.field, other.field)
            and same_optional(self.reason, other.reason)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the line Rust's `Fatal` displays."""
        writer.write("the server refused the ", self.what, " with status ", self.status, " (", self.code)
        if self.reason:
            writer.write(", reason ", self.reason.value())
        if self.supported:
            var range = self.supported.value()
            writer.write("; it speaks majors ", range.min, " to ", range.max)
        if self.field:
            writer.write("; the capability at fault is ", self.field.value())
        writer.write("); not retrying")
