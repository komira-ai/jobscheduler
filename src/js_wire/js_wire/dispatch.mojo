# =============================================================================
# dispatch.mojo: the dispatch poll, the agent's long poll by which it takes its
# host's starts and stops from whichever server answers, and the
# acknowledgements it sends back in its next poll.
#
# The port of crates/js-agent-wire/src/dispatch.rs.
#
#   - Who polls. An agent that can poll reports the hello capability
#     `DISPATCH_CAPABILITY`; a server that serves the poll to it says so in the
#     welcome (`Welcome.dispatch_poll`). Only then does the agent poll.
#   - The poll. `DispatchPoll` names the host, the session and the messages the
#     agent acted on since its last poll (`DispatchAck`). `DispatchReply`
#     carries what the server handed out.
#   - At least once. A message the agent does not acknowledge is handed out
#     again; a second delivery changes nothing.
#
# Every field is additive within protocol major 1: an unknown `DispatchKind`
# reads as `DispatchKind.Unknown`, and a start that does not decode reads as
# absent, so the message around it fails `Dispatched.validate` and is neither
# acted on nor acknowledged, while the messages beside it are.
#
# Differences from Rust:
#   - Rust's `Dispatched::start` constructor is `Dispatched.start_of`, because
#     a Mojo struct cannot hold a field and a method of one name.
#   - `Option<Box<JobStartSpec>>` is `Optional[JobStartSpec]`.
#   - `DispatchAck` and `DispatchKind` are `Equatable` (the duplicate check
#     uses it); the other types are not compared.
# =============================================================================

from json import JSON_NULL, JsonValue

from .check import At, count, host_id as check_host_id, ident, session
from .codec import (
    last_wins,
    DecodeError,
    begin_array,
    begin_object,
    def_items,
    def_string,
    def_value,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    parse_document,
    put_string,
    put_u64,
    read_string,
    req_string,
    req_u64,
    req_value,
    text_of,
    write_string,
)
from .error import Rule, ValidationError
from .limits import MAX_COMMANDS
from .refusal import INVALID_DISPATCH, INVALID_REPLY
from .start import JobStartSpec

comptime DISPATCH_CAPABILITY: StaticString = "dispatch-poll"
"""The hello capability of an agent that polls `DISPATCH_PATH` when its welcome
says `Welcome.dispatch_poll`. Its value is `true`."""

comptime DISPATCH_PATH: StaticString = "/v1/agent/dispatch"
"""The route of the poll, on the agent listener: a `POST` of a `DispatchPoll`,
answered with a `DispatchReply`. It is a `POST` because the poll carries the
session secret, which a URL would leave in the logs of every proxy."""


