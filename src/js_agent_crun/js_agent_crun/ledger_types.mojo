# =============================================================================
# ledger_types.mojo: the values of the sidecar ledger: the sidecar `Entry` and
# the bytes it is written as, what reading one found, and the report of the
# start-up pass.
#
# The port of the types of `crates/js-agent/src/crun/ledger.rs` (`Phase`,
# `Booked`, `Supervisor`, `Entry`, `Left`, `LedgerError`, `Read`, `Survey`,
# `Reason`, `Removed`, `Failed`, `SweepReport`) and of the `serde_json::to_vec`
# of an `Entry`.
#
# The writer makes the bytes serde_json gives the Rust entry: compact, the
# members in the order the struct declares them, a member that is none left
# out, the labels in the byte order of their keys, `gpus` always written, the
# strings escaped as komira's `json.write_json_string` does (the table of
# serde_json). A Rust agent reads what this writes (its reader refuses unknown
# members, so none is added), and this package reads what Rust writes.
#
# Differences from Rust: the paths of an entry are `String`s (a Mojo `String`
# holds UTF-8, as the paths the JSON can carry); `labels` is js_types'
# `TextMap` (ordered by key bytes, as the `BTreeMap`); `LedgerIoError` (the
# `io::Error` of the ledger's calls) carries the three kinds the code tells
# apart, and the text of the system call as komira's `libc` words it
# (`<call>: <ERRNO NAME> (errno <n>)`), not the operating system's message; the
# `Swept<T>` of Rust (the report and the values `judge` made) is the
# `SweepHost`, which keeps the values it made itself.
# =============================================================================

from json import write_json_string, write_u64_dec

from js_types import TextMap

from .labels import LABEL_AGENT

comptime LEDGER_DIR: StaticString = "oci-labels"
"""The directory of the sidecars, in the store's scratch directory."""
comptime SUFFIX: StaticString = ".json"
"""What a sidecar's name ends with."""
comptime MAX_BYTES: Int = 64 * 1024
"""The longest sidecar that is read: a lease's labels are far smaller."""
comptime VERSION: UInt32 = 2
"""The version of the sidecar's form: version 2 adds the fields of a run that a
successor can take over."""
comptime OLDEST: UInt32 = 1
"""The oldest form that is still read: version 1 has none of the version 2
fields, and its lease is removed, not taken over."""
comptime TORN: StaticString = "its sidecar is empty or cut short: the host stopped before it was written out"
"""Why a torn sidecar's lease is removed."""


