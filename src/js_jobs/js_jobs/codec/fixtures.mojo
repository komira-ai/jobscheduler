# =============================================================================
# fixtures.mojo: the records the codec tests and the job store suite read and
# write, and the helpers that read, set and rearrange the fields of a row as a
# later or an earlier build might write it.
#
# The port of crates/js-jobs/src/codec/test_support.rs (`LATER_FORMAT`,
# `field_of`, `set_field`, `rearranged`, and `without_field`, the `without` of
# crates/js-jobs/src/codec_tests.rs), of `full_spec`, `whole_host_spec`,
# `digest` and `policy` of crates/js-jobs/src/suite/mod.rs, of `plain_job` of
# crates/js-jobs/src/codec/rootfs_fields_tests.rs, and of `at`, `full_result`,
# `full_job`, `bare_job`, `allocation` and `shape` of
# crates/js-jobs/src/codec_tests.rs. Public, so the tests of this package and
# the suite package share them.
#
# Differences from the Rust code:
# - A fixture that Rust builds with `.expect(..)` aborts here when its input is
#   refused (every input is a literal this file owns), so the fixtures do not
#   raise.
# - A tag is a `UInt16`, a row and a value are `List[UInt8]`; Rust's `Option`
#   results are `Optional`s.
# - `Duration`s are nanoseconds (`UInt64`).
# =============================================================================

from std.os import abort

from js_state import StoreTime
from js_types import (
    CpuSeries,
    ExecMode,
    HistoryKey,
    HostId,
    ImageDigestRef,
    JobId,
    Labels,
    MemorySeries,
    ReservedKey,
    Resources,
    RetryPolicy,
    TextMap,
)
from js_wire import (
    HostPort,
    JobMount,
    Layer,
    MountMode,
    MountSource,
    PortProtocol,
    Propagation,
)

from .._ordered import OrderedMap
from ..attempt import AttemptTrail
from ..class_ import JobClass
from ..files import JobFiles
from ..ids import AllocationId, ClientName
from ..queue import QueueTrail
from ..record import (
    Booked,
    Constraints,
    DeclaredPort,
    JobSpec,
    Needs,
)
from ..record_rows import AllocationRecord, JobRecord
from ..result import JobResult, JobTiming, LogLengths, ResourceUsage
from ..states import (
    EndReason,
    Exclusion,
    AllocationStep,
    Isolation,
    JobState,
    NetworkPolicy,
    ResultReason,
)
from .core import Carried, Fields, Writer
from .rootfs_fields import FORMAT_NO_IMAGE

# A format byte no build of this one writes, for any kind of row: what a later
# build's row holds.
comptime LATER_FORMAT: UInt8 = FORMAT_NO_IMAGE + 1


# ---- reading and writing rows as another build might -----------------------


def field_of(row: List[UInt8], tag: UInt16) -> Optional[List[UInt8]]:
    """The value of field `tag` in `row`, if the row parses and holds it."""
    try:
        var fields = Fields.parse(row, FORMAT_NO_IMAGE)
        return fields.take_raw(tag)
    except:
        return None


def set_field(
    row: List[UInt8], tag: UInt16, value: List[UInt8]
) -> Optional[List[UInt8]]:
    """`row` with its field `tag` set to `value` (added, or put in place of the
    one it holds), as a later build might write it; nothing when `row` does not
    parse."""
    try:
        var fields = Fields.parse(row, FORMAT_NO_IMAGE)
        fields.insert_raw(tag, value.copy())
        var writer = Writer()
        writer.fields = fields.fields.copy()
        var format = fields.format
        try:
            return Optional[List[UInt8]](writer.finish_as(format, Carried()))
        except:
            return None
    except:
        return None


def without_field(row: List[UInt8], tag: UInt16) -> Optional[List[UInt8]]:
    """`row` without its field `tag`, written again in tag order with the
    format byte it had; nothing when `row` does not parse. (The `without` of
    the Rust tests.)"""
    try:
        var fields = Fields.parse(row, FORMAT_NO_IMAGE)
        _ = fields.take_raw(tag)
        var writer = Writer()
        writer.fields = fields.fields.copy()
        var format = fields.format
        try:
            return Optional[List[UInt8]](writer.finish_as(format, Carried()))
        except:
            return None
    except:
        return None


