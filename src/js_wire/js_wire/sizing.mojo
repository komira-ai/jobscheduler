# =============================================================================
# sizing.mojo: where a job's booking came from (`StartSizing`, on the job
# start's `sizing`).
#
# The port of crates/js-agent-wire/src/sizing.rs. `CpuThrottle.throttled_permille`
# of that file is a method of `CpuThrottle` in series.mojo. Both are additive
# and never part of a message's acceptance.
#
# Differences from Rust: the `class` field is named `class_` (`class` is a
# word Mojo keeps).
# =============================================================================

from json import JsonValue
from js_types import HistoryKey

from .codec import (
    DecodeError,
    begin_object,
    end_object,
    expect_object,
    member,
    opt_string,
    put_opt_string,
    read_string,
    req_value,
    write_string,
)


@fieldwise_init
struct BookedFrom(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Which history gave one dimension of a job's booking, as the server's
    placement recorded it. The names are those the server's placement log
    gives."""

    var _v: UInt8

    # The job named it: the booking is what the job asked for.
    comptime Named = BookedFrom(_v=0)
    # The estimate its own size class learned from its runs.
    comptime Class = BookedFrom(_v=1)
    # The estimate of the fallback class the job names, standing in for the
    # cold size.
    comptime Fallback = BookedFrom(_v=2)
    # The cold size: no class the job is in has an estimate.
    comptime Cold = BookedFrom(_v=3)
    # The whole of the most bookable memory a host has.
    comptime OverCap = BookedFrom(_v=4)
    # The history sized it and the server did not record which, or a name this
    # agent does not know.
    comptime Unknown = BookedFrom(_v=5)

    def name(self) -> StaticString:
        """The name it has on the wire and in the agent's journal: `named`,
        `class`, `fallback`, `cold`, `over-cap` or `unknown`."""
        if self._v == 0:
            return "named"
        elif self._v == 1:
            return "class"
        elif self._v == 2:
            return "fallback"
        elif self._v == 3:
            return "cold"
        elif self._v == 4:
            return "over-cap"
        return "unknown"

    def as_str(self) -> StaticString:
        """The same as `name`."""
        return self.name()

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a name; a name this version does not know reads as
        `Unknown`."""
        var text = read_string(v, "BookedFrom")
        if text == "named":
            return Self.Named
        elif text == "class":
            return Self.Class
        elif text == "fallback":
            return Self.Fallback
        elif text == "cold":
            return Self.Cold
        elif text == "over-cap":
            return Self.OverCap
        return Self.Unknown

    def write_json(self, mut buf: List[UInt8]):
        """Writes the name as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self.name())


struct StartSizing(Copyable, Equatable, Movable):
    """What a job's booking came from: its size class, and which history gave
    its CPU and its memory (`BookedFrom`). The agent writes it in its journal
    at the job's start and its result, beside the booking; it decides nothing
    by it."""

    # The name of the job's size class, the key its runs are learned under:
    # 1 to `MAX_HISTORY_KEY_LEN` bytes of printable ASCII, kept as the client
    # wrote it (`checked`); absent when the server names none.
    var class_: Optional[String]
    # Where the CPU booking came from.
    var cpu: BookedFrom
    # Where the memory booking came from.
    var memory: BookedFrom

    def __init__(out self, var class_: Optional[String], cpu: BookedFrom, memory: BookedFrom):
        self.class_ = class_^
        self.cpu = cpu
        self.memory = memory

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads a sizing: `class` optional, `cpu` and `memory` required."""
        expect_object(v, "StartSizing")
        var class_ = opt_string(v, "class")
        var cpu = BookedFrom.from_json(req_value(v, "cpu"))
        var memory = BookedFrom.from_json(req_value(v, "memory"))
        return Self(class_^, cpu, memory)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the sizing; `class` only when present."""
        var sep = begin_object(buf)
        put_opt_string(buf, sep, "class", self.class_)
        member(buf, sep, "cpu")
        self.cpu.write_json(buf)
        member(buf, sep, "memory")
        self.memory.write_json(buf)
        end_object(buf)

    def checked(self) -> Self:
        """The sizing as the agent keeps it: a class that is no `HistoryKey`
        (a line break, a control byte, a byte above ASCII, over 512 bytes) is
        left out, so that the journal line it goes into stays one line; the
        rest is kept."""
        var kept = Optional[String](None)
        if self.class_:
            try:
                _ = HistoryKey.parse(self.class_.value())
                kept = self.class_.value().copy()
            except:
                pass
        return Self(kept^, self.cpu, self.memory)

    def __eq__(self, other: Self) -> Bool:
        if Bool(self.class_) != Bool(other.class_):
            return False
        if self.class_ and self.class_.value() != other.class_.value():
            return False
        return self.cpu == other.cpu and self.memory == other.memory

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