def _debug_text(value: String) -> String:
    """`value` as Rust's `{:?}` writes a string: in quotes, with `"`, `\\`,
    newline, carriage return and tab escaped and any other control character
    as `\\u{..}`."""
    var hex = "0123456789abcdef"
    var out = String("\"")
    for c in value.codepoints():
        var n = Int(c.to_u32())
        if n == 0x22:
            out += "\\\""
        elif n == 0x5C:
            out += "\\\\"
        elif n == 0x0A:
            out += "\\n"
        elif n == 0x0D:
            out += "\\r"
        elif n == 0x09:
            out += "\\t"
        elif n < 0x20 or n == 0x7F:
            var digits = String(hex[byte = n // 16 : n // 16 + 1]) + String(hex[byte = n % 16 : n % 16 + 1])
            if n < 16:
                digits = String(hex[byte = n : n + 1])
            out += "\\u{" + digits + "}"
        else:
            out += String(c)
    out += "\""
    return out^


@fieldwise_init
struct DispatchKind(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a dispatched message tells the agent to do with one allocation."""

    var _v: UInt8

    # Start the job of the allocation.
    comptime Start = DispatchKind(_v=0)
    # Stop the job of the allocation.
    comptime Stop = DispatchKind(_v=1)
    # A kind this version does not know: the message is not acted on, and an
    # acknowledgement of one is refused.
    comptime Unknown = DispatchKind(_v=2)

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `"start"` or `"stop"`; any other text reads as `Unknown`; a
        value that is not a string is refused."""
        var text = read_string(v, "DispatchKind")
        if text == "start":
            return Self.Start
        if text == "stop":
            return Self.Stop
        return Self.Unknown

    def name(self) -> StaticString:
        """The wire text: `start`, `stop` or `unknown`."""
        if self == Self.Start:
            return "start"
        if self == Self.Stop:
            return "stop"
        return "unknown"

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's Rust name: `Start`, `Stop` or `Unknown`."""
        if self == Self.Start:
            writer.write("Start")
        elif self == Self.Stop:
            writer.write("Stop")
        else:
            writer.write("Unknown")


struct DispatchAck(Copyable, Movable, Equatable, Writable):
    """The agent's acknowledgement of one message it acted on, by its
    allocation and its kind, so that the acknowledgement of a start never
    deletes the stop of the same allocation."""

    # The kind of the message acted on.
    var kind: DispatchKind
    # The allocation the message was for.
    var allocation_id: String

    def __init__(out self, kind: DispatchKind, var allocation_id: String):
        self.kind = kind
        self.allocation_id = allocation_id^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `kind` and `allocation_id`, both required."""
        expect_object(v, "DispatchAck")
        return Self(DispatchKind.from_json(req_value(v, "kind")), req_string(v, "allocation_id"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `kind` then `allocation_id`."""
        var sep = begin_object(buf)
        member(buf, sep, "kind")
        self.kind.write_json(buf)
        put_string(buf, sep, "allocation_id", self.allocation_id)
        end_object(buf)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.allocation_id == other.allocation_id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `{:?}` of the acknowledgement."""
        writer.write("DispatchAck { kind: ", self.kind, ", allocation_id: ", _debug_text(self.allocation_id), " }")


struct DispatchPoll(Copyable, Movable, Writable):
    """The agent's poll, agent to server."""

    # The host's id.
    var host_id: String
    # The session epoch from `Welcome`.
    var epoch: UInt64
    # The session secret from `Welcome.session`, checked as a heartbeat's is. A
    # poll with no `session` decodes as an empty text, which the server
    # refuses as `session-mismatch`.
    var session: String
    # The messages the agent acted on since its last poll that was answered, at
    # most `MAX_COMMANDS`, no pair twice. Sent again in the next poll when a
    # poll that carried them was not answered. Absent means none.
    var acks: List[DispatchAck]

    def __init__(
        out self,
        var host_id: String,
        epoch: UInt64,
        var session: String = String(),
        var acks: List[DispatchAck] = List[DispatchAck](),
    ):
        self.host_id = host_id^
        self.epoch = epoch
        self.session = session^
        self.acks = acks^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `host_id` and `epoch` (required), `session` (empty when
        absent) and `acks` (none when absent)."""
        expect_object(v, "DispatchPoll")
        var host = req_string(v, "host_id")
        var epoch = req_u64(v, "epoch")
        var sess = def_string(v, "session")
        var acks = List[DispatchAck]()
        for entry in def_items(v, "acks"):
            acks.append(DispatchAck.from_json(entry))
        return Self(host^, epoch, sess^, acks^)

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """The poll of the JSON `text`."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out an empty
        `acks`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "host_id", self.host_id)
        put_u64(buf, sep, "epoch", self.epoch)
        put_string(buf, sep, "session", self.session)
        if len(self.acks) > 0:
            member(buf, sep, "acks")
            var items = begin_array(buf)
            for ack in self.acks:
                item(buf, items)
                ack.write_json(buf)
            end_array(buf)
        end_object(buf)

    def encode(self) -> String:
        """The poll as compact JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the poll the way the server must before it acts on it: the
        host id, a present session, and the acknowledgements (each of a known
        kind and an id, no pair twice, at most `MAX_COMMANDS`). Its refusal
        code is `INVALID_DISPATCH`."""
        var at = At("dispatch", INVALID_DISPATCH)
        check_host_id(at.at("host_id"), self.host_id)
        if self.session.byte_length() > 0:
            session(at.at("session"), self.session)
        var acks = at.at("acks")
        count(acks, len(self.acks), MAX_COMMANDS)
        for ack in self.acks:
            if ack.kind == DispatchKind.Unknown:
                raise at.at("acks.kind").fail(Rule.Inconsistent)
            ident(at.at("acks.allocation_id"), ack.allocation_id)
        for i in range(len(self.acks)):
            for j in range(i):
                if self.acks[i] == self.acks[j]:
                    raise acks.fail(Rule.Duplicate)

    def write_to(self, mut writer: Some[Writer]):
        """Writes every field but `session`, which prints as `".."`: the
        secret never reaches a log or a panic message. The text is Rust's
        `{:?}` of the poll."""
        writer.write("DispatchPoll { host_id: ", _debug_text(self.host_id))
        writer.write(", epoch: ", self.epoch, ", session: \"..\", acks: [")
        for i in range(len(self.acks)):
            if i > 0:
                writer.write(", ")
            writer.write(self.acks[i])
        writer.write("] }")


struct Dispatched(Copyable, Movable, Writable):
    """One message the server handed out."""

    # Start or stop.
    var kind: DispatchKind
    # The job.
    var job_id: String
    # The allocation the message is for: the placement it starts or stops. The
    # agent acknowledges the message by it and the kind.
    var allocation_id: String
    # For a start, the start, as a heartbeat's reply carries it; absent for a
    # stop. A start this version cannot decode reads as absent.
    var start: Optional[JobStartSpec]

    def __init__(
        out self,
        kind: DispatchKind,
        var job_id: String,
        var allocation_id: String,
        var start: Optional[JobStartSpec] = None,
    ):
        self.kind = kind
        self.job_id = job_id^
        self.allocation_id = allocation_id^
        self.start = start^

    @staticmethod
    def start_of(var spec: JobStartSpec) -> Self:
        """A start of `spec`, named by its job id and allocation id."""
        var job = spec.job_id.copy()
        var allocation = spec.allocation_id.copy()
        return Self(DispatchKind.Start, job^, allocation^, Optional[JobStartSpec](spec^))

    @staticmethod
    def stop(var job_id: String, var allocation_id: String) -> Self:
        """A stop of the job `job_id` on the allocation `allocation_id`."""
        return Self(DispatchKind.Stop, job_id^, allocation_id^, None)

    def ack(self) -> DispatchAck:
        """The acknowledgement of this message."""
        return DispatchAck(self.kind, self.allocation_id.copy())

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `kind`, `job_id` and `allocation_id` (required) and `start`,
        which reads as absent when it is absent, `null`, or does not decode as
        a job start."""
        expect_object(v, "Dispatched")
        var kind = DispatchKind.from_json(req_value(v, "kind"))
        var job = req_string(v, "job_id")
        var allocation = req_string(v, "allocation_id")
        var start = Optional[JobStartSpec](None)
        var raw = def_value(v, "start")
        if raw:
            if raw.value().kind != JSON_NULL:
                try:
                    start = Optional[JobStartSpec](JobStartSpec.from_json(last_wins(raw.value())))
                except _e:
                    start = None
        return Self(kind, job^, allocation^, start^)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out an absent
        `start`."""
        var sep = begin_object(buf)
        member(buf, sep, "kind")
        self.kind.write_json(buf)
        put_string(buf, sep, "job_id", self.job_id)
        put_string(buf, sep, "allocation_id", self.allocation_id)
        if self.start:
            member(buf, sep, "start")
            self.start.value().write_json(buf)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the message the way the agent must before it acts on it: a
        known kind, the ids, and for a start a start that passes
        `JobStartSpec.validate` and `JobStartSpec.require_pinned` and names the
        message's job and allocation; a stop carries no start. Its refusal
        code is `INVALID_REPLY`, or the start's own."""
        var at = At("dispatch", INVALID_REPLY)
        ident(at.at("job_id"), self.job_id)
        ident(at.at("allocation_id"), self.allocation_id)
        if self.kind == DispatchKind.Unknown:
            raise at.at("kind").fail(Rule.Inconsistent)
        if self.kind == DispatchKind.Start and self.start:
            ref spec = self.start.value()
            spec.validate()
            spec.require_pinned()
            if spec.job_id != self.job_id or spec.allocation_id != self.allocation_id:
                raise at.at("start").fail(Rule.Inconsistent)
            return
        if self.kind == DispatchKind.Stop and not self.start:
            return
        raise at.at("start").fail(Rule.Inconsistent)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message in short form: its kind, ids and whether it
        holds a start (the start itself is not printed, since it may carry
        secret file contents)."""
        writer.write("Dispatched { kind: ", self.kind, ", job_id: ", _debug_text(self.job_id))
        writer.write(", allocation_id: ", _debug_text(self.allocation_id))
        writer.write(", start: ", "Some(..)" if self.start else "None", " }")


struct DispatchReply(Copyable, Movable):
    """The server's answer to a `DispatchPoll`."""

    # The messages handed out, in the order the agent takes them, at most
    # `MAX_COMMANDS`. Empty when none was due within the hold.
    var messages: List[Dispatched]

    def __init__(out self, var messages: List[Dispatched] = List[Dispatched]()):
        self.messages = messages^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `messages` (none when absent). A message that does not decode
        as a whole is refused; one whose start does not decode reads with no
        start."""
        expect_object(v, "DispatchReply")
        var messages = List[Dispatched]()
        for entry in def_items(v, "messages"):
            messages.append(Dispatched.from_json(entry))
        return Self(messages^)

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """The reply of the JSON `text`."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `messages`, always."""
        var sep = begin_object(buf)
        member(buf, sep, "messages")
        var items = begin_array(buf)
        for message in self.messages:
            item(buf, items)
            message.write_json(buf)
        end_array(buf)
        end_object(buf)

    def encode(self) -> String:
        """The reply as compact JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the number of messages. Each message is checked on its own
        (`Dispatched.validate`), so one the agent cannot act on never costs the
        others."""
        var at = At("dispatch", INVALID_REPLY)
        count(at.at("messages"), len(self.messages), MAX_COMMANDS)
