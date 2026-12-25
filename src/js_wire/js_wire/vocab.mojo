# =============================================================================
# vocab.mojo: the small types several messages share: `Isolation`, `Limits`
# and `Mount` (command.rs), `HeldState`, `Outcome`, `Ack` and `LogTail`
# (heartbeat.rs), `Phase` (hello.rs) and `StopReason` (per_job.rs).
#
# The Rust crate keeps each beside the message that first used it; its modules
# read each other in a cycle (command, per_job, heartbeat, hello), which a Mojo
# package does not allow, so the types every one of them needs live here.
#
# How an unknown value reads differs by type, as in Rust:
#
#   - `HeldState`, `Outcome`, `Ack` and `StopReason` read a text they do not
#     know as `Unknown` (serde's `#[serde(other)]`), and write `Unknown` as
#     the variant's own name (`unknown`, `UNKNOWN`), as serde does;
#   - `Phase` reads a text it does not know as `Quarantined` (fail closed);
#   - `Isolation` refuses a text it does not know: an agent never runs a job
#     it cannot classify.
#
# Each reads only a JSON string; any other JSON kind is refused. serde_json
# also reads a unit variant from the one-member object `{"host":null}`, which
# no peer writes (serde writes the string); this port refuses that form, as it
# refuses the array form of a struct (codec.mojo).
# =============================================================================

from json import JsonValue

from .check import At, has_hidden, in_range, split_parts, token
from .codec import (
    DecodeError,
    begin_object,
    def_bool,
    def_string,
    end_object,
    expect_object,
    opt_u64,
    put_bool,
    put_opt_u64,
    put_string,
    put_u64,
    read_string,
    req_bool,
    req_string,
    req_u64,
    unknown_variant,
    write_string,
)
from .error import Rule, ValidationError
from .limits import (
    MAX_CPU_MILLIS,
    MAX_DISK_BYTES,
    MAX_MEMORY_BYTES,
    MAX_PIDS,
    MAX_REL_LEN,
    MAX_ROOT_NAME_LEN,
    MAX_WALL_MS,
)
from .refusal import INVALID_MOUNT, WALL_TIME_NOT_POSITIVE


