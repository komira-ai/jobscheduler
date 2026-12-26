# =============================================================================
# protocol.mojo: the protocol version, and how a server and an agent agree on
# one.
#
# The port of crates/js-agent-wire/src/protocol.rs. The wire is
# `jobscheduler.agent.v1`: the number after `v` is the major version.
#
#   - Servers upgrade before agents. An older agent therefore meets a server
#     that speaks its major, and a newer agent may meet a server that does
#     not.
#   - A `Hello` states the range of majors the agent speaks. The server picks
#     the highest major both speak and names it in `Welcome`, or refuses the
#     hello with `UNSUPPORTED_PROTOCOL` when the ranges do not meet.
#   - Within a major, fields are only added. A receiver ignores fields it does
#     not know, and a field a sender may leave out has a default on decode.
#   - A set of messages is added within a major, announced by a hello
#     capability (the first is the per-job set, `PER_JOB_CAPABILITY`).
#   - A hello with no `protocol` field (sent before the field existed) speaks
#     major 1.
# =============================================================================

from json import JsonValue

from .codec import DecodeError, begin_object, end_object, expect_object, put_u64, req_u32
from .error import Rule, ValidationError

# The wire's name, for logs and for the transport's content type.
comptime PROTOCOL_NAME: StaticString = "jobscheduler.agent.v1"
# The newest major this package speaks.
comptime PROTOCOL_MAJOR: UInt32 = 1
# The oldest major this package still speaks.
comptime OLDEST_PROTOCOL_MAJOR: UInt32 = 1


@fieldwise_init
struct ProtocolRange(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The majors a peer speaks, both ends included. On the wire
    `{"min": .., "max": ..}`."""

    # The oldest major spoken; at least 1.
    var min: UInt32
    # The newest major spoken; at least `min`.
    var max: UInt32

    @staticmethod
    def this() -> Self:
        """The range this package speaks."""
        return Self(OLDEST_PROTOCOL_MAJOR, PROTOCOL_MAJOR)

    @staticmethod
    def first_major() -> Self:
        """The range a message with no `protocol` field speaks: major 1
        alone."""
        return Self(1, 1)

    def negotiate(self, ours: Self) -> Optional[UInt32]:
        """The newest major both ranges speak, when they meet."""
        var newest = self.max if self.max < ours.max else ours.max
        var oldest = self.min if self.min > ours.min else ours.min
        if oldest <= newest:
            return newest
        return None

    def check(self, field: StaticString, code: StaticString) raises ValidationError:
        """Refuses a range that is empty or starts below major 1."""
        if self.min == 0 or self.min > self.max:
            raise ValidationError(field, Rule.OutOfRange, code)

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The range of the object `{"min", "max"}`."""
        expect_object(v, "protocol")
        return Self(req_u32(v, "min"), req_u32(v, "max"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"min":..,"max":..}`."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "min", UInt64(self.min))
        put_u64(buf, sep, "max", UInt64(self.max))
        end_object(buf)

    def __eq__(self, other: Self) -> Bool:
        return self.min == other.min and self.max == other.max

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `min..=max`."""
        writer.write(self.min, "..=", self.max)