def rearranged(
    row: List[UInt8], without: List[UInt16]
) -> Optional[List[UInt8]]:
    """`row` with its fields in descending tag order and the fields `without`
    left out: the same record, if what is left out is a default, in bytes no
    build writes."""
    try:
        var fields = Fields.parse(row, FORMAT_NO_IMAGE)
        var out = List[UInt8]()
        out.append(fields.format)
        var tags = fields.tags()
        var i = len(tags) - 1
        while i >= 0:
            var tag = tags[i]
            var skip = False
            for j in range(len(without)):
                if without[j] == tag:
                    skip = True
            if not skip:
                var raw = fields.get_raw(tag)
                var value = raw.take()
                out.append(UInt8(tag >> 8))
                out.append(UInt8(tag & 0xFF))
                var n = len(value)
                out.append(UInt8((n >> 24) & 0xFF))
                out.append(UInt8((n >> 16) & 0xFF))
                out.append(UInt8((n >> 8) & 0xFF))
                out.append(UInt8(n & 0xFF))
                out.extend(value.copy())
            i -= 1
        return Optional[List[UInt8]](out^)
    except:
        return None


# ---- small values ------------------------------------------------------------


def at(secs: UInt64) -> StoreTime:
    """The store time `secs` whole seconds in."""
    return StoreTime(secs * 1_000_000_000)


def digest(digit: String) -> String:
    """The text of a SHA-256 digest of 64 copies of `digit`."""
    return "sha256:" + digit * 64


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _job_id(text: String) -> JobId:
    """The job id `text`; aborts when it is refused."""
    try:
        return JobId.parse(text)
    except:
        abort("fixtures: a job id")


def _host(text: String) -> HostId:
    """The host id `text`; aborts when it is refused."""
    try:
        return HostId.new(text)
    except:
        abort("fixtures: a host id")


def _text_map(*pairs: String) -> OrderedMap[String, String]:
    """The map of `pairs`, the first of each two the key."""
    var out = OrderedMap[String, String]()
    var i = 0
    while i + 1 < len(pairs):
        _ = out.insert(pairs[i].copy(), pairs[i + 1].copy())
        i += 2
    return out^


def policy(max_attempts: UInt32) -> RetryPolicy:
    """A retry policy of `max_attempts` with a 5 s first wait and a 60 s
    longest."""
    return RetryPolicy(
        max_attempts=max_attempts,
        initial_backoff_ns=Optional[UInt64](5_000_000_000),
        max_backoff_ns=Optional[UInt64](60_000_000_000),
    )


# ---- specs -------------------------------------------------------------------