struct Phase(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How far a lease had come when its sidecar was last written."""

    var _v: Int

    comptime STARTING = Phase(0)
    """The lease is being made, or is made and its container not started."""
    comptime RUNNING = Phase(1)
    """The supervisor of the container answered: the run runs, or ran."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def text(self) -> String:
        """The word the form spells it as: `starting` or `running`."""
        if self._v == 0:
            return "starting"
        return "running"

    def write_to(self, mut writer: Some[Writer]):
        """Writes the word the form spells it as."""
        writer.write(self.text())


struct Booked(Copyable, Equatable, Movable, Writable):
    """What a run booked, as the labels say it."""

    var cpu_millis: UInt64
    """Thousandths of a CPU core."""
    var memory_bytes: UInt64
    """Bytes of memory."""
    var disk_bytes: Optional[UInt64]
    """Bytes of scratch disk; none when the run named none."""
    var gpus: List[UInt32]
    """The GPU indices."""
    var slot: UInt32
    """The slot the run holds."""

    def __init__(
        out self,
        cpu_millis: UInt64,
        memory_bytes: UInt64,
        disk_bytes: Optional[UInt64],
        var gpus: List[UInt32],
        slot: UInt32,
    ):
        self.cpu_millis = cpu_millis
        self.memory_bytes = memory_bytes
        self.disk_bytes = disk_bytes
        self.gpus = gpus^
        self.slot = slot

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.disk_bytes == other.disk_bytes
            and self.gpus == other.gpus
            and self.slot == other.slot
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the booking as `cpu/memory/disk/gpus/slot` for a message."""
        writer.write("booked(", self.cpu_millis, " millis, ", self.memory_bytes, " bytes, slot ", self.slot, ")")


@fieldwise_init
struct Supervisor(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The supervisor process of a run: its pid and its start time."""

    var pid: UInt32
    """The process id."""
    var start: UInt64
    """The start time in clock ticks since boot."""

    def __eq__(self, other: Self) -> Bool:
        return self.pid == other.pid and self.start == other.start


struct Entry(Copyable, Equatable, Movable, Writable):
    """One lease's sidecar. The fields after `labels` are those of version 2: a
    sidecar of version 1 has none of them, and one of version 2 written before
    the lease's container started has no `started_wall_ms` and no
    `supervisor`."""

    var version: UInt32
    """The form of this file; a sidecar of another is not read."""
    var agent: String
    """The id the agent that made the lease registered under."""
    var run_id: String
    """The run's id."""
    var name: String
    """The lease's name: its directory and cgroup are named so, and so is this
    file."""
    var labels: TextMap
    """The labels of the container, the agent's own among them."""
    var state: Optional[Phase]
    """How far the lease had come."""
    var allocation: Optional[String]
    """The lease id of the run (the allocation id of a job start)."""
    var booked: Optional[Booked]
    """What the run booked."""
    var started_wall_ms: Optional[UInt64]
    """When the container started, in milliseconds since the Unix epoch."""
    var wall_ms: Optional[UInt64]
    """The wall-time limit of the run in milliseconds."""
    var lease_dir: Optional[String]
    """The lease's directory."""
    var cgroup: Optional[String]
    """The lease's cgroup directory."""
    var scratch: Optional[String]
    """The run's scratch directory."""
    var exit_record: Optional[String]
    """The file the supervisor writes the container's end in."""
    var image_digest: Optional[String]
    """The digest of the run's image."""
    var supervisor: Optional[Supervisor]
    """The supervisor process."""

    def __init__(
        out self,
        version: UInt32,
        var agent: String,
        var run_id: String,
        var name: String,
        var labels: TextMap,
    ):
        """An entry of `version` with none of the optional members: what a
        reader starts from."""
        self.version = version
        self.agent = agent^
        self.run_id = run_id^
        self.name = name^
        self.labels = labels^
        self.state = None
        self.allocation = None
        self.booked = None
        self.started_wall_ms = None
        self.wall_ms = None
        self.lease_dir = None
        self.cgroup = None
        self.scratch = None
        self.exit_record = None
        self.image_digest = None
        self.supervisor = None

    @staticmethod
    def new(agent: String, run_id: String, name: String, labels: TextMap) -> Self:
        """The sidecar of the lease `name` of `run_id`, made by `agent`, which
        carries `labels` (and the agent's own label, whatever `labels` says of
        it), in the state `Phase.STARTING` with none of the other version 2
        fields."""
        var all = labels.copy()
        _ = all.insert(String(LABEL_AGENT), agent.copy())
        var made = Self(VERSION, agent.copy(), run_id.copy(), name.copy(), all^)
        made.state = Optional[Phase](Phase.STARTING)
        return made^

    def running(self, started_wall_ms: UInt64, supervisor: Supervisor) -> Self:
        """This sidecar once the container started at `started_wall_ms` under
        `supervisor`; nothing else changes."""
        var made = self.copy()
        made.state = Optional[Phase](Phase.RUNNING)
        made.started_wall_ms = Optional[UInt64](started_wall_ms)
        made.supervisor = Optional[Supervisor](supervisor)
        return made^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.version == other.version
            and self.agent == other.agent
            and self.run_id == other.run_id
            and self.name == other.name
            and self.labels == other.labels
            and self.state == other.state
            and self.allocation == other.allocation
            and self.booked == other.booked
            and self.started_wall_ms == other.started_wall_ms
            and self.wall_ms == other.wall_ms
            and self.lease_dir == other.lease_dir
            and self.cgroup == other.cgroup
            and self.scratch == other.scratch
            and self.exit_record == other.exit_record
            and self.image_digest == other.image_digest
            and self.supervisor == other.supervisor
        )

    def to_json(self) -> List[UInt8]:
        """The bytes `serde_json::to_vec` gives the Rust entry: compact, the
        members in the order the struct declares them, the members that are
        none left out, the labels in key order, `gpus` always written."""
        var out = List[UInt8]()
        _put(out, '{"version":')
        write_u64_dec(out, UInt64(self.version))
        _put(out, ',"agent":')
        write_json_string(out, self.agent)
        _put(out, ',"run_id":')
        write_json_string(out, self.run_id)
        _put(out, ',"name":')
        write_json_string(out, self.name)
        _put(out, ',"labels":{')
        var keys = self.labels.keys()
        for i in range(len(keys)):
            if i > 0:
                _put(out, ",")
            write_json_string(out, keys[i])
            _put(out, ":")
            write_json_string(out, self.labels.get(keys[i]).value())
        _put(out, "}")
        if self.state:
            _put(out, ',"state":')
            write_json_string(out, self.state.value().text())
        _member(out, "allocation", self.allocation)
        if self.booked:
            _put(out, ',"booked":')
            _booked_json(out, self.booked.value())
        _number(out, "started_wall_ms", self.started_wall_ms)
        _number(out, "wall_ms", self.wall_ms)
        _member(out, "lease_dir", self.lease_dir)
        _member(out, "cgroup", self.cgroup)
        _member(out, "scratch", self.scratch)
        _member(out, "exit_record", self.exit_record)
        _member(out, "image_digest", self.image_digest)
        if self.supervisor:
            _put(out, ',"supervisor":{"pid":')
            write_u64_dec(out, UInt64(self.supervisor.value().pid))
            _put(out, ',"start":')
            write_u64_dec(out, self.supervisor.value().start)
            _put(out, "}")
        _put(out, "}")
        return out^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the compact JSON text of the entry."""
        var bytes = self.to_json()
        writer.write(String(unsafe_from_utf8=Span(bytes)))


def _put(mut out: List[UInt8], text: String):
    """Appends the bytes of `text`."""
    out.extend(Span(text.as_bytes()))


def _member(mut out: List[UInt8], name: String, value: Optional[String]):
    """Appends `,"name":"value"` when there is a value."""
    if value:
        _put(out, ',"' + name + '":')
        write_json_string(out, value.value())


def _number(mut out: List[UInt8], name: String, value: Optional[UInt64]):
    """Appends `,"name":n` when there is a value."""
    if value:
        _put(out, ',"' + name + '":')
        write_u64_dec(out, value.value())


def _booked_json(mut out: List[UInt8], booked: Booked):
    """The booking's object: `disk_bytes` only when present, `gpus` always."""
    _put(out, '{"cpu_millis":')
    write_u64_dec(out, booked.cpu_millis)
    _put(out, ',"memory_bytes":')
    write_u64_dec(out, booked.memory_bytes)
    if booked.disk_bytes:
        _put(out, ',"disk_bytes":')
        write_u64_dec(out, booked.disk_bytes.value())
    _put(out, ',"gpus":[')
    for i in range(len(booked.gpus)):
        if i > 0:
            _put(out, ",")
        write_u64_dec(out, UInt64(booked.gpus[i]))
    _put(out, '],"slot":')
    write_u64_dec(out, UInt64(booked.slot))
    _put(out, "}")


