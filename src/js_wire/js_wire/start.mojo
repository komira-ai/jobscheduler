# =============================================================================
# start.mojo: the job start (`JobStartSpec`), what its allocation booked
# (`BookedResources`), and the hello capabilities the per-job messages are
# announced by.
#
# The port of the capability constants, `BookedResources` and `JobStartSpec`
# (with every method of its impl) of crates/js-agent-wire/src/per_job.rs. The
# held jobs, results and acknowledgements of that file are ported elsewhere.
#
# A job start names no lease and carries no time left in one: the wall limit
# is the job's own, counted by the agent from the moment its container is
# made. The pair of job id and allocation id names one placement of a job.
#
# Differs from Rust:
#   - `JobStartSpec` has no derived `PartialEq`: a test compares encodings.
#   - `log_sink` and `sizing` read leniently, as the `lenient` function of
#     log_sink.rs does: a value that does not decode reads as none.
#     `log_sink.mojo` holds a lenient reader for the sink; the one for the
#     sizing is `_lenient_sizing` here, because sizing.mojo has none.
#   - `os` and `arch` are js_types' `Os` and `Arch`; a text neither names is a
#     `DecodeError` carrying js_types' own message (`UnknownOs`,
#     `UnknownArch`), not serde's `unknown variant` text.
#   - `JobStartSpec.decode` and `encode` are added for the tests and callers
#     that hold a start alone; in Rust a start rides in a `Command`.
#   - `log_sink_checked` returns a copy of the sink, not a borrow.
# =============================================================================

from json import JsonValue
from js_types import Arch, JobNetwork, Os, PortMap, TextMap
from js_types.path import absolute

from .check import At, count, distinct_u64, ident, in_range, path_rule, token
from .check import args as check_args
from .class_ import EgressClass, PrincipalClass
from .codec import (
    last_wins,
    DecodeError,
    Sep,
    begin_array,
    begin_object,
    def_bool,
    def_items,
    def_string,
    def_strings,
    def_text_map,
    def_u32s,
    def_value,
    end_array,
    end_object,
    expect_object,
    item,
    member,
    opt_string,
    opt_u64,
    opt_value,
    parse_document,
    put_bool,
    put_opt_string,
    put_opt_u64,
    put_string,
    put_strings,
    put_text_map,
    put_u32s,
    put_u64,
    read_string,
    req_string,
    req_u64,
    req_value,
    text_of,
    write_string,
)
from .env import check_env
from .error import Rule, ValidationError
from .files import RunFile, validate_files
from .image import image as check_image
from .image import pinned as check_pinned
from .kind import StartKind
from .limits import (
    MAX_CPU_MILLIS,
    MAX_DISK_BYTES,
    MAX_GPUS,
    MAX_MEMORY_BYTES,
    MAX_OPEN_FILES,
    MAX_VM_OUTPUTS,
    MAX_WALL_MS,
    MAX_XCODE_BUILD_LEN,
    MIN_OPEN_FILES,
)
from .log_sink import LogSink, lenient_log_sink
from .network import JOB_PORTS, check_ports, read_job_network, read_port_map, write_job_network, write_port_maps
from .refusal import (
    IMAGE_DIGEST_REQUIRED,
    INVALID_IMAGE,
    INVALID_JOB,
    INVALID_LOG_SINK,
    INVALID_PROGRAM,
    WALL_TIME_NOT_POSITIVE,
)
from .rootfs import (
    HostPort,
    JobMount,
    Layer,
    check_host_ports,
    check_layers,
    check_mounts,
    pin_layers,
)
from .run import RunSpec
from .sizing import StartSizing
from .vocab import Isolation

# The hello capability of an agent that takes a job start and a job stop and
# reports `jobs` and `retired_jobs` in its heartbeat. Its value is `true`. An
# agent without it reads both commands as unknown, so a server sends them only
# to a host that reports it.
comptime PER_JOB_CAPABILITY: StaticString = "per-job"