def full_spec() -> JobSpec:
    """A spec with every field but the callback set to something other than its
    default: a job with a callback writes a `callback/` row and mints its
    `webhook-id`, which the checks of rows and ids that use this spec do not
    count."""
    var image: ImageDigestRef
    var history_key: HistoryKey
    var labels: Labels
    var resources: Resources
    try:
        image = ImageDigestRef.parse("team/app:1@" + digest("a"))
    except:
        abort("fixtures: full_spec")
    try:
        history_key = HistoryKey.parse(
            "root//crates/js-sched:js-sched rust_compile build"
        )
    except:
        abort("fixtures: full_spec")
    var caller = TextMap()
    _ = caller.insert("team", "infra")
    try:
        labels = Labels.from_caller(caller).with_reserved(
            ReservedKey.Run, "run-1"
        )
    except:
        abort("fixtures: full_spec")
    try:
        resources = Resources.new(
            2000, 1 << 30, 1, Optional[String]("accel-a")
        ).with_disk_bytes(1 << 32)
    except:
        abort("fixtures: full_spec")
    var command = List[String]()
    command.append("run")
    var args = List[String]()
    args.append("--fast")
    args.append("--seed=7")
    var contents = OrderedMap[String, List[UInt8]]()
    _ = contents.insert("inputs/upload", _bytes("upload-target"))
    var layers = List[Layer]()
    layers.append(Layer.from_image("team/base@" + digest("d")))
    layers.append(Layer.from_host_path("/srv/trees/sdk"))
    var mounts = List[JobMount]()
    mounts.append(
        JobMount(
            source=MountSource.from_host_path("/srv/trees/src"),
            target="/work",
            mode=MountMode.CopyOnWrite,
            sub_path=Optional[String]("lib"),
            no_exec=True,
            propagation=Propagation.Private,
        )
    )
    mounts.append(
        JobMount(
            source=MountSource.from_host_path("/srv/cache"),
            target="/work/cache",
            mode=MountMode.ReadWrite,
            sub_path=Optional[String](),
            no_exec=False,
            propagation=Propagation.Private,
        )
    )
    var host_ports = List[HostPort]()
    host_ports.append(
        HostPort(
            host_port=7070,
            container_port=Optional[UInt16](7171),
            protocol=PortProtocol.Tcp,
        )
    )
    host_ports.append(
        HostPort(
            host_port=9000,
            container_port=Optional[UInt16](9000),
            protocol=PortProtocol.Tcp,
        )
    )
    var ports = List[DeclaredPort]()
    ports.append(DeclaredPort(host=8080, container=80))
    return JobSpec(
        image=Optional[ImageDigestRef](image^),
        command=command^,
        args=args^,
        env=_text_map("MODE", "test", "LEVEL", "2"),
        needs=Needs.shape(resources^),
        constraints=Constraints(
            os=Optional[String]("linux"),
            arch=Optional[String]("x86_64"),
            exec=Optional[ExecMode](ExecMode.Container),
            capabilities=_text_map("driver", "550"),
            isolation=Isolation.Contained,
        ),
        wall_limit_secs=600,
        network=NetworkPolicy.AllowList,
        ports=ports^,
        files=JobFiles.of_contents(contents^),
        labels=labels^,
        layers=layers^,
        mounts=mounts^,
        host_ports=host_ports^,
        history_key=Optional[HistoryKey](history_key^),
        retry=Optional[RetryPolicy](policy(3)),
        callback=None,
        vm=None,
    )


def whole_host_spec() -> JobSpec:
    """`full_spec` asking for the whole host."""
    var spec = full_spec()
    spec.needs = Needs.whole_host()
    return spec^


# ---- results and records ---------------------------------------------------


def full_result() -> JobResult:
    """A result with every optional field set."""
    var cpu_points = List[UInt16]()
    cpu_points.append(0)
    cpu_points.append(16)
    cpu_points.append(40)
    var memory_points = List[UInt32]()
    memory_points.append(256)
    memory_points.append(7)
    var cpu_series = CpuSeries.new(2, cpu_points^, 5_500_000, True)
    var memory_series = MemorySeries.new(4, memory_points^, 9_500_000, True)
    return JobResult(
        exit_code=Optional[Int32](-9),
        reason=ResultReason.WallLimit,
        stdout_tail="out",
        stderr_tail="err",
        truncated=True,
        timing=JobTiming(
            queued_at=at(1),
            placed_at=Optional[StoreTime](at(2)),
            started_at=Optional[StoreTime](at(3)),
            ended_at=at(4),
        ),
        usage=Optional[ResourceUsage](
            ResourceUsage(
                cpu_time_ns=7_000_000_000,
                peak_memory_bytes=4096,
                cpu_throttle=None,
                cpu_pressure_some_ns=None,
                cpu_peak=None,
                peak_swap_bytes=None,
                peak_open_files=None,
            )
        ),
        logs=Optional[LogLengths](
            LogLengths(
                stdout_bytes=2_621_440,
                stderr_bytes=100,
                stdout_dropped=1,
                stderr_dropped=2,
            )
        ),
        cpu_series=cpu_series^,
        memory_series=memory_series^,
        input_failure=Optional[String]("input-unreadable"),
    )


