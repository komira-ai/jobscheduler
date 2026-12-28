# =============================================================================
# command.mojo: work sent down to the agent: `Command`, and the `JobSpec` the
# agent makes of a job start and hands its runtimes.
#
# The port of crates/js-agent-wire/src/command.rs, and of `native::check_job`
# of native.rs, which needs `JobSpec`.
#
# Differences from Rust, and why:
#
#   - `Isolation`, `Limits` and `Mount` live in `vocab.mojo` (the Rust modules
#     read each other in a cycle, which a Mojo package does not allow).
#   - `native::check_job` is the module function `check_native_job(job,
#     native)` here.
#   - `Command` is a struct with a `kind` (`Command.JOB_START`,
#     `Command.JOB_STOP`, `Command.UNKNOWN`) and the payload fields of the
#     variants: `start` (the `JobStartSpec` of a job start), `job_id` and
#     `reason` (a job stop). The constructors are `Command.job_start(spec)`,
#     `Command.job_stop(job_id, reason)` and `Command.unknown()`.
#   - `Command.from_json` reads what serde reads for the tagged enum: the
#     `type` member picks the variant, a tag it does not know is `Unknown`
#     (`#[serde(other)]`) whatever else the object holds, and a known tag with
#     a body that does not decode is refused. A reply that must not lose the
#     commands beside a bad one reads each with `Command.lenient`, which maps
#     a refusal to `Unknown` as the Rust reply's `commands_or_unknown` does.
#   - `Command` and `JobSpec` have no `==`: nothing in the Rust logic compares
#     them; tests compare their encoded text.
#   - Rust's `Debug` of a `JobSpec` (a derived one that prints the files
#     through `RunFile`'s redacting `Debug`) is not ported; `RunFile.write_to`
#     is the redaction.
# =============================================================================

from json import JsonValue
from js_types import Arch, JobNetwork, Os, PortMap, TextMap

from .check import At, count, distinct_strings, distinct_u64, ident, in_range
from .check import args as check_args
from .check import labels as check_labels
from .codec import (
    last_wins,
    DecodeError,
    begin_array,
    begin_object,
    def_items,
    def_string,
    def_strings,
    def_text_map,
    def_u32s,
    def_u64,
    def_value,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    opt_string,
    opt_value,
    parse_document,
    put_string,
    put_strings,
    put_text_map,
    put_u32s,
    put_u64,
    read_string,
    req_string,
    req_value,
    text_of,
)
from .error import Rule, ValidationError
from .files import RunFile, validate_files
from .image import bundle as check_bundle_name
from .image import bundle_pinned
from .image import image as check_image
from .image import pinned as check_pinned
from .limits import MAX_GPUS, MAX_MOUNTS
from .native import BUNDLE_PROGRAM_PREFIX
from .network import (
    JOB_PORTS,
    check_ports,
    read_job_network,
    read_port_map,
    write_job_network,
    write_port_maps,
)
from .refusal import (
    BUNDLE_DIGEST_REQUIRED,
    IMAGE_DIGEST_REQUIRED,
    INVALID_BUNDLE,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_MOUNT,
    INVALID_PROGRAM,
    INVALID_REPLY,
    LIMITS_EXCEED_SHAPE,
)
from .run import NativeSpec, RunSpec
from .shape import WireShape
from .start import JobStartSpec
from .vocab import Isolation, Limits, Mount, StopReason


def _read_os(v: JsonValue) raises DecodeError -> Os:
    """An operating system from its text; any other text is refused."""
    var text = read_string(v, "os")
    try:
        return Os.parse(text)
    except e:
        raise DecodeError(String(e))


def _read_arch(v: JsonValue) raises DecodeError -> Arch:
    """An architecture from its text (`aarch64` reads as `arm64`); any other
    text is refused."""
    var text = read_string(v, "arch")
    try:
        return Arch.parse(text)
    except e:
        raise DecodeError(String(e))


