# =============================================================================
# start.mojo: the job start a host is sent for one placement, and every reason
# one is not (design section 6.2).
#
# The port of crates/js-lease-server/src/job_start.rs: `Unsendable`,
# `StartClasses`, `start_of`, `sizing_of`, `runs_natively` and the private
# `isolation_of`, `run_network`, `run_of`, `bundle_program` and `whole_host`
# (here `_isolation_of`, `_run_network`, `_run_of`, `_bundle_program` and
# `_whole_host`), and of `BeatContext` of crates/js-lease-server/src/per_job.rs,
# which `start_of` reads and which the per-job heartbeat half builds.
#
# A start the wire cannot carry is not sent (`Unsendable`). Nothing here guesses
# a value the records do not hold: a GPU device index, a network level the
# host's agent does not report it can give, an egress class the host's agent
# does not report it keeps, a job id or a file the wire's grammar refuses. A
# start carries two classes: the principal class on every start (trusted when
# the job's client is one `StartClasses.trusted` names), and the egress class
# `target` on the start of a job of the class `target` that runs in a container
# at the network level `allow-list`. A job that runs in a VM starts as kind `vm`
# with the guest image as its `image`; every other job starts as kind `action`.
# An allocation that books the whole host books what the registry books for the
# host (`BeatContext.shape`). The wall limit is the allocation's own when it
# records one, else the job's. A job that names an image runs it as a bundle,
# natively, when `runs_natively` says so.
#
# Differences from the Rust code:
# - Mojo has no crate privacy, so `BeatContext` and `StartClasses` (Rust
#   `pub(crate)`) are public; the private functions of `job_start.rs` keep a
#   leading underscore.
# - `BeatContext` holds values, not borrows: a copy of the host's lists and of
#   the configuration's trusted clients. It has no `logs` field: Mojo has no
#   trait objects, so the sinks of live logs are the argument `logs` of
#   `start_of`, a type that conforms to `LogGrants` (`NoLogs` when the server
#   has none, which is Rust's `logs: None`). `LogGrants` is the one method
#   `sink_for` of crates/js-lease-server/src/logs/mod.rs; the logs module that
#   implements it is not ported.
# - `StartClasses.trusted` is an `OrderedSet[ClientName]`; Rust's `BTreeSet`.
# - `job_network` of js-sched-placer is the private `_job_network` here: the
#   placer's engine module that holds it is not ported.
# - A start that fails raises `Unsendable`; Rust returns it in a `Result`.
# - The text of a file is checked as UTF-8 by `js_config.secret.is_utf8`.
# - The `placed_at` of a job is read in milliseconds with `js_jobs.store.dispatch.millis`.
# =============================================================================

from js_caps import FUSE_DEVICE, LOCAL_MOUNTS, UNIX_SOCKETS, XCODE, is_mount_provider_key
from js_config.secret import is_utf8
from js_jobs import (
    AllocationRecord,
    ClientName,
    JobClass,
    JobRecord,
    JobSpec,
    NetworkPolicy,
    SizedFrom,
)
from js_jobs import Isolation as JobIsolation
from js_jobs._ordered import OrderedSet
from js_jobs.store.dispatch import millis
from js_placer import class_name
from js_types import Arch, ExecMode, HostId, JobNetwork, Os, PortMap, Resources, TextMap, VmImage
from js_wire import (
    BUNDLE_PROGRAM_PREFIX,
    BookedFrom,
    BookedResources,
    EgressClass,
    InputRef,
    Isolation,
    JobStartSpec,
    LogSink,
    NetworkCeiling,
    NetworkLevel,
    OutputSpec,
    PrincipalClass,
    RunFile,
    RunSpec,
    StartKind,
    StartSizing,
)

from .limits import JobLimits
from .metrics import PassMetrics


