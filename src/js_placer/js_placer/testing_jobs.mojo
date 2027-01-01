# =============================================================================
# testing_jobs.mojo: what the tests of the pass over the job tables share: a sink that records what a pass tells, and a placer over the hosts `a` and `b` with job tables on the in-memory store, on clocks the test moves.
#
# The port of `Recorder` and `Rig` of crates/js-sched-placer/src/jobs_tests.rs.
#
# Differences from Rust:
#
#   - `Recorder` is a shared handle (a copy tells the same record); it is the `PassMetrics` and the `JobStarts` of a pass. `placed` holds the waits in nanoseconds.
#   - A `Rig` method that runs a pass takes `mut self`: the pass takes the job store as `mut`.
#   - `Rig.engine_guard()` is Rust's `rig.placer.engine()`; read the engine as `guard.cell[].engine`.
#   - `host_job` and the clocks follow the Rust methods of the same names.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_jobs import ClientName, Isolation, JobRecord, Needs, NewJob, VmJob
from js_sched.ordered import OrderedMap
from js_types import ExecMode, HostId, JobId, Resources, Shape, TextMap, VmImage
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig

from js_sched import Backfill

from .engine import Settings
from .engine_hosts import host_up
from .engine_jobs import sync_jobs
from .oldest import OldestQueued
from .pass_sinks import JobHosts, JobStarts, PassMetrics
from .placer import EngineGuard, SchedPlacer
from .placer_passes import place_jobs_with
from .room import OpenHost
from .testing import Tables, at, host, spec_of
from .testing_engine import every, hosts, occupy, settings


struct _Told(Movable):
    var placed: List[UInt64]
    var started: List[Tuple[JobId, HostId]]
    var tainted: List[Tuple[HostId, JobId]]
    var failed: Int
    var status_writes: Int
    var oldest: List[OldestQueued]

    def __init__(out self):
        self.placed = List[UInt64]()
        self.started = List[Tuple[JobId, HostId]]()
        self.tainted = List[Tuple[HostId, JobId]]()
        self.failed = 0
        self.status_writes = 0
        self.oldest = List[OldestQueued]()


struct Recorder(PassMetrics, JobStarts, Copyable, Movable):
    """What a pass told its metrics and its starts. A copy tells the same record."""

    var _cell: ArcPointer[_Told]

    def __init__(out self):
        """A recorder that was told nothing."""
        self._cell = ArcPointer[_Told](_Told())

    def job_placed(self, waited_ns: UInt64):
        """Keeps how long a placed job waited."""
        self._cell[].placed.append(waited_ns)

    def store_write_failed(self):
        """Counts a write that did not commit."""
        self._cell[].failed += 1

    def queue_status_written(self):
        """Counts a queue status written."""
        self._cell[].status_writes += 1

    def oldest_queued(self, oldest: OldestQueued):
        """Keeps what a pass told of the oldest queued job."""
        self._cell[].oldest.append(oldest)

    def told_oldest(self) -> List[OldestQueued]:
        """What the passes told of the oldest queued job, in order."""
        return self._cell[].oldest.copy()

    def placed(self, job: JobId, host: HostId):
        """Keeps a start handed on."""
        self._cell[].started.append((job.copy(), host.copy()))

    def tainted(self, host: HostId, job: JobId):
        """Keeps a taint told."""
        self._cell[].tainted.append((host.copy(), job.copy()))

    def waits(self) -> List[UInt64]:
        """How long each placed job waited, in nanoseconds, in order."""
        return self._cell[].placed.copy()

    def started(self) -> List[Tuple[JobId, HostId]]:
        """The starts handed on, in order."""
        return self._cell[].started.copy()

    def taints(self) -> List[Tuple[HostId, JobId]]:
        """The taints told, in order."""
        return self._cell[].tainted.copy()

    def failures(self) -> Int:
        """How many writes failed."""
        return self._cell[].failed

    def status_writes(self) -> Int:
        """How many queue statuses were written."""
        return self._cell[].status_writes