struct JobSpec(Copyable, Movable):
    """One job as the agent's runtimes take it: the form the agent makes of a
    `JobStartSpec`. No wire command carries it.

    A job is named one way on both platforms: a non-empty `image`, pinned by
    digest, with an optional `run` that says what runs from it, and the `os`
    and `arch` of the manifest the digest pins. The legacy forms, a container
    job without `run` and a `native` body with an optional `bundle` and an
    empty `image`, are read and checked as before for this release."""

    # The run's id; the key of every idempotent step.
    var run_id: String
    # The lease the run belongs to.
    var lease_id: String
    # The job's image, empty for a legacy native job; a decoded start may leave
    # it out, and a start with a `run` never does. A registry reference
    # `name[:tag][@digest]` as the OCI distribution grammar defines it; a
    # transport prefix is refused. A start must also pin the image
    # (`require_pinned`).
    var image: String
    # What runs from the image, on either platform. Valid only beside a
    # non-empty `image` and never beside `native`; the job's own `args` are
    # then empty.
    var run: Optional[RunSpec]
    # The operating system of the image manifest the digest pins. Absent on a
    # legacy start. A value this version does not know fails to decode.
    var os: Optional[Os]
    # The CPU architecture of the image manifest the digest pins (`aarch64` is
    # read as `arm64`). Absent on a legacy start; decoded as `os` is.
    var arch: Optional[Arch]
    # What to run on the host instead of a container: a legacy form. A start
    # has exactly one of a non-empty `image` and this body.
    var native: Optional[NativeSpec]
    # The command line after the image: at most `MAX_ARGS` entries, no NUL.
    var args: List[String]
    # What the agent enforces.
    var limits: Limits
    # The GPU device indices the job may use. A device is in at most one job.
    var gpu_indices: List[UInt32]
    # The directories the job sees: at most `MAX_MOUNTS`, none twice.
    var mounts: List[Mount]
    # Files the agent writes for the job before it starts. Contained jobs
    # only. Absent means none, and none is not written.
    var files: List[RunFile]
    # Container or host. Absent means contained.
    var isolation: Isolation
    # Labels for the container; none may use the reserved prefix.
    var labels: TextMap
    # The heartbeat the server had taken when it queued the start.
    var heartbeat_seq: UInt64
    # A darwin bundle the job pins: `name[:tag]@sha256:<manifest digest>`, at
    # most one. A legacy form that belongs to a native job and to nothing
    # else.
    var bundle: Optional[String]
    # How much network the job's container has; left out when `none`. A level
    # this version does not know fails to decode.
    var network: JobNetwork
    # The ports the job declares: at most `MAX_PORTS`, each port above zero, no
    # host port twice. Left out when there are none.
    var ports: List[PortMap]

    def __init__(
        out self,
        var run_id: String,
        var lease_id: String,
        var limits: Limits,
        var image: String = String(),
        var run: Optional[RunSpec] = None,
        os: Optional[Os] = None,
        arch: Optional[Arch] = None,
        var native: Optional[NativeSpec] = None,
        var args: List[String] = List[String](),
        var gpu_indices: List[UInt32] = List[UInt32](),
        var mounts: List[Mount] = List[Mount](),
        var files: List[RunFile] = List[RunFile](),
        isolation: Isolation = Isolation.Contained,
        var labels: TextMap = TextMap(),
        heartbeat_seq: UInt64 = 0,
        var bundle: Optional[String] = None,
        network: JobNetwork = JobNetwork.None_,
        var ports: List[PortMap] = List[PortMap](),
    ):
        self.run_id = run_id^
        self.lease_id = lease_id^
        self.image = image^
        self.run = run^
        self.os = os
        self.arch = arch
        self.native = native^
        self.args = args^
        self.limits = limits^
        self.gpu_indices = gpu_indices^
        self.mounts = mounts^
        self.files = files^
        self.isolation = isolation
        self.labels = labels^
        self.heartbeat_seq = heartbeat_seq
        self.bundle = bundle^
        self.network = network
        self.ports = ports^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object: `run_id`, `lease_id` and `limits` are required,
        every other member takes its default when absent, a member this
        version does not know is ignored, and an unknown `os`, `arch`,
        `isolation` or `network` is refused."""
        expect_object(v, "JobSpec")
        var run_id = req_string(v, "run_id")
        var lease_id = req_string(v, "lease_id")
        var image = def_string(v, "image")
        var run = Optional[RunSpec](None)
        var run_value = opt_value(v, "run")
        if run_value:
            run = RunSpec.from_json(run_value.value())
        var os = Optional[Os](None)
        var os_value = opt_value(v, "os")
        if os_value:
            os = _read_os(os_value.value())
        var arch = Optional[Arch](None)
        var arch_value = opt_value(v, "arch")
        if arch_value:
            arch = _read_arch(arch_value.value())
        var native = Optional[NativeSpec](None)
        var native_value = opt_value(v, "native")
        if native_value:
            native = NativeSpec.from_json(native_value.value())
        var args = def_strings(v, "args")
        var limits = Limits.from_json(req_value(v, "limits"))
        var gpu_indices = def_u32s(v, "gpu_indices")
        var mounts = List[Mount]()
        var mount_items = def_items(v, "mounts")
        for x in mount_items:
            mounts.append(Mount.from_json(x))
        var files = List[RunFile]()
        var file_items = def_items(v, "files")
        for x in file_items:
            files.append(RunFile.from_json(x))
        var isolation = Isolation.Contained
        var isolation_value = def_value(v, "isolation")
        if isolation_value:
            isolation = Isolation.from_json(isolation_value.value())
        var labels = def_text_map(v, "labels")
        var heartbeat_seq = def_u64(v, "heartbeat_seq")
        var bundle = opt_string(v, "bundle")
        var network = JobNetwork.None_
        var network_value = def_value(v, "network")
        if network_value:
            network = read_job_network(network_value.value())
        var ports = List[PortMap]()
        var port_items = def_items(v, "ports")
        for x in port_items:
            ports.append(read_port_map(x))
        return Self(
            run_id^,
            lease_id^,
            limits^,
            image^,
            run^,
            os,
            arch,
            native^,
            args^,
            gpu_indices^,
            mounts^,
            files^,
            isolation,
            labels^,
            heartbeat_seq,
            bundle^,
            network,
            ports^,
        )

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """Reads a job spec from JSON text."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order: `image`, `args`, `limits`,
        `gpu_indices`, `mounts`, `isolation`, `labels` and `heartbeat_seq` are
        always written; `run`, `os`, `arch`, `native`, `files`, `bundle`,
        `network` (when not `none`) and `ports` only when set."""
        var sep = begin_object(buf)
        put_string(buf, sep, "run_id", self.run_id)
        put_string(buf, sep, "lease_id", self.lease_id)
        put_string(buf, sep, "image", self.image)
        if self.run:
            member(buf, sep, "run")
            self.run.value().write_json(buf)
        if self.os:
            put_string(buf, sep, "os", self.os.value().name())
        if self.arch:
            put_string(buf, sep, "arch", self.arch.value().name())
        if self.native:
            member(buf, sep, "native")
            self.native.value().write_json(buf)
        put_strings(buf, sep, "args", self.args)
        member(buf, sep, "limits")
        self.limits.write_json(buf)
        put_u32s(buf, sep, "gpu_indices", self.gpu_indices)
        member(buf, sep, "mounts")
        var mounts = begin_array(buf)
        for mount in self.mounts:
            item(buf, mounts)
            mount.write_json(buf)
        end_array(buf)
        if len(self.files) > 0:
            member(buf, sep, "files")
            var files = begin_array(buf)
            for file in self.files:
                item(buf, files)
                file.write_json(buf)
            end_array(buf)
        member(buf, sep, "isolation")
        self.isolation.write_json(buf)
        put_text_map(buf, sep, "labels", self.labels)
        put_u64(buf, sep, "heartbeat_seq", self.heartbeat_seq)
        if self.bundle:
            put_string(buf, sep, "bundle", self.bundle.value())
        if not self.network.is_none():
            member(buf, sep, "network")
            write_job_network(buf, self.network)
        if len(self.ports) > 0:
            member(buf, sep, "ports")
            write_port_maps(buf, self.ports)
        end_object(buf)

    def encode(self) -> String:
        """The job spec as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def require_pinned(self) raises ValidationError:
        """Checks that the image is pinned by a `sha256:` digest, after
        `validate` has passed. A tag-only image is refused with
        `IMAGE_DIGEST_REQUIRED` naming `image`, and a tag-only bundle with
        `BUNDLE_DIGEST_REQUIRED` naming `bundle`; `name:tag@sha256:...`
        passes."""
        # The bundle first: a native job returns early below and must not skip
        # it.
        if self.bundle:
            bundle_pinned(At("bundle", BUNDLE_DIGEST_REQUIRED), self.bundle.value())
        if self.native:
            return
        check_pinned(At("image", IMAGE_DIGEST_REQUIRED), self.image)

    def _check_body(self) raises ValidationError:
        """Exactly one of the image and the native body names what runs; a
        native job also leaves the container-only fields unused. A run is the
        third case: beside an image."""
        var at = At("image", INVALID_IMAGE)
        if self.run:
            self._check_run(at, self.run.value())
            return
        if not self.native:
            check_image(at, self.image)
            return
        if self.image.byte_length() > 0:
            raise at.fail(Rule.Inconsistent)
        self.native.value().validate()
        check_native_job(self, self.native.value())

    def _check_run(self, at: At, run: RunSpec) raises ValidationError:
        """A run names its job by the image, so the image must be there and
        the legacy native body must not; the command line is the run's, so the
        job's own `args` are empty. Nothing here reads `os` or `arch`."""
        if self.native:
            raise ValidationError("run", Rule.Inconsistent, INVALID_JOB)
        check_image(at, self.image)
        run.validate()
        if len(self.args) > 0:
            raise ValidationError("args", Rule.Inconsistent, INVALID_JOB)

    def _check_bundle(self) raises ValidationError:
        """A bundle is the toolchain of a native job: without a native body,
        or beside an image, it is refused. The grammar is checked first so a
        malformed name reads as such."""
        if not self.bundle:
            return
        var at = At("bundle", INVALID_BUNDLE)
        check_bundle_name(at, self.bundle.value())
        if not self.native:
            raise at.fail(Rule.NeedsNative)
        if self.image.byte_length() > 0:
            raise at.fail(Rule.Inconsistent)

    def validate(self) raises ValidationError:
        """Checks the start contract and every bound: ids, image, arguments,
        limits, GPU indices, mounts, files, labels and declared ports."""
        var at = At("job", INVALID_JOB)
        ident(at.at("run_id"), self.run_id)
        ident(at.at("lease_id"), self.lease_id)
        self._check_bundle()
        self._check_body()
        check_args(at.at("args"), self.args)
        self.limits.check(at)
        var gpus = at.at("gpu_indices")
        count(gpus, len(self.gpu_indices), Int(MAX_GPUS))
        var wide = List[UInt64](capacity=len(self.gpu_indices))
        for index in self.gpu_indices:
            wide.append(UInt64(index))
        distinct_u64(gpus, wide)
        for index in wide:
            in_range(gpus, index, 0, MAX_GPUS - 1)
        var mounts = At("mounts", INVALID_MOUNT)
        count(mounts, len(self.mounts), MAX_MOUNTS)
        for mount in self.mounts:
            mount.check(mounts)
        # `rel` has no empty, `.` or `//` part, so two spellings of one path
        # are equal; neither a root name nor a `rel` holds a `:`.
        var places = List[String](capacity=len(self.mounts))
        for mount in self.mounts:
            places.append(mount.root_name + ":" + mount.rel)
        distinct_strings(mounts, places)
        validate_files(self.files)
        check_ports(JOB_PORTS, self.ports)
        check_labels(at.at("labels"), self.labels)

    def fits_shape(self, shape: WireShape) raises ValidationError:
        """Whether the job's limits and the number of its GPU indices fit one
        host's offered shape (`limits-exceed-shape` naming `limits` when not).
        `validate` bounds each index; matching the indices to the devices the
        host reported is the caller's."""
        var at = At("limits", LIMITS_EXCEED_SHAPE)
        var over = (
            self.limits.cpu_millis > shape.cpu_millis
            or self.limits.memory_bytes > shape.memory_bytes
            or UInt64(len(self.gpu_indices)) > shape.gpus
        )
        if self.limits.disk_bytes:
            over = over or self.limits.disk_bytes.value() > shape.disk_bytes
        if over:
            raise at.fail(Rule.Inconsistent)