def full_job() -> JobRecord:
    """A job with every optional field set."""
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(_host("host-b"), Exclusion.until(at(8)))
    _ = bars.insert(_host("host-c"), Exclusion.for_life())
    var held = List[HostId]()
    held.append(_host("host-d"))
    held.append(_host("host-a"))
    held.append(_host("host-d"))
    var capacity = List[HostId]()
    capacity.append(_host("host-e"))
    capacity.append(_host("host-a"))
    var input = List[HostId]()
    input.append(_host("host-f"))
    input.append(_host("host-a"))
    var client: ClientName
    try:
        client = ClientName.parse("ci-1")
    except:
        abort("fixtures: a client name")
    return JobRecord(
        id=_job_id("full-1"),
        spec=full_spec(),
        priority=-4,
        state=JobState.Running,
        submitted_at=at(1),
        placed_at=Optional[StoreTime](at(2)),
        started_at=Optional[StoreTime](at(3)),
        ended_at=Optional[StoreTime](at(4)),
        host=Optional[HostId](_host("host-a")),
        cancel_requested=True,
        cancel_requested_at=Optional[StoreTime](at(5)),
        result=Optional[JobResult](full_result()),
        start_failure_detail=Optional[String]("input-not-allowed"),
        lost_cause=None,
        retention_ends=Optional[StoreTime](at(6)),
        deadline_floor=Optional[StoreTime](at(7)),
        client=Optional[ClientName](client^),
        failed_prepares=2,
        prepare_bars=bars^,
        held_refusals=held^,
        capacity_refusals=capacity^,
        input_refusals=input^,
        queue=QueueTrail(),
        attempt=AttemptTrail(),
        retry_memory_bytes=None,
        class_=JobClass.Default,
        carried=Carried(),
    )


def bare_job() -> JobRecord:
    """A job with every optional field unset and every list empty."""
    var spec = whole_host_spec()
    spec.command.clear()
    spec.args.clear()
    spec.env = OrderedMap[String, String]()
    spec.constraints = Constraints.default()
    spec.network = NetworkPolicy.Nothing
    spec.ports.clear()
    spec.files = JobFiles()
    spec.labels = Labels()
    spec.layers.clear()
    spec.mounts.clear()
    spec.host_ports.clear()
    return JobRecord(
        id=_job_id("bare-1"),
        spec=spec^,
        priority=0,
        state=JobState.Queued,
        submitted_at=StoreTime(0),
        placed_at=None,
        started_at=None,
        ended_at=None,
        host=None,
        cancel_requested=False,
        cancel_requested_at=None,
        result=None,
        start_failure_detail=None,
        lost_cause=None,
        retention_ends=None,
        deadline_floor=None,
        client=None,
        failed_prepares=0,
        prepare_bars=OrderedMap[HostId, Exclusion](),
        held_refusals=List[HostId](),
        capacity_refusals=List[HostId](),
        input_refusals=List[HostId](),
        queue=QueueTrail(),
        attempt=AttemptTrail(),
        retry_memory_bytes=None,
        class_=JobClass.Default,
        carried=Carried(),
    )


def plain_job() -> JobRecord:
    """`full_job` without layers, mounts, host ports, refused start's code or
    input failure."""
    var job = full_job()
    job.spec.layers.clear()
    job.spec.mounts.clear()
    job.spec.host_ports.clear()
    job.start_failure_detail = None
    if job.result:
        var result = job.result.take()
        result.input_failure = None
        job.result = Optional[JobResult](result^)
    return job^


def shape() -> Booked:
    """A share of a host: CPU 1, memory 2, disk 3, accelerators 4, no open
    files."""
    return Booked.shape(1, 2, 3, 4, 0)


def allocation(booked: Booked) -> AllocationRecord:
    """A freed allocation of job `full-1` on `host-a` booking `booked`, with
    nothing else set."""
    return AllocationRecord(
        job=_job_id("full-1"),
        allocation_id=AllocationId.from_bits(List[UInt8](length=16, fill=7)),
        host=_host("host-a"),
        booked=booked,
        host_ports=List[UInt16](),
        step=AllocationStep.Freed,
        created_at=at(1),
        freed_at=Optional[StoreTime](at(2)),
        end_reason=Optional[EndReason](EndReason.Exited),
        prepare_deadline=None,
        wall_limit_secs=None,
        sized_from=None,
        prediction=None,
        carried=Carried(),
    )
