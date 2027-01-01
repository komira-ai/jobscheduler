# =============================================================================
# walker.mojo: a queued job as a walk offers it to the engine, the scheduler's
# request for it, what it requires of a host's capabilities and the scheduler's
# booking of its allocation.
#
# The port of crates/js-sched-placer/src/jobs_walker.rs (`Walker`, `walker`,
# `Walker::cpu_term`, `providers_of`), of crates/js-sched-placer/src/jobs_request.rs
# (`job_request`, `job_capabilities`, `booking`, the `vm.image` key) and of
# `job_network`, `JOB_TERM` and `Decided` of crates/js-sched-placer/src/jobs.rs.
#
# A `Walker` holds the job's request, what it books, the hosts its bars keep it
# off at the walk's time, the network level it asks for, the host ports it
# declares, the mount providers its layers and mounts name, its wall limit and
# the figures the curve rules fill in after: its CPU curve (or its flat figure
# for the first 62 s), whether it named its CPU, what it is predicted to hold of
# memory, its class's name, what its CPU is predicted from and its kind's curve.
# A job that books the whole host, or whose constraints are no platform
# requirements (logged), is no walker.
#
# Differences from Rust:
#
#   - `JobHold` is not here: it holds the engine's `Placed`, which comes with
#     the engine.
#   - `walker` takes the `PlaceLog` the warning is said to, where Rust's
#     `tracing` has a global subscriber; the line is a warning of the target
#     `js_placer::jobs_walker`.
#   - `Walker.wall` is `wall_ns`, nanoseconds; `barred`, `host_ports` and
#     `providers` are sorted lists (a set each in Rust); `capabilities` of a
#     job is a `TextMap`.
#   - `Decided`, a four-tuple in Rust, is a struct.
#   - `booking` answers a `Tuple` of the scheduler's resources and whether the
#     booking is the whole host.
#   - Public here: Mojo has no crate privacy.
# =============================================================================

from js_caps import MOUNT_PROVIDER_PREFIX, is_mount_provider_key
from js_jobs import Booked, Isolation, JobRecord, NetworkPolicy, Placement
from js_sched import Prediction, Request
from js_sched.ordered import set_insert
from js_sizing import JobCurve
from js_types import CpuBasis, EXEC_KEY, HostId, JobId, JobNetwork, Resources, TextMap
from js_types.sched import FarmTime, LeaseKind, Qos, WorkKey, WorkerId
from js_types.sched import Resources as SchedResources

from .curve_room_book import KindCurve, Shaped
from .log import LogField, LogLevel, PlaceLog
from .map import MapError, booking as map_booking, needs_of
from .memory_room import FOR_LIFE_MS
from .sizes_profile_ahead import FLAT_TERM_MS
from .whole_jobs import barred_hosts

# The platform key a VM job's guest image is required under; a host reports its
# images under it and the scheduler matches it by digest.
comptime VM_IMAGE: StaticString = "vm.image"

# The term of the leases the engine places for jobs: each is numbered by its
# operation, so none is a lease of the registry's (term 1) or one taken up
# (term 0).
comptime JOB_TERM: UInt64 = 2


def job_network(policy: NetworkPolicy) -> JobNetwork:
    """The network level a job's policy asks for."""
    if policy == NetworkPolicy.Nothing:
        return JobNetwork.None_
    if policy == NetworkPolicy.AllowList:
        return JobNetwork.AllowList
    return JobNetwork.Open


struct Decided(Copyable, Movable):
    """A placement the walk decided: the job, its host, what it books there and
    what its commit writes beside the booking."""

    var job: JobId
    """The job."""
    var host: HostId
    """Its host."""
    var booked: Booked
    """What it books there."""
    var placement: Placement
    """What its commit writes beside the booking."""

    def __init__(out self, var job: JobId, var host: HostId, var booked: Booked, var placement: Placement):
        """The placement of `job` on `host`, booking `booked`, with `placement`."""
        self.job = job^
        self.host = host^
        self.booked = booked^
        self.placement = placement^