def same_ids(a: List[JobId], b: List[JobId]) -> Bool:
    """Whether two lists hold the same ids in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct Rig(Movable):
    """A placer over the hosts `a` and `b` and job tables, both on clocks the test moves."""

    var clock: ManualClock
    """The placer's clock."""
    var placer: SchedPlacer[ManualClock]
    """The placer."""
    var tables: Tables
    """The job tables."""

    def __init__(out self, held: List[Tuple[String, List[UInt64]]]) raises:
        """A rig whose engine is built at zero over `a` and `b`, each busy with the allocations given: the jobs `held-<seq>` are placed on them in the tables and the engine takes the allocations up as the pass does."""
        self.clock = ManualClock()
        self.placer = SchedPlacer[ManualClock](Settings(), self.clock.copy())
        self.tables = Tables()
        var candidates = every(held)
        var `guard` = self.placer.engine()
        for candidate in candidates:
            host_up(`guard`.cell[].engine, candidate.host, candidate.shape, at(0))
        sync_jobs(`guard`.cell[].engine, occupy(self.tables, candidates), List[JobId]())
        `guard`.release()

    def __init__(out self, *, var clock: ManualClock, var placer: SchedPlacer[ManualClock], var tables: Tables):
        """A rig of the parts given."""
        self.clock = clock^
        self.placer = placer^
        self.tables = tables^

    @staticmethod
    def backfilling() raises -> Self:
        """A placer that backfills (bounds enforced, a day's ceiling, the default minute's margin) over `a`, of 8 cores and 16 GiB, which reports the capabilities of a host that serves a provider's tree, and `b`, of 32 cores and 64 GiB (room for every small job of the stream), which reports nothing."""
        var clock = ManualClock()
        var cfg = Settings()
        cfg.backfill = Backfill.enforced(UInt64(86_400) * 1_000_000_000)
        var placer = SchedPlacer[ManualClock](cfg^, clock.copy())
        var `guard` = placer.engine()
        for name in ["a", "b"]:
            var caps = TextMap()
            if name == "a":
                _ = caps.insert("layered-rootfs", "true")
                _ = caps.insert("mount-provider.tierstore", "true")
            _ = caps.insert("arch", "x86_64")
            var cores = UInt64(8) if name == "a" else UInt64(32)
            var resources = Resources.new(cores * 1000, cores * (UInt64(2) << 30), 0, Optional[String]())
            host_up(`guard`.cell[].engine, host(name), Shape.new(resources^, caps^), at(0))
        `guard`.release()
        return Self(clock=clock^, placer=placer^, tables=Tables())

    @staticmethod
    def reporting(reports: List[List[Tuple[String, String]]]) raises -> Self:
        """A rig whose engine knows the hosts `a` and `b` (quiet, of 8 cores and 16 GiB), each reporting the capabilities `reports` gives it besides its `arch`."""
        var rig = Self(List[Tuple[String, List[UInt64]]]())
        var names = List[String]()
        names.append("a")
        names.append("b")
        var `guard` = rig.placer.engine()
        for i in range(len(names)):
            var caps = TextMap()
            for entry in reports[i]:
                _ = caps.insert(entry[0], entry[1])
            _ = caps.insert("arch", "x86_64")
            var resources = Resources.new(8000, UInt64(16) << 30, 0, Optional[String]())
            host_up(`guard`.cell[].engine, host(names[i]), Shape.new(resources^, caps^), at(0))
        `guard`.release()
        return rig^

    @staticmethod
    def busy() raises -> Self:
        """Both hosts busy with an allocation."""
        var held = List[Tuple[String, List[UInt64]]]()
        held.append(("a", seqs(1, 1)))
        held.append(("b", seqs(2, 2)))
        return Self(held)

    @staticmethod
    def quiet() raises -> Self:
        """Both hosts quiet."""
        var held = List[Tuple[String, List[UInt64]]]()
        held.append(("a", List[UInt64]()))
        held.append(("b", List[UInt64]()))
        return Self(held)

    def at(self, ms: UInt64):
        """Moves the placer's clock and the store's to `ms` milliseconds."""
        var now = self.clock.now_ns() // 1_000_000
        if ms > now:
            self.clock.advance_ns((ms - now) * 1_000_000)
        self.tables.set_ms(ms)

    def open(self) raises -> OrderedMap[HostId, OpenHost]:
        """The hosts that may take a job, each with the default ceiling and running host jobs."""
        var open = OrderedMap[HostId, OpenHost]()
        for name in ["a", "b"]:
            var offer = OpenHost()
            offer.host_jobs = True
            open.insert(host(name), offer^)
        return open^

    def host_job(self, id: String, var needs: Needs) raises -> JobRecord:
        """Records the queued job `id` that asks for `needs` and runs on the host itself."""
        var spec = spec_of(needs^, 600)
        spec.constraints.isolation = Isolation.Host
        var new = NewJob(
            id=Optional[JobId](JobId.parse(id)),
            spec=spec^,
            priority=0,
            client=Optional[ClientName](),
        )
        return self.tables.jobs.insert_queued(new).record.copy()

    def beat(self) raises:
        """A heartbeat of each host with no reading."""
        for name in ["a", "b"]:
            self.placer.heard(host(name), Optional[NodeLoad]())

    def go(mut self, recorder: Recorder) raises -> List[JobId]:
        """A pass with the pool's settings after both hosts said hello: the jobs it placed."""
        var whole = settings()
        return self.pass_(Optional[WholeNodeConfig](whole^), ["a", "b"], recorder)

    def pass_(mut self, whole: Optional[WholeNodeConfig], hello: List[String], recorder: Recorder) raises -> List[JobId]:
        """A pass with the pool settings `whole`, the hosts `hello` having said hello, after both hosts' heartbeats."""
        self.beat()
        var on = JobHosts(self.open(), hosts(hello), List[HostId](), whole.copy())
        return place_jobs_with(self.placer, self.tables.jobs, on, recorder.copy(), recorder.copy())