# The hello capability of an agent that fences its job starts. Its value is
# `true`. The fence of a start is the pair already on it, `job_id` and
# `allocation_id`; no field is added for it. Such an agent remembers the fences
# of the jobs it stopped, was told to stop or saw end, keeps them across a
# restart, and runs nothing for a start whose fence is among them. The same job
# id under a new allocation is a new fence and runs. It also starts nothing
# after a bounded silence of the server.
comptime START_FENCE_CAPABILITY: StaticString = "start-fence"

# The hello capability of an agent that can launch a job with
# `Isolation.Host` from a `JobStartSpec`. Its value is `true`. A server sends a
# host start only to a host that reports it, because an agent without it would
# run the start contained.
comptime HOST_JOBS_CAPABILITY: StaticString = "host-jobs"

# The hello capability of an agent that sends its next heartbeat at once when a
# reply says `beat_now`. Its value is `true`. A server holds the reply to such
# an agent's heartbeat open while it has nothing to send, for at most the
# heartbeat interval.
comptime HELD_BEAT_CAPABILITY: StaticString = "held-beat"

# The hello capability of an agent that stops its jobs before the server's
# silence limit. Its value is `true`. A server never ends for silence a job of
# a host whose agent does not report it.
comptime SILENCE_BOUND_CAPABILITY: StaticString = "silence-bound"

# The hello capability of an agent that admits a job start from the job
# service by the job service's own placement. Its value is `true`. Such an
# agent does not refuse a start for the summed CPU or memory bookings of the
# jobs it holds; it still refuses a job larger than the machine.
comptime LOAD_ADMISSION_CAPABILITY: StaticString = "load-admission"


