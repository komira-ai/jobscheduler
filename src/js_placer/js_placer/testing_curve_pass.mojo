# =============================================================================
# testing_curve_pass.mojo: what the whole-pass tests of the curve mode share:
# a placer over the host `a` of 88 cores on the job tables of the in-memory
# store, running and queued jobs recorded in the tables, and one pass of the
# placer over them. The store's clock and the placer's are the test's.
#
# The port of the helpers of crates/js-sched-placer/src/curve_pass_tests.rs
# (`placer_in`, `running`, `running_named`, `pass`, `offering`, `crowded`,
# `now_at`, `free`, `queued_named`, `state_of`).
#
# Differences from the Rust helpers:
#
#   - The sink `Silent` is a `Recorder` of `testing_jobs`, which tells nothing
#     back to a test that does not ask.
#   - A tuple argument is separate arguments, in order; `crowded` answers a
#     `PassRig`.
#   - The engine is taken with `placer.engine()` and let go with `release()`;
#     `teach_placer` and `with_engine` take it for one call.
# =============================================================================

from clock import ManualClock
from js_jobs import AllocationRecord, Capacity, ClientName, EndReason, JobId, JobState, NewJob
from .testing_curve_room import GIB, MIB, NOW_MS, booking, naming, names_of, spec_of_class
from js_sched.ordered import OrderedMap
from js_types import HostId
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig

from .curves import CurveSettings
from .engine import Settings
from .engine_hosts import host_up
from .pass_sinks import JobHosts
from .placer import SchedPlacer
from .placer_passes import place_jobs_with
from .room import OpenHost
from .sizes_class import Curves
from .testing import Tables, at, host
from .testing_curves import burst_at, queued_of, teach
from .testing_engine import capped_shape
from .testing_jobs import Recorder


struct PassRig(Movable):
    """A placer over the host `a` and the job tables, both on clocks the test moves."""

    var placer: SchedPlacer[ManualClock]
    """The placer."""
    var clock: ManualClock
    """The placer's clock, at `NOW_MS` when the rig is made."""
    var tables: Tables
    """The job tables."""

    def __init__(out self, curves: Curves, var curve: CurveSettings) raises:
        """A placer in mode `curves` that books by curve as `curve` says, over the host `a` of 88 cores, at `NOW_MS`; empty tables."""
        self.clock = ManualClock()
        self.clock.advance_ns(NOW_MS * 1_000_000)
        var settings = Settings()
        settings.curves = curves
        self.placer = SchedPlacer[ManualClock](settings^, self.clock.copy()).with_curve_settings(curve^)
        self.tables = Tables()
        var `guard` = self.placer.engine()
        host_up(`guard`.cell[].engine, host("a"), capped_shape(88_000, 256 * GIB), at(NOW_MS))
        `guard`.release()

    def teach(mut self, class_: String, runs: Int, points: List[UInt16]) raises:
        """Teaches the engine's history `runs` runs of `class_` whose CPU series is `points`."""
        var `guard` = self.placer.engine()
        teach(`guard`.cell[].engine.sizes, self.tables, class_, runs, points)
        `guard`.release()

    def running(mut self, id: String, class_: String, cpu: UInt64, started: Bool) raises -> AllocationRecord:
        """The job `id` of `class_`, which leaves its CPU to its class's history, booked `cpu` millicores and 64 MiB, placed on `a`, and started at the store's time now when `started` says so (else it is only starting): its allocation."""
        return self.running_named(id, class_, 0, cpu, started)

    def running_named(
        mut self, id: String, class_: String, named: UInt64, cpu: UInt64, started: Bool
    ) raises -> AllocationRecord:
        """`running`, the job naming `named` millicores of CPU in its needs (0: none, sized by the history) and booked `cpu`."""
        var job = JobId.parse(id)
        var new = NewJob(
            id=Optional[JobId](job.copy()),
            spec=spec_of_class(class_, named, 64 * MIB),
            priority=0,
            client=Optional[ClientName](),
        )
        _ = self.tables.jobs.insert_queued(new)
        var placed = self.tables.jobs.place(job, host("a"), booking(cpu, 64 * MIB))
        _ = self.tables.jobs.transition(job, JobState.Placed, JobState.Starting)
        if started:
            _ = self.tables.jobs.transition(job, JobState.Starting, JobState.Running)
        return placed[1].copy()

    def queued(mut self, id: String, class_: String) raises:
        """Records the queued job `id` of `class_`, which leaves its CPU to its class's history."""
        _ = queued_of(self.tables, id, class_)

    def queued_named(mut self, id: String, cpu: UInt64) raises:
        """Records the queued job `id` of the class `small`, which names `cpu` millicores and 64 MiB."""
        var new = NewJob(
            id=Optional[JobId](JobId.parse(id)),
            spec=spec_of_class("small", cpu, 64 * MIB),
            priority=0,
            client=Optional[ClientName](),
        )
        _ = self.tables.jobs.insert_queued(new)

    def pass_(mut self, offer: OpenHost) raises -> List[JobId]:
        """One pass of the placer over the tables with `a` open as `offer` says: the jobs it placed."""
        self.placer.heard(host("a"), Optional[NodeLoad]())
        var open = OrderedMap[HostId, OpenHost]()
        open.insert(host("a"), offer.copy())
        var on = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
        var told = Recorder()
        return place_jobs_with(self.placer, self.tables.jobs, on, told.copy(), told.copy())

    def now_at(mut self, ms: UInt64):
        """Moves the store's clock and the placer's to `ms`, never back."""
        var now = self.clock.now_ns() // 1_000_000
        if ms > now:
            self.clock.advance_ns((ms - now) * 1_000_000)
        self.tables.set_ms(ms)

    def free(mut self, id: String) raises:
        """Frees the allocation of the job `id`: its host confirmed the job is gone."""
        _ = self.tables.jobs.free(JobId.parse(id), EndReason.Exited)

    def state_of(mut self, id: String) raises -> JobState:
        """The state of the job `id` in the store."""
        return self.tables.jobs.get_job(JobId.parse(id)).value().state


def offering(cpu_millis: UInt64) -> OpenHost:
    """A host that holds its bookings to `cpu_millis` of CPU, as the store does for a host that reports load admission, and to the memory and disk of its hello."""
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(cpu_millis=cpu_millis, memory_bytes=256 * GIB, disk_bytes=0, accelerators=0, open_files=None)
    )
    return offer^


def crowded_in(curves: Curves) raises -> PassRig:
    """The host `a` of `crowded` in mode `curves`."""
    var rig = PassRig(curves, CurveSettings())
    rig.teach("early", 24, burst_at(20, 352, 140))
    for n in range(3):
        _ = rig.running_named("fill-" + String(n), "fill", 28_000, 28_000, True)
    rig.queued("next", "early")
    return rig^


def crowded() raises -> PassRig:
    """A host `a` whose three running jobs of 28 000 m (84 000 m, predicted for 62 s) leave a job of `early` (1000 m flat) room by its flat number only (its burst of 22 000 m from 20 s does not fit the 88 000 m of the host), and that job queued as `next`."""
    var rig = PassRig(Curves.On, naming(List[String]()))
    rig.teach("early", 24, burst_at(20, 352, 140))
    for n in range(3):
        _ = rig.running_named("fill-" + String(n), "fill", 28_000, 28_000, True)
    rig.queued("next", "early")
    return rig^