def seqs(first: UInt64, last: UInt64) -> List[UInt64]:
    """The numbers `first` to `last`, both included."""
    var out = List[UInt64]()
    for n in range(Int(first), Int(last) + 1):
        out.append(UInt64(n))
    return out^


def read_job(rig: Rig, id: JobId) raises -> JobRecord:
    """The job `id` as the tables hold it."""
    return rig.tables.jobs.get_job(id).value().copy()


def share_with(rig: Rig, id: String, exec: Optional[ExecMode], caps: List[Tuple[String, String]]) raises -> JobId:
    """Records the queued job `id` asking for one core and 1 GiB, with the execution mode `exec` and the capabilities `caps`."""
    var resources = Resources.new(1000, UInt64(1) << 30, 0, Optional[String]())
    var spec = spec_of(Needs.shape(resources^), 600)
    spec.constraints.exec = exec.copy()
    for entry in caps:
        _ = spec.constraints.capabilities.insert(entry[0], entry[1])
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec^,
        priority=0,
        client=Optional[ClientName](),
    )
    return rig.tables.jobs.insert_queued(new).record.id.copy()


def placed_on(mut rig: Rig, id: JobId) raises -> Optional[HostId]:
    """The host the job is placed on after one pass at 1 s, none if it stays queued."""
    rig.at(1_000)
    _ = rig.go(Recorder())
    return read_job(rig, id).host.copy()


def reports(a: List[Tuple[String, String]], b: List[Tuple[String, String]]) -> List[List[Tuple[String, String]]]:
    """The capabilities the hosts `a` and `b` report."""
    var out = List[List[Tuple[String, String]]]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def caps(first: String = "", first_value: String = "", second: String = "", second_value: String = "") -> List[Tuple[String, String]]:
    """The capabilities named: none, or one, or two pairs."""
    var out = List[Tuple[String, String]]()
    if first != "":
        out.append((first, first_value))
    if second != "":
        out.append((second, second_value))
    return out^


def share_vm(rig: Rig, id: String, image: VmImage, caps: List[Tuple[String, String]]) raises -> JobId:
    """Records the queued job `id` asking for one core and 1 GiB that runs in a VM of `image`, with the capabilities `caps`."""
    var resources = Resources.new(1000, UInt64(1) << 30, 0, Optional[String]())
    var spec = spec_of(Needs.shape(resources^), 600)
    for entry in caps:
        _ = spec.constraints.capabilities.insert(entry[0], entry[1])
    spec.vm = Optional[VmJob](VmJob(image.copy(), List[String]()))
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec^,
        priority=0,
        client=Optional[ClientName](),
    )
    return rig.tables.jobs.insert_queued(new).record.id.copy()