struct Unsendable(Copyable, Equatable, Movable, Writable):
    """Why a placement's start cannot be sent. Writes the text the log and the
    start timeout show."""

    # Which variant: one of the `_*` tags below.
    var _tag: UInt8
    # `gpu_indices`: the GPUs the allocation books.
    var _count: UInt64
    # `file_not_text`: the file's name; `mount_provider_not_reported`: the
    # key; `xcode_not_reported`: the build; `vm_not_reported`: the image.
    var _text: String
    # `invalid`: the refusal code.
    var _code: String
    # `invalid`: the field at fault.
    var _field: String

    comptime _NO_HOST_SHAPE: UInt8 = 0
    comptime _GPU_INDICES: UInt8 = 1
    comptime _ABOVE_CEILING: UInt8 = 2
    comptime _FILE_NOT_TEXT: UInt8 = 3
    comptime _FILES_DIGESTED: UInt8 = 4
    comptime _HOST_JOBS: UInt8 = 5
    comptime _ROOTFS: UInt8 = 6
    comptime _VM_MOUNTS: UInt8 = 7
    comptime _PROVIDER: UInt8 = 8
    comptime _XCODE: UInt8 = 9
    comptime _VM: UInt8 = 10
    comptime _EGRESS: UInt8 = 11
    comptime _WALL_LIMIT: UInt8 = 12
    comptime _INVALID: UInt8 = 13

    def __init__(
        out self,
        *,
        _tag: UInt8,
        _count: UInt64 = 0,
        var _text: String = String(),
        var _code: String = String(),
        var _field: String = String(),
    ):
        """The variant `_tag` (use the named constructors)."""
        self._tag = _tag
        self._count = _count
        self._text = _text^
        self._code = _code^
        self._field = _field^

    @staticmethod
    def no_host_shape() -> Self:
        """The allocation books the whole host and the registry's shape of the
        host is not known to the beat, so what the start books is not known."""
        return Self(_tag=Self._NO_HOST_SHAPE)

    @staticmethod
    def gpu_indices(count: UInt64) -> Self:
        """The allocation books `count` GPUs (or the whole host, which has
        them), and a start names each device by its index, which no record
        holds yet."""
        return Self(_tag=Self._GPU_INDICES, _count=count)

    @staticmethod
    def above_ceiling() -> Self:
        """The job asks for more network, or a port, than the host's agent
        reports it gives."""
        return Self(_tag=Self._ABOVE_CEILING)

    @staticmethod
    def file_not_text(name: String) -> Self:
        """The contents of the file `name` are not UTF-8."""
        return Self(_tag=Self._FILE_NOT_TEXT, _text=name.copy())

    @staticmethod
    def files_digested() -> Self:
        """The job's files hold their digests, not their contents: the job has
        ended, and its contents were dropped with the end."""
        return Self(_tag=Self._FILES_DIGESTED)

    @staticmethod
    def host_jobs_not_reported() -> Self:
        """The job runs on the machine itself and the host's hello did not
        report `host-jobs`."""
        return Self(_tag=Self._HOST_JOBS)

    @staticmethod
    def rootfs_not_reported() -> Self:
        """The job names layers, mounts or host ports and the host's hello did
        not report `layered-rootfs`."""
        return Self(_tag=Self._ROOTFS)

    @staticmethod
    def vm_mounts_not_reported() -> Self:
        """The job runs in a VM and names mounts, and the host's hello did not
        report `vm-mounts`."""
        return Self(_tag=Self._VM_MOUNTS)

    @staticmethod
    def mount_provider_not_reported(key: String) -> Self:
        """The job requires the capability `key` of a node-local mount
        provider and the host's hello did not report it."""
        return Self(_tag=Self._PROVIDER, _text=key.copy())

    @staticmethod
    def xcode_not_reported(build: String) -> Self:
        """The job names the Xcode build `build` and the host's hello did not
        list it among its builds."""
        return Self(_tag=Self._XCODE, _text=build.copy())

    @staticmethod
    def vm_not_reported(image: String) -> Self:
        """The job runs in a VM from `image` (as the job gives it) and the
        host's hello did not report `vm.slots` of at least one with an image
        of the same digest."""
        return Self(_tag=Self._VM, _text=image.copy())

    @staticmethod
    def egress_target_not_reported() -> Self:
        """The job is of the class `target`, runs in a container at the network
        level `allow-list`, and the host's hello did not report
        `egress-target=yes`."""
        return Self(_tag=Self._EGRESS)

    @staticmethod
    def wall_limit() -> Self:
        """The wall limit in milliseconds overflows."""
        return Self(_tag=Self._WALL_LIMIT)

    @staticmethod
    def invalid(code: String, field: String) -> Self:
        """The start breaks a rule of the wire: the refusal `code` and the
        `field` at fault."""
        return Self(_tag=Self._INVALID, _code=code.copy(), _field=field.copy())

    def is_invalid(self) -> Bool:
        """Whether this is `invalid`, the one the dispatch poll ends a job at
        once for."""
        return self._tag == Self._INVALID

    def code(self) -> String:
        """The refusal code of `invalid`; empty for any other variant."""
        return self._code.copy()

    def field(self) -> String:
        """The field of `invalid`; empty for any other variant."""
        return self._field.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self._count == other._count
            and self._text == other._text
            and self._code == other._code
            and self._field == other._field
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason as the log and the start timeout show it."""
        if self._tag == Self._NO_HOST_SHAPE:
            writer.write("the allocation books the whole host and the host's shape is not known")
        elif self._tag == Self._GPU_INDICES:
            writer.write("the allocation books ", self._count, " GPUs and no record names their device indices")
        elif self._tag == Self._ABOVE_CEILING:
            writer.write("the job's network is above what the host reports it gives")
        elif self._tag == Self._FILE_NOT_TEXT:
            writer.write("the file ", self._text, " is not UTF-8 text")
        elif self._tag == Self._FILES_DIGESTED:
            writer.write("the job's files hold digests, not contents")
        elif self._tag == Self._HOST_JOBS:
            writer.write("the job runs on the machine itself and the host does not report host-jobs")
        elif self._tag == Self._ROOTFS:
            writer.write(
                "the job names layers, mounts or host ports and the host does not report layered-rootfs"
            )
        elif self._tag == Self._VM_MOUNTS:
            writer.write("the job runs in a VM with mounts and the host does not report vm-mounts")
        elif self._tag == Self._PROVIDER:
            writer.write("the job requires ", self._text, " and the host does not report it")
        elif self._tag == Self._XCODE:
            writer.write("the job requires Xcode ", self._text, " and the host does not report it")
        elif self._tag == Self._VM:
            writer.write("the job requires the VM image ", self._text, " and the host does not report it")
        elif self._tag == Self._EGRESS:
            writer.write(
                "the job is of the class target at allow-list and the host does not report egress-target"
            )
        elif self._tag == Self._WALL_LIMIT:
            writer.write("the wall limit overflows")
        else:
            writer.write("the start breaks the wire's rule ", self._code, " on ", self._field)


struct StartClasses(Copyable, Movable):
    """What a start reads, beside the host's other reports, to set the two
    classes it carries."""

    # Whether the host's agent reported `egress-target=yes`; a start of the
    # egress class `target` is built only for one that did.
    var egress_target: Bool
    # The clients the configuration in force marks trusted: a job whose
    # recorded client is one of them is sent as trusted, any other as
    # untrusted.
    var trusted: OrderedSet[ClientName]

    def __init__(out self, egress_target: Bool, var trusted: OrderedSet[ClientName]):
        """The classes of a host that reports the egress class when
        `egress_target`, the configuration marking `trusted` trusted."""
        self.egress_target = egress_target
        self.trusted = trusted^

    @staticmethod
    def none() -> Self:
        """No egress class reported and no client trusted."""
        return Self(False, OrderedSet[ClientName]())


@fieldwise_init
struct BeatContext(Copyable, Movable):
    """What a heartbeat's per-job half knows of the host the heartbeat came
    from: what the start builder and the result commit take beside the job."""

    # The host whose heartbeat this is.
    var host: HostId
    # The most network the host's agent reported it gives a job.
    var ceiling: NetworkCeiling
    # Whether the host's agent reported that it runs host jobs
    # (`HOST_JOBS_CAPABILITY`); a host-isolation start is built only for one
    # that did.
    var host_jobs: Bool
    # Whether the host's agent reported `layered-rootfs=true`; a start with
    # layers, mounts or host ports is built only for one that did.
    var layered_rootfs: Bool
    # Whether the host's agent reported `vm-mounts=true`; a VM start with
    # mounts is built only for one that did.
    var vm_mounts: Bool
    # The keys `mount-provider.<name>` the host's agent reported with the value
    # `true`; a start whose job requires one of them is built only for a host
    # that reported it.
    var mount_providers: List[String]
    # The builds of the Xcodes the host's agent reported; a start whose job
    # names a build is built only for a host that reported it.
    var xcodes: List[String]
    # The guest images the host's agent reported (`vm.image`) when it also
    # reported `vm.slots` of at least one, else none; a start whose job runs in
    # a VM is built only for a host that lists an image of the job's digest.
    var vm_images: List[VmImage]
    # What the two classes of a start are read from.
    var classes: StartClasses
    # What the registry books for the host, which a start of the whole host
    # books; none when it is not known.
    var shape: Optional[Resources]
    # The operating system the host's agent reported, which a job's first move
    # to running is counted under; none for a host that reported none the
    # server knows.
    var os: Optional[Os]
    # Whether the host's agent polls dispatch and this server serves the poll
    # to it: the reply then leaves out the starts and stops the host's dispatch
    # queue carries.
    var polls_dispatch: Bool
    # Where a start failure the host reports is counted.
    var metrics: PassMetrics
    # The pool's limits, of which a start refused for capacity reads its
    # requeue count and bar.
    var limits: JobLimits


trait LogGrants:
    """Where a start gets the sink of the job's live logs, when the server has
    sinks and the host's agent reported that it uploads."""

    def sink_for(self, host: String, job_id: String, attempt: UInt32) -> Optional[LogSink]:
        """The sink of attempt `attempt` of the job `job_id` on the host
        `host`, from the configuration and the host alone (no credential in it);
        none for an id the object layout builds no prefix for, and for an
        attempt whose prefix the log prefix leaves no room for."""
        ...


