# =============================================================================
# js_job_service/validate_fault.mojo -- why a submitted job is refused, and
# the job that passed every check
# =============================================================================
#
# The port of `Fault` and `Valid` of crates/js-lease-server/src/job_api/
# validate.rs, and of `refused` of submit.rs (the answer to a submitted job
# that a `Fault` refuses).
#
# Differences from the Rust code:
# - `Fault` is a tagged struct (`kind` is one of the `Fault.*` constants, the
#   other fields hold the payload of the variant); build one with the
#   constructors `Fault.job_id`, `Fault.field`, `Fault.wire`, `Fault.port`,
#   `Fault.entry`, `Fault.no_source`, `Fault.wall_not_positive` and
#   `Fault.wall_above_ceiling`. A field a variant does not carry is empty.
# - `refused(fault)` of submit.rs is `Fault.status()`, which lives here so
#   that the checks and their refusal are read together.
# - `Valid.priority` is `Int32` (Rust `i32`), the wall limit of a spec is read
#   in seconds, and the `Valid` is compared with `same_as` (a `Valid` holds a
#   `JobSpec`, whose `==` is the strict one).
# =============================================================================

from js_jobs import JobId, JobSpec
from js_proto.job import RefusalCode
from js_types import JobIdFault, Requirements

from js_job_service.status import CallStatus

comptime WALL_NOT_POSITIVE_TEXT = "the job has no wall limit, or one of 0"
"""The message of the refusal of a job with no wall limit, or one of 0."""

comptime WALL_ABOVE_CEILING_TEXT = "the job's wall limit is above the service's ceiling"
"""The message of the refusal of a wall limit above the service's ceiling."""