struct LeftKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Which of the two ways a file of the ledger is left alone."""

    var _v: Int

    comptime MALFORMED = LeftKind(0)
    """Not a well-formed sidecar of the name it carries."""
    comptime FOREIGN = LeftKind(1)
    """A well-formed sidecar of another agent."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct Left(Copyable, Equatable, Movable, Writable):
    """A file of the ledger that was left alone, and why."""

    var kind: LeftKind
    """`MALFORMED` or `FOREIGN`."""
    var path: String
    """The file."""
    var why: String
    """What is wrong with it (`MALFORMED`); empty for `FOREIGN`."""
    var agent: String
    """The id of the agent it names (`FOREIGN`); empty for `MALFORMED`."""

    def __init__(out self, kind: LeftKind, var path: String, var why: String, var agent: String):
        self.kind = kind
        self.path = path^
        self.why = why^
        self.agent = agent^

    @staticmethod
    def malformed(path: String, why: String) -> Self:
        """A file that is not a well-formed sidecar of the name it carries."""
        return Self(LeftKind.MALFORMED, path.copy(), why.copy(), String())

    @staticmethod
    def foreign(path: String, agent: String) -> Self:
        """A well-formed sidecar of the agent `agent`."""
        return Self(LeftKind.FOREIGN, path.copy(), String(), agent.copy())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.why == other.why
            and self.agent == other.agent
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<path>: <why>` or `<path>: another agent's (<agent>)`."""
        if self.kind == LeftKind.MALFORMED:
            writer.write(self.path, ": ", self.why)
        else:
            writer.write(self.path, ": another agent's (", self.agent, ")")