def check_native_job(job: JobSpec, native: NativeSpec) raises ValidationError:
    """What a native start must also hold of the job around it: a program
    inside a bundle needs the job's bundle (`native.program`, `invalid-program`),
    and the container-only fields are unused and the job is contained (the
    first clash of `isolation`, `args`, `gpu_indices`, `mounts`, `network` and
    `ports`, in that order, `invalid-job`)."""
    if native.program.startswith(BUNDLE_PROGRAM_PREFIX) and not job.bundle:
        raise ValidationError("native.program", Rule.Inconsistent, INVALID_PROGRAM)
    if job.isolation == Isolation.Host:
        raise ValidationError("isolation", Rule.Inconsistent, INVALID_JOB)
    if len(job.args) > 0:
        raise ValidationError("args", Rule.Inconsistent, INVALID_JOB)
    if len(job.gpu_indices) > 0:
        raise ValidationError("gpu_indices", Rule.Inconsistent, INVALID_JOB)
    if len(job.mounts) > 0:
        raise ValidationError("mounts", Rule.Inconsistent, INVALID_JOB)
    if not job.network.is_none():
        raise ValidationError("network", Rule.Inconsistent, INVALID_JOB)
    if len(job.ports) > 0:
        raise ValidationError("ports", Rule.Inconsistent, INVALID_JOB)