@fieldwise_init
struct Isolation(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether a job is confined to a container or may change the machine
    (design 5.12). An absent value is `Contained`. A value this version does
    not know fails to decode, so an agent never runs a job it cannot
    classify; inside a reply that start reads as an unknown command."""

    var _v: UInt8

    # A container with the stated limits and mounts.
    comptime Contained = Isolation(_v=0)
    # The job may change the machine; the host is tainted afterwards.
    comptime Host = Isolation(_v=1)

    def is_contained(self) -> Bool:
        """Whether this is `Contained`, the value a start leaves out."""
        return self._v == 0

    def name(self) -> StaticString:
        """The wire text: `contained` or `host`."""
        if self._v == 0:
            return "contained"
        return "host"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """`contained` or `host`; any other text is refused."""
        var text = read_string(v, "isolation")
        if text == "contained":
            return Self.Contained
        if text == "host":
            return Self.Host
        raise unknown_variant("isolation", text)

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct HeldState(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Where a held run (or a held job) is in its life on the host. A text
    this version does not know reads as `Unknown`, so the rest of the message
    decodes."""

    var _v: UInt8

    # The run is starting: its container is being created, or its image is
    # still being fetched (the run holds its booking and slot).
    comptime Starting = HeldState(_v=0)
    # The container runs.
    comptime Running = HeldState(_v=1)
    # The container has exited and its result is not yet acknowledged.
    comptime ExitedUnacked = HeldState(_v=2)
    # A state this version does not know.
    comptime Unknown = HeldState(_v=3)

    def name(self) -> StaticString:
        """The wire text: `starting`, `running`, `exited_unacked` or
        `unknown`."""
        if self._v == 0:
            return "starting"
        elif self._v == 1:
            return "running"
        elif self._v == 2:
            return "exited_unacked"
        return "unknown"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The state its text names; any other text is `Unknown`."""
        var text = read_string(v, "state")
        if text == "starting":
            return Self.Starting
        if text == "running":
            return Self.Running
        if text == "exited_unacked":
            return Self.ExitedUnacked
        return Self.Unknown

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct Outcome(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a run or a job ended. A text this version does not know reads as
    `Unknown`, so the rest of the message decodes."""

    var _v: UInt8

    # The job exited with status zero.
    comptime Succeeded = Outcome(_v=0)
    # The job exited with a nonzero status; an exit status of zero is refused.
    comptime Failed = Outcome(_v=1)
    # The job was stopped or cancelled.
    comptime Killed = Outcome(_v=2)
    # The job passed its wall-time limit and was killed.
    comptime TimedOut = Outcome(_v=3)
    # The job passed its memory limit.
    comptime OutOfMemory = Outcome(_v=4)
    # No container could be started; no job ran, so an exit status of zero is
    # refused.
    comptime FailedToStart = Outcome(_v=5)
    # An outcome this version does not know.
    comptime Unknown = Outcome(_v=6)

    def name(self) -> StaticString:
        """The wire text, in snake case (`timed_out`), `unknown` for
        `Unknown`."""
        if self._v == 0:
            return "succeeded"
        elif self._v == 1:
            return "failed"
        elif self._v == 2:
            return "killed"
        elif self._v == 3:
            return "timed_out"
        elif self._v == 4:
            return "out_of_memory"
        elif self._v == 5:
            return "failed_to_start"
        return "unknown"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The outcome its text names; any other text is `Unknown`."""
        var text = read_string(v, "outcome")
        if text == "succeeded":
            return Self.Succeeded
        if text == "failed":
            return Self.Failed
        if text == "killed":
            return Self.Killed
        if text == "timed_out":
            return Self.TimedOut
        if text == "out_of_memory":
            return Self.OutOfMemory
        if text == "failed_to_start":
            return Self.FailedToStart
        return Self.Unknown

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct Ack(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The server's verdict on a run's result (and, in a `JobResultAck`, on a
    job's result). A verdict this version does not know reads as `Unknown`:
    the agent keeps the result and resends it."""

    var _v: UInt8

    # The result was recorded.
    comptime Accepted = Ack(_v=0)
    # The result was recorded earlier.
    comptime Duplicate = Ack(_v=1)
    # The allocation has moved on, or the server holds no record of the job;
    # the result is dropped either way.
    comptime Stale = Ack(_v=2)
    # The result does not match the allocation it names.
    comptime Mismatch = Ack(_v=3)
    # A verdict this version does not know.
    comptime Unknown = Ack(_v=4)

    def name(self) -> StaticString:
        """The wire text, in screaming snake case (`ACCEPTED`), `UNKNOWN` for
        `Unknown`."""
        if self._v == 0:
            return "ACCEPTED"
        elif self._v == 1:
            return "DUPLICATE"
        elif self._v == 2:
            return "STALE"
        elif self._v == 3:
            return "MISMATCH"
        return "UNKNOWN"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The verdict its text names; any other text is `Unknown` (the
        retired `UNKNOWN_LEASE` among them)."""
        var text = read_string(v, "ack")
        if text == "ACCEPTED":
            return Self.Accepted
        if text == "DUPLICATE":
            return Self.Duplicate
        if text == "STALE":
            return Self.Stale
        if text == "MISMATCH":
            return Self.Mismatch
        return Self.Unknown

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct Phase(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a host announces about itself (design 5.3). A host takes new work
    only in `Serving`. A phase text this version does not know reads as
    `Quarantined` (fail closed): skipping a phase that is not understood could
    place work on a node that is not serving."""

    var _v: UInt8

    # Normal: takes new work.
    comptime Serving = Phase(_v=0)
    # Switching sessions for a whole-machine lease.
    comptime Preparing = Phase(_v=1)
    # Switching sessions back after a whole-machine lease.
    comptime Restoring = Phase(_v=2)
    # Under memory pressure.
    comptime MemoryPressure = Phase(_v=3)
    # Announced by the agent on SIGTERM: running work finishes, nothing new
    # starts.
    comptime Draining = Phase(_v=4)
    # Held out of service. Also what a phase this version does not know reads
    # as.
    comptime Quarantined = Phase(_v=5)
    # A host job ran or a post-job check found something (design 5.12).
    comptime Tainted = Phase(_v=6)

    def name(self) -> StaticString:
        """The wire text: `serving`, `preparing`, `restoring`,
        `memory-pressure`, `draining`, `quarantined` or `tainted`."""
        if self._v == 0:
            return "serving"
        elif self._v == 1:
            return "preparing"
        elif self._v == 2:
            return "restoring"
        elif self._v == 3:
            return "memory-pressure"
        elif self._v == 4:
            return "draining"
        elif self._v == 5:
            return "quarantined"
        return "tainted"

    @staticmethod
    def parse(text: String) -> Self:
        """The phase `text` names; any other text is `Quarantined`."""
        if text == "serving":
            return Self.Serving
        if text == "preparing":
            return Self.Preparing
        if text == "restoring":
            return Self.Restoring
        if text == "memory-pressure":
            return Self.MemoryPressure
        if text == "draining":
            return Self.Draining
        if text == "tainted":
            return Self.Tainted
        return Self.Quarantined

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """`parse` of a JSON string; any other JSON kind is refused."""
        return Self.parse(read_string(v, "phase"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct StopReason(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why the server stops a job, a record it holds of the job. The agent
    stops the job whatever the reason; the reason is what the agent tells its
    operator, and says which fences a stop of a job the agent does not hold
    retires. A reason this version does not know reads as `Unknown`, so a stop
    from a newer server is still a stop."""

    var _v: UInt8

    # The job's client cancelled it.
    comptime Cancelled = StopReason(_v=0)
    # The server holds the job's end, or the end of the attempt this host ran.
    comptime Ended = StopReason(_v=1)
    # The attempt of the job on this host ended and the job was sent back to
    # the queue, or placed again elsewhere: the copy this host runs is old.
    comptime Replaced = StopReason(_v=2)
    # The server holds no record of the job, and the host has listed it for
    # longer than the most any job may run.
    comptime OrphanExpired = StopReason(_v=3)
    # The server holds no record of the job, and an operator ended it on this
    # host.
    comptime Operator = StopReason(_v=4)
    # A reason this version does not know.
    comptime Unknown = StopReason(_v=5)

    def name(self) -> StaticString:
        """The wire text, in snake case (`orphan_expired`), `unknown` for
        `Unknown`."""
        if self._v == 0:
            return "cancelled"
        elif self._v == 1:
            return "ended"
        elif self._v == 2:
            return "replaced"
        elif self._v == 3:
            return "orphan_expired"
        elif self._v == 4:
            return "operator"
        return "unknown"

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The reason its text names; any other text is `Unknown`."""
        var text = read_string(v, "reason")
        if text == "cancelled":
            return Self.Cancelled
        if text == "ended":
            return Self.Ended
        if text == "replaced":
            return Self.Replaced
        if text == "orphan_expired":
            return Self.OrphanExpired
        if text == "operator":
            return Self.Operator
        return Self.Unknown

    def write_json(self, mut buf: List[UInt8]):
        """Writes the wire text as a JSON string."""
        write_string(buf, String(self.name()))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the wire text."""
        writer.write(self.name())


@fieldwise_init
struct LogTail(Copyable, Movable):
    """The last bytes a contained job wrote to its standard output and
    standard error, kept apart. Each stream is at most `MAX_LOG_STREAM_LEN`
    bytes of UTF-8, and `truncated` says the job printed more than is kept of
    either one. Every member may be left out on the wire; all three are
    written."""

    # The tail of the job's standard output.
    var stdout: String
    # The tail of the job's standard error.
    var stderr: String
    # Whether the job printed more than the two tails hold.
    var truncated: Bool

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The tail of the object `{"stdout", "stderr", "truncated"}`, each
        member defaulted when absent."""
        expect_object(v, "log_tail")
        return Self(def_string(v, "stdout"), def_string(v, "stderr"), def_bool(v, "truncated"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"stdout":..,"stderr":..,"truncated":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "stdout", self.stdout)
        put_string(buf, sep, "stderr", self.stderr)
        put_bool(buf, sep, "truncated", self.truncated)
        end_object(buf)


@fieldwise_init
struct Limits(Copyable, Movable):
    """What the agent must enforce on a job."""

    # Thousandths of a CPU core; above zero.
    var cpu_millis: UInt64
    # Bytes of memory; above zero.
    var memory_bytes: UInt64
    # The most bytes of scratch disk the job may use, when bounded; above zero
    # and at most `MAX_DISK_BYTES` when present. An agent from before the
    # field runs the job unbounded, so a server places a job that sets it only
    # on a host that reports the `scratch-quota` capability.
    var disk_bytes: Optional[UInt64]
    # The most processes the job may hold, when bounded; above zero when
    # present.
    var pids: Optional[UInt64]
    # The wall-time limit in milliseconds; above zero and at most
    # `MAX_WALL_MS`.
    var wall_ms: UInt64

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The limits of the object `{"cpu_millis", "memory_bytes",
        "disk_bytes"?, "pids"?, "wall_ms"}`."""
        expect_object(v, "limits")
        return Self(
            req_u64(v, "cpu_millis"),
            req_u64(v, "memory_bytes"),
            opt_u64(v, "disk_bytes"),
            opt_u64(v, "pids"),
            req_u64(v, "wall_ms"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the limits, leaving out an absent `disk_bytes` or `pids`."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "cpu_millis", self.cpu_millis)
        put_u64(buf, sep, "memory_bytes", self.memory_bytes)
        put_opt_u64(buf, sep, "disk_bytes", self.disk_bytes)
        put_opt_u64(buf, sep, "pids", self.pids)
        put_u64(buf, sep, "wall_ms", self.wall_ms)
        end_object(buf)

    def check(self, at: At) raises ValidationError:
        """Every limit in its range: CPU, memory and wall time above zero and
        within their caps, a present disk or process bound too. A zero wall
        time reports `WALL_TIME_NOT_POSITIVE`."""
        in_range(at.at("limits.cpu_millis"), self.cpu_millis, 1, MAX_CPU_MILLIS)
        in_range(at.at("limits.memory_bytes"), self.memory_bytes, 1, MAX_MEMORY_BYTES)
        if self.disk_bytes:
            in_range(at.at("limits.disk_bytes"), self.disk_bytes.value(), 1, MAX_DISK_BYTES)
        if self.pids:
            in_range(at.at("limits.pids"), self.pids.value(), 1, MAX_PIDS)
        if self.wall_ms == 0:
            raise ValidationError("limits.wall_ms", Rule.OutOfRange, WALL_TIME_NOT_POSITIVE)
        in_range(at.at("limits.wall_ms"), self.wall_ms, 1, MAX_WALL_MS)


@fieldwise_init
struct Mount(Copyable, Movable):
    """A host directory made visible to a job: a path under a root the
    agent's own configuration names, never a path from the message alone. The
    agent looks the root name up in its own table and canonicalises the
    result against the root before it mounts anything."""

    # The name of one of the agent's configured roots: `[A-Za-z0-9._-]`,
    # leading alphanumeric, at most `MAX_ROOT_NAME_LEN` bytes.
    var root_name: String
    # The path below that root: relative, split on `/` alone, every part a
    # name (no empty, `.` or `..` part), no `\`, `:` or `,`, and none of the
    # characters free text refuses. At most `MAX_REL_LEN` bytes.
    var rel: String
    # Whether the job sees the directory read-only.
    var ro: Bool

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """The mount of the object `{"root_name", "rel", "ro"}`."""
        expect_object(v, "mounts")
        return Self(req_string(v, "root_name"), req_string(v, "rel"), req_bool(v, "ro"))

    def write_json(self, mut buf: List[UInt8]):
        """Writes `{"root_name":..,"rel":..,"ro":..}`."""
        var sep = begin_object(buf)
        put_string(buf, sep, "root_name", self.root_name)
        put_string(buf, sep, "rel", self.rel)
        put_bool(buf, sep, "ro", self.ro)
        end_object(buf)

    def validate(self) raises ValidationError:
        """Checks the mount without touching the file system, under the code
        `INVALID_MOUNT`."""
        self.check(At("mounts", INVALID_MOUNT))

    def check(self, at: At) raises ValidationError:
        """The root name as a token, then the path: not empty, within its cap,
        no unsafe character, not leaving the root (`Escapes` for a leading `/`
        or a `..` part) and no empty or `.` part (`Empty`)."""
        token(at.at("mounts.root_name"), self.root_name, MAX_ROOT_NAME_LEN)
        var rel = at.at("mounts.rel")
        var n = self.rel.byte_length()
        if n == 0:
            raise rel.fail(Rule.Empty)
        if n > MAX_REL_LEN:
            raise rel.fail(Rule.TooLong)
        if has_hidden(self.rel) or _has_option_byte(self.rel):
            raise rel.fail(Rule.BadChars)
        var parts = split_parts(self.rel, 0x2F)
        var escapes = self.rel.as_bytes()[0] == 0x2F
        for part in parts:
            if part == "..":
                escapes = True
        if escapes:
            raise rel.fail(Rule.Escapes)
        for part in parts:
            if part.byte_length() == 0 or part == ".":
                raise rel.fail(Rule.Empty)


def _has_option_byte(text: String) -> Bool:
    """Whether `text` holds `:`, `,` or `\\`, which could add a field to a
    mount option string."""
    for b in text.as_bytes():
        if b == 0x3A or b == 0x2C or b == 0x5C:
            return True
    return False