struct NoLogs(LogGrants, Copyable, Movable):
    """A server with no sinks of live logs: no start carries one."""

    def __init__(out self):
        """The absence of sinks."""
        pass

    def sink_for(self, host: String, job_id: String, attempt: UInt32) -> Optional[LogSink]:
        """None: there are no sinks."""
        return None


def _isolation_of(job: JobRecord) -> Isolation:
    """The wire's isolation of a job: `host` for a job that runs on the machine
    itself."""
    if job.spec.constraints.isolation == JobIsolation.Host:
        return Isolation.Host
    return Isolation.Contained


def _job_network(policy: NetworkPolicy) -> JobNetwork:
    """The network level a job's policy asks for, as the placer reads it."""
    if policy == NetworkPolicy.Nothing:
        return JobNetwork.None_
    if policy == NetworkPolicy.AllowList:
        return JobNetwork.AllowList
    return JobNetwork.Open


def runs_natively(exec: Optional[ExecMode], os: Optional[Os]) -> Bool:
    """Whether a job of the execution mode `exec` and the operating system `os`
    that names an image runs that image as a bundle, natively: `sandbox-exec`
    always (as an older client asks for it), `container` never, and a job that
    names no mode when its system is macOS. The mode a job names is honoured
    over its system, so a macOS job that names `container` stays a container
    job."""
    if exec:
        return exec.value() == ExecMode.SandboxExec
    return Bool(os) and os.value() == Os.Macos