struct LedgerError(Copyable, Equatable, Movable, Writable):
    """Why the ledger's directory could not be made or listed."""

    var path: String
    """The directory."""
    var why: String
    """The reason."""

    def __init__(out self, var path: String, var why: String):
        self.path = path^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.why == other.why

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<path>: <why>`."""
        writer.write(self.path, ": ", self.why)


struct IoErrorKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The kinds of a failed call of the ledger that the code tells apart."""

    var _v: Int

    comptime INVALID_INPUT = IoErrorKind(0)
    """The name is not a lease's."""
    comptime ALREADY_EXISTS = IoErrorKind(1)
    """A sidecar of that name exists: one name is never recorded twice."""
    comptime OTHER = IoErrorKind(2)
    """Any other failure of a system call."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct LedgerIoError(Copyable, Equatable, Movable, Writable):
    """Why a sidecar could not be recorded, rewritten or forgotten."""

    var kind: IoErrorKind
    """Which failure."""
    var message: String
    """The text: for `INVALID_INPUT`, `<name, quoted> is not a lease name`."""

    def __init__(out self, kind: IoErrorKind, var message: String):
        self.kind = kind
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.message == other.message

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct ReadKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What reading one sidecar found."""

    var _v: Int

    comptime MINE = ReadKind(0)
    """This agent's."""
    comptime FOREIGN = ReadKind(1)
    """Another agent's."""
    comptime MALFORMED = ReadKind(2)
    """Not a sidecar."""
    comptime TORN = ReadKind(3)
    """A sidecar of this agent's lease name whose body a host's stop lost: the
    sidecar of that lease in the state starting, with no labels but the
    agent's."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct Read(Copyable, Equatable, Movable, Writable):
    """What reading one sidecar found: a kind, the entry (for every kind but
    `MALFORMED`) and the reason (for `MALFORMED`)."""

    var kind: ReadKind
    """What it is."""
    var entry: Optional[Entry]
    """The entry; none for `MALFORMED`."""
    var why: String
    """What is wrong with the file (`MALFORMED`); empty otherwise."""

    def __init__(out self, kind: ReadKind, var entry: Optional[Entry], var why: String):
        self.kind = kind
        self.entry = entry^
        self.why = why^

    @staticmethod
    def mine(var entry: Entry) -> Self:
        """This agent's sidecar."""
        return Self(ReadKind.MINE, Optional[Entry](entry^), String())

    @staticmethod
    def foreign(var entry: Entry) -> Self:
        """Another agent's sidecar."""
        return Self(ReadKind.FOREIGN, Optional[Entry](entry^), String())

    @staticmethod
    def malformed(why: String) -> Self:
        """A file that is not a sidecar, and why."""
        return Self(ReadKind.MALFORMED, Optional[Entry](), why.copy())

    @staticmethod
    def torn(var entry: Entry) -> Self:
        """A torn sidecar, as the entry of its lease in the state starting."""
        return Self(ReadKind.TORN, Optional[Entry](entry^), String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.entry == other.entry and self.why == other.why

    def write_to(self, mut writer: Some[Writer]):
        """Writes the kind and the entry or the reason."""
        if self.kind == ReadKind.MALFORMED:
            writer.write("malformed: ", self.why)
            return
        var label = String("mine")
        if self.kind == ReadKind.FOREIGN:
            label = "foreign"
        elif self.kind == ReadKind.TORN:
            label = "torn"
        writer.write(label, ": ", self.entry.value())


struct Survey(Copyable, Movable):
    """The sidecars found: this agent's, and the files left alone."""

    var mine: List[Entry]
    """This agent's sidecars, in file-name order."""
    var torn: List[Entry]
    """The torn sidecars of this agent's lease names, in file-name order."""
    var left: List[Left]
    """The files left alone."""

    def __init__(out self):
        self.mine = List[Entry]()
        self.torn = List[Entry]()
        self.left = List[Left]()


struct ReasonKind(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Why the start-up pass removed a lease of this agent instead of taking it
    over."""

    var _v: Int

    comptime OLD_FORM = ReasonKind(0)
    """Its sidecar is of version 1, which records nothing a successor could
    take over."""
    comptime NEVER_RAN = ReasonKind(1)
    """Its container never started (its sidecar is not in the state running)."""
    comptime INCONSISTENT = ReasonKind(2)
    """Its sidecar is in the state running, but a check of it failed."""
    comptime NO_RECORD = ReasonKind(3)
    """A lease of this agent's name prefix that has no sidecar at all."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


struct Reason(Copyable, Equatable, Movable, Writable):
    """Why the start-up pass removed a lease of this agent instead of taking it
    over."""

    var kind: ReasonKind
    """Which reason."""
    var why: String
    """The failed check (`INCONSISTENT`); empty otherwise."""

    def __init__(out self, kind: ReasonKind, var why: String):
        self.kind = kind
        self.why = why^

    @staticmethod
    def old_form() -> Self:
        """Its sidecar is of version 1."""
        return Self(ReasonKind.OLD_FORM, String())

    @staticmethod
    def never_ran() -> Self:
        """Its container never started."""
        return Self(ReasonKind.NEVER_RAN, String())

    @staticmethod
    def inconsistent(why: String) -> Self:
        """Its record does not hold, as `why` says."""
        return Self(ReasonKind.INCONSISTENT, why.copy())

    @staticmethod
    def no_record() -> Self:
        """Nothing records the lease."""
        return Self(ReasonKind.NO_RECORD, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text of the report line: `its record is of an old
        form`, `its container never started`, `its record does not hold:
        <why>` or `nothing records it`."""
        if self.kind == ReasonKind.OLD_FORM:
            writer.write("its record is of an old form")
        elif self.kind == ReasonKind.NEVER_RAN:
            writer.write("its container never started")
        elif self.kind == ReasonKind.INCONSISTENT:
            writer.write("its record does not hold: ", self.why)
        else:
            writer.write("nothing records it")


struct Removed(Copyable, Equatable, Movable):
    """A lease the start-up pass removed."""

    var run_id: String
    """The run it was made for."""
    var name: String
    """The lease's name."""
    var labels: TextMap
    """The labels the run's container carried (none for a lease with no
    sidecar)."""
    var reason: Reason
    """Why it was removed and not taken over."""

    def __init__(out self, var run_id: String, var name: String, var labels: TextMap, var reason: Reason):
        self.run_id = run_id^
        self.name = name^
        self.labels = labels^
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.run_id == other.run_id
            and self.name == other.name
            and self.labels == other.labels
            and self.reason == other.reason
        )


struct Failed(Copyable, Equatable, Movable):
    """A lease of this agent that the start-up pass could not remove: its
    sidecar stays, and the next start tries again."""

    var run_id: String
    """The run it was made for."""
    var name: String
    """The lease's name."""
    var why: String
    """What went wrong."""

    def __init__(out self, var run_id: String, var name: String, var why: String):
        self.run_id = run_id^
        self.name = name^
        self.why = why^

    def __eq__(self, other: Self) -> Bool:
        return self.run_id == other.run_id and self.name == other.name and self.why == other.why


struct SweepReport(Copyable, Equatable, Movable):
    """What the start-up pass over the ledger did. A new report is empty."""

    var adopted: List[String]
    """The runs of earlier processes of this agent that were taken over."""
    var removed: List[Removed]
    """The leases of earlier processes of this agent that were removed."""
    var failed: List[Failed]
    """The leases of this agent that could not be removed."""
    var left: List[Left]
    """The files of the ledger that are not this agent's, or not sidecars."""

    def __init__(out self):
        self.adopted = List[String]()
        self.removed = List[Removed]()
        self.failed = List[Failed]()
        self.left = List[Left]()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.adopted == other.adopted
            and self.removed == other.removed
            and self.failed == other.failed
            and self.left == other.left
        )


trait SweepHost(Movable, Deinitable):
    """What the start-up pass asks of the caller: whether a lease is taken
    over, and the removal of the lease that is not. The caller keeps the
    values it makes for the leases it takes over (the `Swept<T>` of Rust)."""

    def judge(mut self, entry: Entry) -> Optional[Reason]:
        """Takes over the lease of `entry` (none: its sidecar and lease stay)
        or says why it is not (the pass then removes it). Called once for each
        sidecar of this agent that is not torn, in file-name order, between
        the removals of the ones before it."""
        ...

    def tear_down(mut self, entry: Entry) -> Optional[String]:
        """Removes what the lease of `entry` made; none when it is removed,
        else what went wrong (the sidecar then stays). Called once for each
        lease that is not taken over."""
        ...