struct BookedResources(Copyable, Movable):
    """What the job's allocation booked on the host, which the agent enforces
    as the job's limits."""

    # Thousandths of a CPU core; above zero and at most `MAX_CPU_MILLIS`.
    var cpu_millis: UInt64
    # Bytes of memory; above zero and at most `MAX_MEMORY_BYTES`.
    var memory_bytes: UInt64
    # Bytes of scratch disk, when the allocation books them; above zero and at
    # most `MAX_DISK_BYTES` when present. Absent means the agent's default.
    var disk_bytes: Optional[UInt64]
    # The GPU device indices the job may use: at most `MAX_GPUS`, each below
    # it, none twice.
    var gpu_indices: List[UInt32]
    # The open files the allocation booked of the host's open-file table, from
    # `MIN_OPEN_FILES` to `MAX_OPEN_FILES` when present. Absent means the
    # agent's default.
    var open_files: Optional[UInt64]

    def __init__(
        out self,
        cpu_millis: UInt64,
        memory_bytes: UInt64,
        disk_bytes: Optional[UInt64] = None,
        var gpu_indices: List[UInt32] = List[UInt32](),
        open_files: Optional[UInt64] = None,
    ):
        self.cpu_millis = cpu_millis
        self.memory_bytes = memory_bytes
        self.disk_bytes = disk_bytes
        self.gpu_indices = gpu_indices^
        self.open_files = open_files

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object: `cpu_millis` and `memory_bytes` are required, the
        other members take their defaults when absent."""
        expect_object(v, "BookedResources")
        return Self(
            req_u64(v, "cpu_millis"),
            req_u64(v, "memory_bytes"),
            opt_u64(v, "disk_bytes"),
            def_u32s(v, "gpu_indices"),
            opt_u64(v, "open_files"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order; a none and an empty list
        are left out."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "cpu_millis", self.cpu_millis)
        put_u64(buf, sep, "memory_bytes", self.memory_bytes)
        put_opt_u64(buf, sep, "disk_bytes", self.disk_bytes)
        if len(self.gpu_indices) > 0:
            put_u32s(buf, sep, "gpu_indices", self.gpu_indices)
        put_opt_u64(buf, sep, "open_files", self.open_files)
        end_object(buf)

    def check(self, at: At) raises ValidationError:
        """Checks every range: CPU, memory, disk and open files when present,
        and the GPU indices (at most `MAX_GPUS`, each below it, none twice)."""
        in_range(at.at("booked.cpu_millis"), self.cpu_millis, 1, MAX_CPU_MILLIS)
        in_range(at.at("booked.memory_bytes"), self.memory_bytes, 1, MAX_MEMORY_BYTES)
        if self.disk_bytes:
            in_range(at.at("booked.disk_bytes"), self.disk_bytes.value(), 1, MAX_DISK_BYTES)
        if self.open_files:
            in_range(at.at("booked.open_files"), self.open_files.value(), MIN_OPEN_FILES, MAX_OPEN_FILES)
        var gpus = at.at("booked.gpu_indices")
        count(gpus, len(self.gpu_indices), Int(MAX_GPUS))
        var wide = List[UInt64](capacity=len(self.gpu_indices))
        for index in self.gpu_indices:
            wide.append(UInt64(index))
        distinct_u64(gpus, wide)
        for index in wide:
            in_range(gpus, index, 0, MAX_GPUS - 1)


def _lenient_sizing(v: JsonValue) -> Optional[StartSizing]:
    """A `sizing` member read leniently: a value that is not a sizing reads as
    none, so it never fails the start around it."""
    try:
        return StartSizing.from_json(last_wins(v))
    except:
        return None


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


struct JobStartSpec(Copyable, Movable):
    """The body of a job start: one placement of one job.

    The `run`, `os` and `arch` of the one job definition are here as on a run
    start; a native body and a bundle are not carried. Every member after
    `wall_ms` is optional and left out of the text at its default."""

    # The job's id; the key of every idempotent step. The grammar of every id
    # here (`[A-Za-z0-9._-]`, leading alphanumeric, at most `MAX_ID_LEN`
    # bytes).
    var job_id: String
    # The id of the allocation this start is for, new at every placement.
    var allocation_id: String
    # The container image, pinned by a `sha256:` digest (`require_pinned`). It
    # may be empty only when `layers` is not: the root is then the layers
    # alone. Left out of the text when empty.
    var image: String
    # The program and its arguments after the image: at most `MAX_ARGS`
    # entries, no NUL. With an empty `image` the first entry is the program, an
    # absolute path in the root.
    var command: List[String]
    # What runs from the image, checked by `RunSpec.validate`; `command` is
    # then empty. Absent when there is none.
    var run: Optional[RunSpec]
    # The operating system of the image manifest the digest pins. Absent when
    # not given.
    var os: Optional[Os]
    # The CPU architecture of the image manifest the digest pins. Absent when
    # not given.
    var arch: Optional[Arch]
    # The environment, literal and not secret, held to the rules of a run's by
    # `check_env`, naming `env`.
    var env: TextMap
    # Files the agent writes for the job before it starts, with a run start's
    # limits. Contents are secret.
    var files: List[RunFile]
    # What the allocation booked, enforced as the job's limits.
    var booked: BookedResources
    # The job's wall limit in milliseconds: above zero and at most
    # `MAX_WALL_MS`, counted on the agent's monotonic clock from the moment the
    # container is made.
    var wall_ms: UInt64
    # How much network the job's container has: `none` (the default, left
    # out), `allow-list` or `open`; an unknown level fails to decode.
    var network: JobNetwork
    # The ports the job declares, with a run start's bounds; left out when
    # there are none.
    var ports: List[PortMap]
    # Where to upload the job's output while it runs. Never part of the start's
    # acceptance: a value that does not decode reads as none and `validate`
    # does not look at it; `log_sink_checked` does.
    var log_sink: Optional[LogSink]
    # What the start runs in: absent for the agent's own runtime, `vm` for a
    # fresh VM; an unknown value fails to decode.
    var kind: StartKind
    # How the job is confined: absent for `contained`, `host` for a job that
    # runs on the machine itself; an unknown value fails to decode.
    var isolation: Isolation
    # Whether the job is given the FUSE device and `CAP_SYS_ADMIN` of its own
    # user namespace. Absent for false. Not allowed with `Isolation.Host`.
    var fuse: Bool
    # Whether the job is given the FUSE device alone. Absent for false. Not
    # allowed with `Isolation.Host` nor with `fuse`.
    var fuse_device: Bool
    # The read-only layers of the job's root, base first, above `image`. At
    # most `MAX_LAYERS`; left out when there are none. None is allowed with
    # `Isolation.Host`.
    var layers: List[Layer]
    # What the job sees at paths of its file system, made after the root,
    # parents before children. At most `MAX_MOUNTS`; left out when none.
    var mounts: List[JobMount]
    # Ports on the host's loopback the job reaches at ports of its own
    # loopback. At most `MAX_PORTS`; left out when there are none.
    var host_ports: List[HostPort]
    # The server's Unix time in milliseconds at which it placed the job. Carried
    # for the agent's start timeline only; `validate` does not look at it.
    var placed_at_ms: Optional[UInt64]
    # The Xcode the job runs with, by its build id (`16C5032a`). Absent for a
    # job that names none.
    var xcode: Optional[String]
    # What the job's booking came from. Never part of the start's acceptance:
    # a value that does not decode reads as none.
    var sizing: Optional[StartSizing]
    # Which allow-list the job reaches at the level `allow-list`: absent for the
    # host's, `target` for the class `target`'s.
    var egress_class: Optional[EgressClass]
    # Whether the client that submitted the job is trusted, which the agent
    # passes to the providers of the job's layers and mounts.
    var principal: Optional[PrincipalClass]
    # The files a VM start declares as its outputs, as absolute guest paths: at
    # most `MAX_VM_OUTPUTS`, each in normal form, none twice; valid only on a
    # start of kind `vm`. Left out when there are none.
    var vm_outputs: List[String]

    def __init__(
        out self,
        var job_id: String,
        var allocation_id: String,
        var booked: BookedResources,
        wall_ms: UInt64,
        var image: String = String(),
        var command: List[String] = List[String](),
        var run: Optional[RunSpec] = None,
        os: Optional[Os] = None,
        arch: Optional[Arch] = None,
        var env: TextMap = TextMap(),
        var files: List[RunFile] = List[RunFile](),
        network: JobNetwork = JobNetwork.None_,
        var ports: List[PortMap] = List[PortMap](),
        var log_sink: Optional[LogSink] = None,
        kind: StartKind = StartKind.Action,
        isolation: Isolation = Isolation.Contained,
        fuse: Bool = False,
        fuse_device: Bool = False,
        var layers: List[Layer] = List[Layer](),
        var mounts: List[JobMount] = List[JobMount](),
        var host_ports: List[HostPort] = List[HostPort](),
        placed_at_ms: Optional[UInt64] = None,
        var xcode: Optional[String] = None,
        var sizing: Optional[StartSizing] = None,
        egress_class: Optional[EgressClass] = None,
        principal: Optional[PrincipalClass] = None,
        var vm_outputs: List[String] = List[String](),
    ):
        self.job_id = job_id^
        self.allocation_id = allocation_id^
        self.image = image^
        self.command = command^
        self.run = run^
        self.os = os
        self.arch = arch
        self.env = env^
        self.files = files^
        self.booked = booked^
        self.wall_ms = wall_ms
        self.network = network
        self.ports = ports^
        self.log_sink = log_sink^
        self.kind = kind
        self.isolation = isolation
        self.fuse = fuse
        self.fuse_device = fuse_device
        self.layers = layers^
        self.mounts = mounts^
        self.host_ports = host_ports^
        self.placed_at_ms = placed_at_ms
        self.xcode = xcode^
        self.sizing = sizing^
        self.egress_class = egress_class
        self.principal = principal
        self.vm_outputs = vm_outputs^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads the object: `job_id`, `allocation_id`, `booked` and `wall_ms`
        are required, every other member takes its default when absent, a
        member this version does not know is ignored, `log_sink` and `sizing`
        read as none when they do not decode, and an unknown `network`, `kind`,
        `isolation`, `os`, `arch`, `egress_class` or `principal` is refused."""
        expect_object(v, "JobStartSpec")
        var job_id = req_string(v, "job_id")
        var allocation_id = req_string(v, "allocation_id")
        var image = def_string(v, "image")
        var command = def_strings(v, "command")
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
        var env = def_text_map(v, "env")
        var files = List[RunFile]()
        var file_items = def_items(v, "files")
        for x in file_items:
            files.append(RunFile.from_json(x))
        var booked = BookedResources.from_json(req_value(v, "booked"))
        var wall_ms = req_u64(v, "wall_ms")
        var network = JobNetwork.None_
        var network_value = def_value(v, "network")
        if network_value:
            network = read_job_network(network_value.value())
        var ports = List[PortMap]()
        var port_items = def_items(v, "ports")
        for x in port_items:
            ports.append(read_port_map(x))
        var log_sink = Optional[LogSink](None)
        var sink_value = opt_value(v, "log_sink")
        if sink_value:
            log_sink = lenient_log_sink(sink_value.value())
        var kind = StartKind.default()
        var kind_value = def_value(v, "kind")
        if kind_value:
            kind = StartKind.from_json(kind_value.value())
        var isolation = Isolation.Contained
        var isolation_value = def_value(v, "isolation")
        if isolation_value:
            isolation = Isolation.from_json(isolation_value.value())
        var fuse = def_bool(v, "fuse")
        var fuse_device = def_bool(v, "fuse_device")
        var layers = List[Layer]()
        var layer_items = def_items(v, "layers")
        for x in layer_items:
            layers.append(Layer.from_json(x))
        var mounts = List[JobMount]()
        var mount_items = def_items(v, "mounts")
        for x in mount_items:
            mounts.append(JobMount.from_json(x))
        var host_ports = List[HostPort]()
        var host_port_items = def_items(v, "host_ports")
        for x in host_port_items:
            host_ports.append(HostPort.from_json(x))
        var placed_at_ms = opt_u64(v, "placed_at_ms")
        var xcode = opt_string(v, "xcode")
        var sizing = Optional[StartSizing](None)
        var sizing_value = opt_value(v, "sizing")
        if sizing_value:
            sizing = _lenient_sizing(sizing_value.value())
        var egress_class = Optional[EgressClass](None)
        var egress_value = opt_value(v, "egress_class")
        if egress_value:
            egress_class = EgressClass.from_json(egress_value.value())
        var principal = Optional[PrincipalClass](None)
        var principal_value = opt_value(v, "principal")
        if principal_value:
            principal = PrincipalClass.from_json(principal_value.value())
        var vm_outputs = def_strings(v, "vm_outputs")
        return Self(
            job_id^,
            allocation_id^,
            booked^,
            wall_ms,
            image^,
            command^,
            run^,
            os,
            arch,
            env^,
            files^,
            network,
            ports^,
            log_sink^,
            kind,
            isolation,
            fuse,
            fuse_device,
            layers^,
            mounts^,
            host_ports^,
            placed_at_ms,
            xcode^,
            sizing^,
            egress_class,
            principal,
            vm_outputs^,
        )

    @staticmethod
    def decode(text: String) raises DecodeError -> Self:
        """Reads a start from JSON text."""
        return Self.from_json(parse_document(text))

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order; every member that holds its
        default is left out."""
        var sep = begin_object(buf)
        put_string(buf, sep, "job_id", self.job_id)
        put_string(buf, sep, "allocation_id", self.allocation_id)
        if self.image.byte_length() > 0:
            put_string(buf, sep, "image", self.image)
        if len(self.command) > 0:
            put_strings(buf, sep, "command", self.command)
        if self.run:
            member(buf, sep, "run")
            self.run.value().write_json(buf)
        if self.os:
            put_string(buf, sep, "os", self.os.value().name())
        if self.arch:
            put_string(buf, sep, "arch", self.arch.value().name())
        if not self.env.is_empty():
            put_text_map(buf, sep, "env", self.env)
        if len(self.files) > 0:
            member(buf, sep, "files")
            var files = begin_array(buf)
            for file in self.files:
                item(buf, files)
                file.write_json(buf)
            end_array(buf)
        member(buf, sep, "booked")
        self.booked.write_json(buf)
        put_u64(buf, sep, "wall_ms", self.wall_ms)
        if not self.network.is_none():
            member(buf, sep, "network")
            write_job_network(buf, self.network)
        if len(self.ports) > 0:
            member(buf, sep, "ports")
            write_port_maps(buf, self.ports)
        if self.log_sink:
            member(buf, sep, "log_sink")
            self.log_sink.value().write_json(buf)
        if not self.kind.is_action():
            member(buf, sep, "kind")
            self.kind.write_json(buf)
        if not self.isolation.is_contained():
            member(buf, sep, "isolation")
            self.isolation.write_json(buf)
        if self.fuse:
            put_bool(buf, sep, "fuse", True)
        if self.fuse_device:
            put_bool(buf, sep, "fuse_device", True)
        if len(self.layers) > 0:
            member(buf, sep, "layers")
            var layers = begin_array(buf)
            for layer in self.layers:
                item(buf, layers)
                layer.write_json(buf)
            end_array(buf)
        if len(self.mounts) > 0:
            member(buf, sep, "mounts")
            var mounts = begin_array(buf)
            for mount in self.mounts:
                item(buf, mounts)
                mount.write_json(buf)
            end_array(buf)
        if len(self.host_ports) > 0:
            member(buf, sep, "host_ports")
            var host_ports = begin_array(buf)
            for port in self.host_ports:
                item(buf, host_ports)
                port.write_json(buf)
            end_array(buf)
        put_opt_u64(buf, sep, "placed_at_ms", self.placed_at_ms)
        put_opt_string(buf, sep, "xcode", self.xcode)
        if self.sizing:
            member(buf, sep, "sizing")
            self.sizing.value().write_json(buf)
        if self.egress_class:
            member(buf, sep, "egress_class")
            self.egress_class.value().write_json(buf)
        if self.principal:
            member(buf, sep, "principal")
            self.principal.value().write_json(buf)
        if len(self.vm_outputs) > 0:
            put_strings(buf, sep, "vm_outputs", self.vm_outputs)
        end_object(buf)

    def encode(self) -> String:
        """The start as JSON text."""
        var buf = List[UInt8]()
        self.write_json(buf)
        return text_of(buf)

    def validate(self) raises ValidationError:
        """Checks the start: the ids, that an image or a layer is named and the
        image well formed, the command, the environment, the files, the booked
        resources, the wall limit, the declared ports, the layers, mounts and
        host ports, that a host start asks for no FUSE device, that a start
        asks for one FUSE mode at most, the Xcode build, and the declared
        outputs of a VM start. The server calls it before it sends a start and
        the agent before it acts on one, together with `require_pinned`. It
        does not look at `log_sink`: a sink never refuses a start
        (`log_sink_checked`)."""
        var at = At("job", INVALID_JOB)
        ident(at.at("job_id"), self.job_id)
        ident(at.at("allocation_id"), self.allocation_id)
        if self.image.byte_length() == 0:
            self._check_imageless(at)
        else:
            check_image(At("image", INVALID_IMAGE), self.image)
        check_args(at.at("command"), self.command)
        if self.run:
            self.run.value().validate()
            if len(self.command) > 0:
                raise at.at("command").fail(Rule.Inconsistent)
        check_env("env", self.env)
        validate_files(self.files)
        self.booked.check(at)
        if self.wall_ms == 0:
            raise ValidationError("wall_ms", Rule.OutOfRange, WALL_TIME_NOT_POSITIVE)
        in_range(at.at("wall_ms"), self.wall_ms, 1, MAX_WALL_MS)
        check_ports(JOB_PORTS, self.ports)
        check_layers(self.layers)
        check_mounts(self.mounts)
        check_host_ports(self.host_ports, self.ports)
        var host = self.isolation == Isolation.Host
        if host and (len(self.layers) > 0 or len(self.mounts) > 0 or len(self.host_ports) > 0):
            raise at.at("isolation").fail(Rule.Inconsistent)
        if self.fuse and host:
            raise at.at("fuse").fail(Rule.Inconsistent)
        if self.fuse_device and (self.fuse or host):
            raise at.at("fuse_device").fail(Rule.Inconsistent)
        self._check_vm_outputs(at)
        if self.xcode:
            token(at.at("xcode"), self.xcode.value(), MAX_XCODE_BUILD_LEN)

    def _check_vm_outputs(self, at: At) raises ValidationError:
        """The declared outputs of a VM start: at most `MAX_VM_OUTPUTS`
        (`vm_outputs`, `invalid-job`), only on a start of kind `vm`, each as
        `js_types.path.absolute` has it and none twice."""
        if len(self.vm_outputs) == 0:
            return
        var field = at.at("vm_outputs")
        if self.kind != StartKind.Vm:
            raise field.fail(Rule.Inconsistent)
        count(field, len(self.vm_outputs), MAX_VM_OUTPUTS)
        for i in range(len(self.vm_outputs)):
            try:
                absolute(self.vm_outputs[i])
            except fault:
                raise field.fail(path_rule(fault))
            for j in range(i):
                if self.vm_outputs[i] == self.vm_outputs[j]:
                    raise field.fail(Rule.Duplicate)

    def _check_imageless(self, at: At) raises ValidationError:
        """A start with an empty image: it has layers (`image`, `invalid-job`),
        no `run`, which names its job by the image (`run`, `invalid-image`), and
        a command whose first entry is an absolute program (`command`,
        `invalid-program`)."""
        if len(self.layers) == 0:
            raise at.at("image").fail(Rule.Empty)
        if self.run:
            raise At("run", INVALID_IMAGE).fail(Rule.Inconsistent)
        var program = At("command", INVALID_PROGRAM)
        if len(self.command) == 0:
            raise program.fail(Rule.Empty)
        try:
            absolute(self.command[0])
        except fault:
            raise program.fail(path_rule(fault))

    def log_sink_checked(self) raises ValidationError -> Optional[LogSink]:
        """The start's `LogSink`, checked: none when there is none, and an
        error with `INVALID_LOG_SINK` naming the part (`log_sink.endpoint`,
        `log_sink.region`, `log_sink.bucket` or `log_sink.prefix`) when it is
        out of the form `LogSink` gives, or when its prefix does not end in this
        start's own job id and `/`. The server calls it before it sends a sink
        and sends none when it fails; the agent calls it and, on an error,
        starts the job without a sink. It never refuses the start."""
        if not self.log_sink:
            return None
        var at = At("log_sink", INVALID_LOG_SINK)
        self.log_sink.value().check(at, self.job_id)
        return self.log_sink.value().copy()

    def require_pinned(self) raises ValidationError:
        """Checks that the image and every image layer are pinned by a
        `sha256:` digest, after `validate` has passed: a tag-only one is
        refused with `IMAGE_DIGEST_REQUIRED` naming `image` or `layers.image`.
        An empty image, which `validate` lets pass only beside layers, is not
        looked at."""
        if self.image.byte_length() > 0:
            check_pinned(At("image", IMAGE_DIGEST_REQUIRED), self.image)
        pin_layers(self.layers)