def _run_network(policy: NetworkPolicy) -> NetworkLevel:
    """The network level of a native job's run: none is off, an allow-list is
    on (limited to the pool's packet filter), open is open."""
    if policy == NetworkPolicy.Nothing:
        return NetworkLevel.Off
    if policy == NetworkPolicy.AllowList:
        return NetworkLevel.On
    return NetworkLevel.Open


def _slice(text: String, begin: Int, end: Int) -> String:
    """The bytes `begin` up to `end` of `text`, which both lie at a boundary of
    a character."""
    return String(unsafe_from_utf8=text.as_bytes()[begin:end])


def _bundle_program(spec: JobSpec, image_name: String) -> Tuple[String, List[String]]:
    """The program a native job runs, and the arguments of its command after
    the program.

    With a command, its first entry is the program: kept as it is when it
    starts with `@bundle/` or is an absolute path, else taken as the name of an
    entrypoint of the bundle (`@bundle/` then the entry). With no command, the
    program is the bundle's default entrypoint, the one named as the bundle
    (the last `/`-separated part of the image's name, without its tag). A
    program the wire's grammar refuses is left for `JobStartSpec.validate` to
    refuse."""
    var rest = List[String]()
    if len(spec.command) > 0:
        var first = spec.command[0].copy()
        for i in range(1, len(spec.command)):
            rest.append(spec.command[i].copy())
        var kept = first.startswith(BUNDLE_PROGRAM_PREFIX) or first.startswith("/")
        if kept:
            return (first^, rest^)
        return (String(BUNDLE_PROGRAM_PREFIX) + first, rest^)
    var base = image_name.copy()
    var slash = image_name.rfind("/").or_else(-1)
    if slash >= 0:
        base = _slice(image_name, slash + 1, image_name.byte_length())
    var bundle = base.copy()
    var colon = base.find(":").or_else(-1)
    if colon >= 0:
        bundle = _slice(base, 0, colon)
    return (String(BUNDLE_PROGRAM_PREFIX) + bundle, rest^)