struct Walker(Copyable, Movable):
    """A queued job, as a pass offers it to the engine."""

    var job: JobId
    """The job."""
    var host_isolation: Bool
    """Whether the job runs on the machine itself (host isolation)."""
    var barred: List[HostId]
    """The hosts its bars keep it off at the walk's time
    (`whole_jobs.barred_hosts`), a sorted set."""
    var request: Request
    """The scheduler's request for it."""
    var booked: Booked
    """What it books."""
    var network: JobNetwork
    """The network level the job asks for."""
    var host_ports: List[UInt16]
    """The host ports the job declares, sorted, each once."""
    var providers: List[String]
    """The mount providers the job's layers and mounts name (its
    `mount-provider.<name>` capabilities), a sorted set: a host that reports one
    of them down (`OpenHost.providers_down`) does not take it."""
    var wall_ns: UInt64
    """The job's wall limit, in nanoseconds."""
    var charge: Prediction
    """What the job is charged before a curve reads it."""
    var curve: Optional[Shaped]
    """The CPU curve the job is judged by when it leaves its CPU at 0 and its
    class has a curve under `--placement-curves on`, or would be judged by under
    `shadow`; none: it is judged by its flat figure for the first 62 s
    (`Walker.cpu_term`). The booking it is stored with is its flat number either
    way."""
    var cpu_flat: UInt64
    """What the job is charged for its CPU when it has no curve, in millicores:
    what it named when it named a CPU; when it left its CPU at 0, its class's
    flat figure, or, while no host's bounds are known, the figure the job was
    sized to."""
    var cpu_named: Bool
    """Whether the job named its CPU (set by the engine, which reads the job as
    it was submitted, not as it was sized): the host sum charges it that figure
    for its life (`FOR_LIFE_MS`), as the memory sum charges a job that named its
    memory, where a job that left it at 0 is charged by its class's curve or the
    flat figure for the first 62 s."""
    var memory: JobCurve
    """What the job is predicted to hold of memory from its start, in bytes, as
    a host's memory sum reads it: its class's, target class's or kind's curve at
    age 0, its flat figure for its life when none of them has one, or its
    booking for its life when it named its memory. Nothing under
    `--placement-curves off`, which judges no memory by curve."""
    var class_: Optional[String]
    """Its class's name, for the curve mode's lines, under
    `--placement-curves shadow` and `on`; none under `off`."""
    var cpu_basis: CpuBasis
    """What the job's CPU is predicted from, for the prediction its placement
    keeps; meaningful under `--placement-curves shadow` and `on` only."""
    var kind_curve: Optional[KindCurve]
    """Its kind's curve, when its class and target class have no curve and its
    kind has one, for the prediction its placement keeps; booked only when it is
    `curve` too (`--placement-kind-curves on`)."""

    def __init__(
        out self,
        var job: JobId,
        host_isolation: Bool,
        var barred: List[HostId],
        var request: Request,
        var booked: Booked,
        network: JobNetwork,
        var host_ports: List[UInt16],
        var providers: List[String],
        wall_ns: UInt64,
        var charge: Prediction,
        cpu_flat: UInt64,
    ):
        """A walker for a queued job of a share: no curve, its CPU not named,
        no memory curve, no class, no profile."""
        self.job = job^
        self.host_isolation = host_isolation
        self.barred = barred^
        self.request = request^
        self.booked = booked^
        self.network = network
        self.host_ports = host_ports^
        self.providers = providers^
        self.wall_ns = wall_ns
        self.charge = charge^
        self.curve = Optional[Shaped]()
        self.cpu_flat = cpu_flat
        self.cpu_named = False
        self.memory = JobCurve()
        self.class_ = Optional[String]()
        self.cpu_basis = CpuBasis.NoProfile()
        self.kind_curve = Optional[KindCurve]()

    def cpu_term(self) -> JobCurve:
        """The job's CPU as the host sum reads it, from its start: what it named
        for its life (`FOR_LIFE_MS`) when it named its CPU, else its class's
        curve at age 0, or its flat figure for the first `FLAT_TERM_MS` when it
        has none; not yet held to a host's cores."""
        if self.cpu_named:
            return JobCurve.held(self.cpu_flat, FOR_LIFE_MS)
        if self.curve:
            return self.curve.value().curve.copy()
        return JobCurve.held(self.cpu_flat, FLAT_TERM_MS)