struct Fault(Copyable, Equatable, Movable, Writable):
    """Why a submitted job is refused: the first field, in the message's
    order, that is not valid. A field is named by its JSON name, as the
    gateway names it; a fault never holds a value of the request."""

    # `kind` of `Fault.job_id`: the client's job id is not a job id.
    comptime JOB_ID: UInt8 = 0
    # `kind` of `Fault.field`: the field is not valid.
    comptime FIELD: UInt8 = 1
    # `kind` of `Fault.wire`: the field breaks a rule whose code the answer carries.
    comptime WIRE: UInt8 = 2
    # `kind` of `Fault.port`: a port of `spec.ports`.
    comptime PORT: UInt8 = 3
    # `kind` of `Fault.entry`: an entry of `spec.layers`, `spec.mounts` or `spec.hostPorts`.
    comptime ENTRY: UInt8 = 4
    # `kind` of `Fault.no_source`: an entry with no source this server knows.
    comptime NO_SOURCE: UInt8 = 5
    # `kind` of `Fault.wall_not_positive`.
    comptime WALL_NOT_POSITIVE: UInt8 = 6
    # `kind` of `Fault.wall_above_ceiling`.
    comptime WALL_ABOVE_CEILING: UInt8 = 7

    var kind: UInt8
    """Which variant: one of the `Fault.*` constants."""
    var why: JobIdFault
    """JOB_ID: why the id is not a job id (the fault names an offset, never
    the id). `JobIdFault.Empty()` for every other kind."""
    var name: String
    """FIELD, WIRE, PORT, ENTRY: the field by its JSON name (for PORT and
    ENTRY the field below the entry, `provider.ref` among them). NO_SOURCE and
    ENTRY: the list, `layers`, `mounts` or `hostPorts`, is in `group`."""
    var code: String
    """WIRE: the code the answer carries (a rule of the wire's check of a
    start, or of this module's own)."""
    var group: String
    """ENTRY, NO_SOURCE: the list `spec.<group>` the entry is in."""
    var at: Int
    """PORT, ENTRY, NO_SOURCE: the index of the entry."""

    def __init__(
        out self,
        *,
        kind: UInt8,
        why: JobIdFault,
        var name: String,
        var code: String,
        var group: String,
        at: Int,
    ):
        """The fault of `kind` with these members (use the constructors
        below)."""
        self.kind = kind
        self.why = why
        self.name = name^
        self.code = code^
        self.group = group^
        self.at = at

    @staticmethod
    def job_id(why: JobIdFault) -> Fault:
        """The client's job id is not a job id, and why."""
        return Fault(
            kind=Self.JOB_ID,
            why=why,
            name=String(),
            code=String(),
            group=String(),
            at=0,
        )

    @staticmethod
    def field(name: StringSlice) -> Fault:
        """The field `name`, by its JSON name, is not valid."""
        return Fault(
            kind=Self.FIELD,
            why=JobIdFault.Empty(),
            name=String(name),
            code=String(),
            group=String(),
            at=0,
        )

    @staticmethod
    def wire(name: StringSlice, code: StringSlice) -> Fault:
        """The field `name` breaks a rule whose code the answer carries."""
        return Fault(
            kind=Self.WIRE,
            why=JobIdFault.Empty(),
            name=String(name),
            code=String(code),
            group=String(),
            at=0,
        )

    @staticmethod
    def port(at: Int, name: StringSlice) -> Fault:
        """The field `name` of the port at index `at` of `spec.ports`."""
        return Fault(
            kind=Self.PORT,
            why=JobIdFault.Empty(),
            name=String(name),
            code=String(),
            group=String(),
            at=at,
        )

    @staticmethod
    def entry(group: StringSlice, at: Int, name: StringSlice) -> Fault:
        """The field `name` (a path below the entry for a provider source's
        field: `provider.provider`, `provider.ref`) of the entry at index `at`
        of the list `spec.<group>`."""
        return Fault(
            kind=Self.ENTRY,
            why=JobIdFault.Empty(),
            name=String(name),
            code=String(),
            group=String(group),
            at=at,
        )

    @staticmethod
    def no_source(group: StringSlice, at: Int) -> Fault:
        """The entry at index `at` of the list `spec.<group>` has no source
        this server knows: none was given, or one a later release added."""
        return Fault(
            kind=Self.NO_SOURCE,
            why=JobIdFault.Empty(),
            name=String(),
            code=String(),
            group=String(group),
            at=at,
        )

    @staticmethod
    def wall_not_positive() -> Fault:
        """The wall limit is absent or 0."""
        return Fault(
            kind=Self.WALL_NOT_POSITIVE,
            why=JobIdFault.Empty(),
            name=String(),
            code=String(),
            group=String(),
            at=0,
        )

    @staticmethod
    def wall_above_ceiling() -> Fault:
        """The wall limit is above the ceiling."""
        return Fault(
            kind=Self.WALL_ABOVE_CEILING,
            why=JobIdFault.Empty(),
            name=String(),
            code=String(),
            group=String(),
            at=0,
        )

    def status(self) -> CallStatus:
        """The answer to a submitted job this fault refuses (`refused` of
        submit.rs): INVALID_ARGUMENT `field: <field>` for a field, with the
        code after a second colon for a wire fault, the port, the entry or the
        missing source named by index; the two wall limit faults are refusals
        (`wall-time-not-positive`, `wall-time-above-ceiling`) that carry their
        code in the status's details."""
        if self.kind == Self.JOB_ID:
            return CallStatus.invalid_argument(
                String("field: spec.jobId: ", self.why)
            )
        if self.kind == Self.FIELD:
            return CallStatus.invalid_argument(String("field: ", self.name))
        if self.kind == Self.WIRE:
            return CallStatus.invalid_argument(
                String("field: ", self.name, ": ", self.code)
            )
        if self.kind == Self.PORT:
            return CallStatus.invalid_argument(
                String("field: spec.ports[", self.at, "].", self.name)
            )
        if self.kind == Self.ENTRY:
            return CallStatus.invalid_argument(
                String(
                    "field: spec.", self.group, "[", self.at, "].", self.name
                )
            )
        if self.kind == Self.NO_SOURCE:
            return CallStatus.invalid_argument(
                String(
                    "field: spec.",
                    self.group,
                    "[",
                    self.at,
                    "]: no source this server knows",
                )
            )
        if self.kind == Self.WALL_NOT_POSITIVE:
            return CallStatus.refused(
                RefusalCode(RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE),
                String(WALL_NOT_POSITIVE_TEXT),
            )
        return CallStatus.refused(
            RefusalCode(RefusalCode.REFUSAL_CODE_WALL_TIME_ABOVE_CEILING),
            String(WALL_ABOVE_CEILING_TEXT),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.why == other.why
            and self.name == other.name
            and self.code == other.code
            and self.group == other.group
            and self.at == other.at
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the status this fault is answered with."""
        writer.write(self.status().message)


struct Valid(Copyable, Movable):
    """A submitted job that passed every check."""

    var id: Optional[JobId]
    """The client's id; none for the store to mint one."""
    var spec: JobSpec
    """The job as the tables record it."""
    var priority: Int32
    """Its priority, which is not part of the job."""
    var wanted: Requirements
    """What admission asks of a host."""

    def __init__(
        out self,
        var id: Optional[JobId],
        var spec: JobSpec,
        priority: Int32,
        var wanted: Requirements,
    ):
        """The valid job `spec` of the client's `id`, at `priority`, asking
        admission for `wanted`."""
        self.id = id^
        self.spec = spec^
        self.priority = priority
        self.wanted = wanted^

    def same_as(self, other: Valid) -> Bool:
        """Whether both hold the same id, the same job (strictly: files
        compared as `JobSpec ==` compares them), the same priority and the
        same requirements."""
        if Bool(self.id) != Bool(other.id):
            return False
        if Bool(self.id) and self.id.value() != other.id.value():
            return False
        return (
            self.spec == other.spec
            and self.priority == other.priority
            and self.wanted == other.wanted
        )