def _run_of(spec: JobSpec, image_name: String) -> RunSpec:
    """The run of a native job of the image named `image_name`: the program of
    `_bundle_program`, then the rest of the job's command, then its arguments;
    nothing else (the job's environment stays in the start's `env`).

    Its network is the job's, except that a job whose network is none and that
    holds the capability `unix-sockets` runs at `loopback_unix`, the loopback
    interface and Unix sockets below its run directory; a job at another level
    keeps its level, which already allows them. Its `local_mounts` is whether
    the job holds the capability `local-mounts`."""
    var parts = _bundle_program(spec, image_name)
    var program = parts[0].copy()
    var args = parts[1].copy()
    for arg in spec.args:
        args.append(arg.copy())
    var network = _run_network(spec.network)
    if spec.network == NetworkPolicy.Nothing and spec.constraints.capabilities.contains(String(UNIX_SOCKETS)):
        network = NetworkLevel.LoopbackUnix
    return RunSpec(
        program^,
        args^,
        TextMap(),
        String(),
        List[InputRef](),
        List[OutputSpec](),
        network,
        spec.constraints.capabilities.contains(String(LOCAL_MOUNTS)),
    )


def _whole_host(shape: Optional[Resources]) raises Unsendable -> BookedResources:
    """What an allocation of the whole host books: the CPU, memory and disk of
    `shape`, the registry's shape of the host. A host with GPUs cannot be
    started on: a start names each device by its index."""
    if not shape:
        raise Unsendable.no_host_shape()
    var host = shape.value().copy()
    if host.gpus() != 0:
        raise Unsendable.gpu_indices(host.gpus())
    var disk = Optional[UInt64]()
    if host.disk_bytes() > 0:
        disk = Optional[UInt64](host.disk_bytes())
    return BookedResources(host.cpu_millis(), host.memory_bytes(), disk, List[UInt32](), None)


def sizing_of(job: JobRecord, allocation: AllocationRecord) -> Optional[StartSizing]:
    """What the start says of where the booking came from, for the agent's
    journal: none for a job that books the whole host. Otherwise the job's size
    class (`class_name`) and, for each of CPU and memory, `BookedFrom.Named`
    when the job's own needs name it (non-zero), else the history that sized
    the allocation (`AllocationRecord.sized_from`), or `BookedFrom.Unknown` when
    the allocation records none."""
    if not job.spec.needs.is_shape():
        return None
    if allocation.booked.is_whole_host():
        return None
    var sized = BookedFrom.Unknown
    if allocation.sized_from:
        var from_ = allocation.sized_from.value()
        if from_ == SizedFrom.Class:
            sized = BookedFrom.Class
        elif from_ == SizedFrom.Fallback:
            sized = BookedFrom.Fallback
        elif from_ == SizedFrom.Cold:
            sized = BookedFrom.Cold
        else:
            sized = BookedFrom.OverCap
    var asked = job.spec.needs.resources()
    var cpu = sized
    if asked.cpu_millis() > 0:
        cpu = BookedFrom.Named
    var memory = sized
    if asked.memory_bytes() > 0:
        memory = BookedFrom.Named
    return StartSizing(Optional[String](class_name(job)), cpu, memory)