def walker(job: JobRecord, now: FarmTime, log: PlaceLog) -> Optional[Walker]:
    """The queued `job` as a pass offers it to the engine at `now`; none for a
    job that books the whole host (the pass queues it with the engine's
    whole-host jobs), and for one whose constraints are no platform requirements
    (said to `log` as a warning)."""
    if not job.spec.needs.is_shape():
        return Optional[Walker]()
    var resources = job.spec.needs.resources()
    var request: Request
    try:
        request = job_request(job, resources)
    except error:
        var fields = List[LogField]()
        fields.append(LogField("job", String(job.id.as_str())))
        fields.append(LogField("error", String(error)))
        log.say(
            LogLevel.Warn,
            "js_placer::jobs_walker",
            "a queued job's constraints are no platform requirements; it is not placed",
            fields,
        )
        return Optional[Walker]()
    var ports = List[UInt16]()
    for i in range(len(job.spec.ports)):
        _ = set_insert(ports, job.spec.ports[i].host)
    var charge = Prediction(
        cpu_millis=resources.cpu_millis(),
        memory_bytes=resources.memory_bytes(),
        cold=False,
        life_minutes=1,
    )
    return Optional[Walker](
        Walker(
            job.id.copy(),
            job.spec.constraints.isolation == Isolation.Host,
            barred_hosts(job, now),
            request^,
            Booked.shape(
                resources.cpu_millis(),
                resources.memory_bytes(),
                resources.disk_bytes(),
                resources.gpus(),
                resources.open_files(),
            ),
            job_network(job.spec.network),
            ports^,
            providers_of(job),
            job.spec.wall_limit_secs * 1_000_000_000,
            charge^,
            resources.cpu_millis(),
        )
    )


def providers_of(job: JobRecord) -> List[String]:
    """The names of the mount providers `job` requires, a sorted set: its
    capabilities of the form `mount-provider.<name>`, with the prefix taken
    off."""
    var out = List[String]()
    var keys = job.spec.constraints.capabilities.keys()
    var prefix = String(MOUNT_PROVIDER_PREFIX)
    for i in range(len(keys)):
        if is_mount_provider_key(keys[i]):
            _ = set_insert(out, String(keys[i][byte = prefix.byte_length() :]))
    return out^


def job_request(job: JobRecord, resources: Resources) raises MapError -> Request:
    """The scheduler's request for the queued `job`, which needs `resources`: its
    capabilities (`layered-rootfs` among them for a job with layers, mounts or
    host ports), with its `os`, `arch` and `exec` when it names them, as platform
    requirements, its GPU class as `gpu.kind`, and the booking of `resources`, as
    an `action` lease at `batch` urgency, named by its job id. A job that runs in
    a VM (`spec.vm`) is a `vm` lease instead: it books the same CPUs and memory
    in full and one VM slot, and requires a host that reports its image.
    Admission asks a host for the same `exec`, so a job is placed only where it
    was admitted.

    Raises `MapError` as `map.needs_of`."""
    var capabilities = job_capabilities(job)
    var kind = LeaseKind.Action
    var booked = map_booking(resources)
    if job.spec.vm:
        kind = LeaseKind.Vm
        booked = booked.with_vms(1)
    return Request(
        key=WorkKey.new(String("job"), job.id.as_str()),
        qos=Qos.Batch(),
        kind=kind,
        resources=booked^,
        needs=needs_of(capabilities, resources),
        hermetic=False,
        do_not_cache=True,
        whole_worker=False,
        pin=Optional[WorkerId](),
    )


def job_capabilities(job: JobRecord) -> TextMap:
    """What `job` requires of a host's capabilities: its constraints'
    capabilities, with its `os`, `arch` and `exec` when it names them, and
    `vm.image` (its guest image, matched by digest) when it runs in a VM. The
    request of a queued job (`job_request`) and of a whole-host job are made of
    it, so both are placed only on a host of the platform they name."""
    var capabilities = TextMap()
    var keys = job.spec.constraints.capabilities.keys()
    var values = job.spec.constraints.capabilities.values()
    for i in range(len(keys)):
        _ = capabilities.insert(keys[i].copy(), values[i].copy())
    if job.spec.constraints.os:
        _ = capabilities.insert(String("os"), job.spec.constraints.os.value().copy())
    if job.spec.constraints.arch:
        _ = capabilities.insert(String("arch"), job.spec.constraints.arch.value().copy())
    if job.spec.constraints.exec:
        _ = capabilities.insert(String(EXEC_KEY), job.spec.constraints.exec.value().name())
    if job.spec.vm:
        _ = capabilities.insert(String(VM_IMAGE), job.spec.vm.value().image.as_str())
    return capabilities^


def booking(booked: Booked) -> Tuple[SchedResources, Bool]:
    """The scheduler's booking of `booked`, and whether it is the whole host.
    The scheduler books no open files: the walk's ledger holds a host to its
    budget."""
    if booked.is_shape():
        var resources = (
            SchedResources.new(booked.cpu_millis, booked.memory_bytes)
            .with_gpus(booked.accelerators)
            .with_disk_bytes(booked.disk_bytes)
        )
        return (resources^, False)
    return (SchedResources.new(0, 0), True)
