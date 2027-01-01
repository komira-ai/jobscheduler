# =============================================================================
# testing_room.mojo: what the tests of the passes over the hosts' room share: a placer and job tables over the hosts `a` and `b` on clocks the test sets, and a sink that keeps the refusals a pass tells.
#
# The port of `Rig` and `Told` of crates/js-sched-placer/src/room_tests.rs and room_open_files_tests.rs and of `Told` of refusals_tests.rs.
#
# Differences from Rust:
#
#   - `RoomRig` is a placer over its own `ManualClock`, which it moves with `set`; a `SchedPlacer` here holds a copy of the clock it was built with, so `set` moves both clocks.
#   - `RoomRig.hold` records the job as `Tables.hold` does: it asks for what the booking books, where Rust's asks for a core and a GiB whatever it books.
#   - `RoomRig.pass_` and `RoomRig.pass_told` take the tables by `mut self` and tell the refusals to a `Told`.
#   - `Told` is a shared handle: a copy tells the same record.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_jobs import AllocationRecord, Booked, JobId, JobState
from js_placer.engine import Settings
from js_placer.engine_hosts import host_up
from js_placer.engine_jobs import sync_jobs
from js_placer.pass_sinks import NoStarts, PassMetrics
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs
from js_placer.room import OpenHost
from js_placer.testing import Tables, at, host
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad

comptime GIB: UInt64 = UInt64(1) << 30


@fieldwise_init
struct Said(Copyable, Movable, Equatable):
    """A refusal a pass told its metrics: the host and the reason."""

    var host: HostId
    """The host that refused."""
    var reason: String
    """The reason's name."""

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.reason == other.reason


struct _Cell(Movable):
    var told: List[Said]

    def __init__(out self):
        self.told = List[Said]()


struct Told(PassMetrics, Copyable, Movable):
    """The refusals a pass told its metrics, by host and reason. A copy tells the same record."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        """A sink that was told nothing."""
        self._cell = ArcPointer[_Cell](_Cell())

    def job_placed(self, waited_ns: UInt64):
        """Tells nothing of a placement."""
        pass

    def store_write_failed(self):
        """Tells nothing of a failed write."""
        pass

    def refused(self, host: HostId, reason: String):
        """Keeps the refusal."""
        self._cell[].told.append(Said(host.copy(), reason))

    def pairs(self) -> List[Said]:
        """The refusals told, in order."""
        return self._cell[].told.copy()


struct RoomRig(Movable):
    """A placer and job tables over the hosts `a` and `b`, each of 16 GiB, on clocks the test sets."""

    var clock: ManualClock
    """The placer's clock."""
    var placer: SchedPlacer[ManualClock]
    """The placer."""
    var tables: Tables
    """The job tables."""

    def __init__(out self, cpu_millis: UInt64) raises:
        """A rig whose engine knows both hosts, of `cpu_millis`, with both clocks at 5 s."""
        self.clock = ManualClock()
        self.placer = SchedPlacer[ManualClock](Settings(), self.clock.copy())
        self.tables = Tables()
        var `guard` = self.placer.engine()
        for name in ["a", "b"]:
            var caps = TextMap()
            _ = caps.insert("arch", "x86_64")
            var resources = Resources.new(cpu_millis, 16 * GIB, 0, Optional[String]())
            host_up(`guard`.cell[].engine, host(name), Shape.new(resources^, caps^), at(0))
        `guard`.release()
        self.set(5_000)

    @staticmethod
    def new() raises -> Self:
        """A rig of hosts of 8 cores."""
        return Self(8_000)

    def set(self, ms: UInt64):
        """Moves both clocks to `ms` milliseconds, never back."""
        var now = self.clock.now_ns() // 1_000_000
        if ms > now:
            self.clock.advance_ns((ms - now) * 1_000_000)
        self.tables.set_ms(ms)

    def hold(self, id: String, on: String, booked: Booked) raises -> AllocationRecord:
        """Records the job `id` as placed on `on`, booking `booked`."""
        return self.tables.hold(id, host(on), booked)

    def measure(self, name: String, busy: UInt64) raises:
        """Two load readings of `name` that show `busy` millicores in use, as its agent sends them, after the engine holds the live allocations of the tables, leaving both clocks at 10 s."""
        var live = self.tables.jobs.live_allocations()
        var `guard` = self.placer.engine()
        sync_jobs(`guard`.cell[].engine, live, List[JobId]())
        `guard`.release()
        self.set(5_000)
        self.placer.heard(host(name), Optional[NodeLoad](_reading(1, 0)))
        self.set(10_000)
        self.placer.heard(host(name), Optional[NodeLoad](_reading(2, busy)))

    def pass_told(mut self, open: OrderedMap[HostId, OpenHost], told: Told) raises -> List[JobId]:
        """A pass over `open` that tells `told` its refusals: the jobs it placed."""
        return place_jobs(self.placer, self.tables.jobs, open, NoStarts(), told.copy())

    def pass_(mut self, open: OrderedMap[HostId, OpenHost]) raises -> List[JobId]:
        """A pass over `open`: the jobs it placed."""
        return self.pass_told(open, Told())

    def host_of(self, id: String) raises -> Optional[HostId]:
        """The host of the job `id`, if it is placed."""
        return self.tables.jobs.get_job(JobId.parse(id)).value().host.copy()

    def queued(self, id: String) raises -> Bool:
        """Whether the job `id` is still queued."""
        var job = self.tables.jobs.get_job(JobId.parse(id))
        return Bool(job) and job.value().state == JobState.Queued

    def charged_on_a(self) raises -> UInt64:
        """The open files the live allocations of the host `a` are charged together."""
        var sum = UInt64(0)
        for allocation in self.tables.jobs.live_allocations():
            if allocation.host == host("a") and allocation.booked.is_shape():
                sum += allocation.booked.open_files
        return sum

    def charge_of(self, id: String) raises -> UInt64:
        """What the allocation of `id` is charged of its host's open files."""
        var allocation = self.tables.jobs.get_allocation(JobId.parse(id)).value().copy()
        return allocation.booked.open_files


def _reading(seq: UInt64, used: UInt64) -> NodeLoad:
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = used * 5_000
    return load^