struct Command(Copyable, Movable):
    """An order from the server to the agent, carried in a heartbeat reply:
    `JobStart` (one job, keyed by its job id), `JobStop` (stop one job), or
    `Unknown` (a command this version cannot decode; the agent ignores it, so
    the commands beside it still take effect). `kind` says which; the other
    fields hold the payload of that kind and are empty for the others."""

    # `JOB_START`, `JOB_STOP` or `UNKNOWN`.
    var kind: UInt8
    # The job a `JobStart` starts.
    var start: Optional[JobStartSpec]
    # The job a `JobStop` stops.
    var job_id: String
    # Why the server stops it, a record it holds of the job. Absent from a
    # server from before the field; it changes nothing of what the agent
    # stops.
    var reason: Optional[StopReason]

    comptime JOB_START: UInt8 = 0
    comptime JOB_STOP: UInt8 = 1
    comptime UNKNOWN: UInt8 = 2

    def __init__(out self, kind: UInt8, var start: Optional[JobStartSpec], var job_id: String, reason: Optional[StopReason]):
        self.kind = kind
        self.start = start^
        self.job_id = job_id^
        self.reason = reason

    @staticmethod
    def job_start(var spec: JobStartSpec) -> Self:
        """The command that starts `spec`."""
        return Self(Self.JOB_START, Optional[JobStartSpec](spec^), String(), None)

    @staticmethod
    def job_stop(var job_id: String, reason: Optional[StopReason] = None) -> Self:
        """The command that stops the job `job_id`."""
        return Self(Self.JOB_STOP, None, job_id^, reason)

    @staticmethod
    def unknown() -> Self:
        """A command this version cannot decode."""
        return Self(Self.UNKNOWN, None, String(), None)

    def is_job_start(self) -> Bool:
        """Whether this is a `JobStart`."""
        return self.kind == Self.JOB_START

    def is_job_stop(self) -> Bool:
        """Whether this is a `JobStop`."""
        return self.kind == Self.JOB_STOP

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self.kind == Self.UNKNOWN

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object: its `type` member (required, a string) names the
        variant, `job_start` or `job_stop`; any other text is `Unknown`, with
        whatever else the object holds ignored. A known tag whose body does not
        decode is refused."""
        expect_object(v, "Command")
        var tag = req_string(v, "type")
        if tag == "job_start":
            return Self.job_start(JobStartSpec.from_json(v))
        if tag == "job_stop":
            var reason = Optional[StopReason](None)
            var reason_value = opt_value(v, "reason")
            if reason_value:
                reason = StopReason.from_json(reason_value.value())
            return Self.job_stop(req_string(v, "job_id"), reason)
        return Self.unknown()

    @staticmethod
    def lenient(v: JsonValue) -> Self:
        """`from_json`, with a command that does not decode read as
        `Unknown`, so the commands around it still arrive and the agent never
        runs what it cannot read."""
        try:
            return Self.from_json(last_wins(v))
        except:
            return Self.unknown()

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """Reads a command from JSON text."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the object with its `type` first: `job_start` and the
        members of the start, `job_stop` with `job_id` and, when set,
        `reason`, or `unknown`."""
        if self.kind == Self.JOB_START:
            var inner = List[UInt8]()
            self.start.value().write_json(inner)
            for b in String('{"type":"job_start",').as_bytes():
                buf.append(b)
            for i in range(1, len(inner)):
                buf.append(inner[i])
            return
        var sep = begin_object(buf)
        if self.kind == Self.JOB_STOP:
            put_string(buf, sep, "type", "job_stop")
            put_string(buf, sep, "job_id", self.job_id)
            if self.reason:
                member(buf, sep, "reason")
                self.reason.value().write_json(buf)
        else:
            put_string(buf, sep, "type", "unknown")
        end_object(buf)

    def encode(self) -> String:
        """The command as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the command: a job start by `JobStartSpec.validate` and its
        `require_pinned`, and a job stop by its job id (`job_id`,
        `invalid-reply`). An unknown command passes; the agent skips it."""
        if self.kind == Self.JOB_START:
            self.start.value().validate()
            self.start.value().require_pinned()
        elif self.kind == Self.JOB_STOP:
            ident(At("job_id", INVALID_REPLY), self.job_id)