def start_of[
    L: LogGrants
](
    job: JobRecord,
    allocation: AllocationRecord,
    context: BeatContext,
    logs: L,
) raises Unsendable -> JobStartSpec:
    """The start of the job `job` for its allocation `allocation`, to the host
    of `context` (whose agent reports the ceiling `context` holds), and the one
    place a start is built: the image (empty for a job of layers alone), the
    command then its arguments, the environment, the files, what the allocation
    booked, the wall limit, the network level, the declared ports, the
    isolation, and the layers, mounts and host ports as the job's record holds
    them, keyed by the job id and the allocation id, and the job's log sink
    when `logs` has one. The start is checked as the agent checks it
    (`JobStartSpec.validate` and `require_pinned`) before it is returned; a
    sink that fails the agent's check (`log_sink_checked`) is left out and the
    start is sent without it, since a sink never refuses a start.

    A job that runs on the machine itself is sent only to a host whose agent
    reported `host-jobs`, one with layers, mounts or host ports only to a host
    that reported `layered-rootfs`, a VM job with mounts only to a host that
    reported `vm-mounts`, a job that requires a `mount-provider.<name>`
    capability only to a host that reported each such key, a job that names an
    Xcode build only to a host that listed that build, and a job that runs in
    a VM (`spec.vm`) only to a host that reported an image of the same digest;
    it starts as `StartKind.Vm` with the guest image as its `image`. A job that
    holds the capability `fuse-device` carries `fuse_device`; no start carries
    `fuse`. Every start carries the principal class of the job's client, and
    that of a job of the class `target` that runs in a container at the network
    level `allow-list` the egress class `target`, sent only to a host that
    reported `egress-target=yes`. A start for a job that books a share carries
    its sizing (`sizing_of`).

    A job that names an image runs it as a bundle, not a container, when
    `runs_natively` says so. Its start has `command` empty and a `run` with no
    files, no environment of its own, no inputs and no outputs, the network
    level mapped from the job's (or `loopback_unix` for a job with no network
    that holds `unix-sockets`), `local_mounts` when the job holds
    `local-mounts`, and the program of `_bundle_program`. Every other job is
    built as a container job, with the command then its arguments in `command`
    and no `run`. Every start carries the job's operating system and
    architecture when its constraints name a known system and architecture.

    Raises:
        `Unsendable`: why the start cannot be sent."""
    var ceiling = context.ceiling.copy()
    var isolation = _isolation_of(job)
    if (not isolation.is_contained()) and not context.host_jobs:
        raise Unsendable.host_jobs_not_reported()
    if job.spec.uses_layered_rootfs() and not context.layered_rootfs:
        raise Unsendable.rootfs_not_reported()
    if job.spec.uses_vm_mounts() and not context.vm_mounts:
        raise Unsendable.vm_mounts_not_reported()
    for key in job.spec.constraints.capabilities.keys():
        if is_mount_provider_key(key) and key not in context.mount_providers:
            raise Unsendable.mount_provider_not_reported(key)
    var xcode = job.spec.constraints.capabilities.get(String(XCODE))
    if xcode and xcode.value() not in context.xcodes:
        raise Unsendable.xcode_not_reported(xcode.value())
    if job.spec.vm:
        var named = job.spec.vm.value().image.copy()
        var held = False
        for reported in context.vm_images:
            if reported.same_image(named):
                held = True
                break
        if not held:
            raise Unsendable.vm_not_reported(named.as_str())
    var booked: BookedResources
    if allocation.booked.is_whole_host():
        booked = _whole_host(context.shape)
    elif allocation.booked.accelerators >= 1:
        raise Unsendable.gpu_indices(allocation.booked.accelerators)
    else:
        var disk = Optional[UInt64]()
        if allocation.booked.disk_bytes > 0:
            disk = Optional[UInt64](allocation.booked.disk_bytes)
        # A charge is booked only on a host that reports an open-file table.
        var open_files = Optional[UInt64]()
        if allocation.booked.open_files > 0:
            open_files = Optional[UInt64](allocation.booked.open_files)
        booked = BookedResources(
            allocation.booked.cpu_millis,
            allocation.booked.memory_bytes,
            disk,
            List[UInt32](),
            open_files,
        )
    var network = _job_network(job.spec.network)
    var ports = List[PortMap]()
    for port in job.spec.ports:
        ports.append(PortMap(host=port.host, container=port.container))
    var covered = ceiling.allows(network)
    for port in ports:
        covered = covered and ceiling.forwards(port.host)
    if not covered:
        raise Unsendable.above_ceiling()
    var contents = job.spec.files.contents()
    if not contents:
        raise Unsendable.files_digested()
    var files = List[RunFile]()
    for name in contents.value().keys():
        var bytes = contents.value().get(name).value().copy()
        if not is_utf8(bytes):
            raise Unsendable.file_not_text(name)
        files.append(RunFile(name.copy(), String(unsafe_from_utf8=Span(bytes))))
    var wall_secs = job.spec.wall_limit_secs
    if allocation.wall_limit_secs:
        wall_secs = allocation.wall_limit_secs.value()
    if wall_secs > UInt64.MAX // 1000:
        raise Unsendable.wall_limit()
    var wall_ms = wall_secs * 1000
    var attempt = job.attempt.number()
    var log_sink = logs.sink_for(context.host.as_str(), job.id.as_str(), attempt)
    var system = Optional[Os]()
    if job.spec.constraints.os:
        try:
            system = Optional[Os](Os.parse(job.spec.constraints.os.value()))
        except:
            pass
    var arch = Optional[Arch]()
    if job.spec.constraints.arch:
        try:
            arch = Optional[Arch](Arch.parse(job.spec.constraints.arch.value()))
        except:
            pass
    var native_name = Optional[String]()
    if job.spec.image and runs_natively(job.spec.constraints.exec, system):
        native_name = Optional[String](job.spec.image.value().name())
    var command = List[String]()
    var run = Optional[RunSpec]()
    if native_name:
        run = Optional[RunSpec](_run_of(job.spec, native_name.value()))
    else:
        for part in job.spec.command:
            command.append(part.copy())
        for arg in job.spec.args:
            command.append(arg.copy())
    var egress_class = Optional[EgressClass]()
    if job.class_ == JobClass.Target and network == JobNetwork.AllowList and not native_name:
        egress_class = Optional[EgressClass](EgressClass.Target)
    if egress_class and not context.classes.egress_target:
        raise Unsendable.egress_target_not_reported()
    var trusted = False
    if job.client:
        trusted = context.classes.trusted.contains(job.client.value())
    var principal = PrincipalClass.Untrusted
    if trusted:
        principal = PrincipalClass.Trusted
    var image = String()
    var vm_outputs = List[String]()
    var kind = StartKind.Action
    if job.spec.vm:
        image = job.spec.vm.value().image.as_str()
        vm_outputs = job.spec.vm.value().outputs.copy()
        kind = StartKind.Vm
    elif job.spec.image:
        image = job.spec.image.value().name() + "@" + job.spec.image.value().digest()
    var env = TextMap()
    for key in job.spec.env.keys():
        _ = env.insert(key.copy(), job.spec.env.get(key).value())
    var placed_at_ms = Optional[UInt64]()
    if job.placed_at:
        placed_at_ms = Optional[UInt64](millis(job.placed_at.value()))
    var start = JobStartSpec(
        job.id.as_str(),
        String(allocation.allocation_id),
        booked^,
        wall_ms,
        image^,
        command^,
        run^,
        system,
        arch,
        env^,
        files^,
        network,
        ports^,
        log_sink^,
        kind,
        isolation,
        False,
        job.spec.constraints.capabilities.contains(String(FUSE_DEVICE)),
        job.spec.layers.copy(),
        job.spec.mounts.copy(),
        job.spec.host_ports.copy(),
        placed_at_ms,
        xcode^,
        sizing_of(job, allocation),
        egress_class,
        Optional[PrincipalClass](principal),
        vm_outputs^,
    )
    try:
        start.log_sink = start.log_sink_checked()
    except:
        start.log_sink = None
    try:
        start.validate()
        start.require_pinned()
    except error:
        raise Unsendable.invalid(String(error.code), String(error.field))
    return start^
