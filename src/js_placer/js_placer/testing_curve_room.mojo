# =============================================================================
# testing_curve_room.mojo: what the tests of the curve room share: hosts of 88
# cores in a curve mode, the classes `early`, `late` and `steady` taught, live
# allocations as a pass holds them, walks over open hosts at a farm time the
# test sets, and the reads of the refusals a walk booked.
#
# The port of the helpers of the module `tests` of
# crates/js-sched-placer/src/curve_room_tests.rs (`shape`, `engine_in`, `mode`,
# `teach_bursts`, `live`, `port_held`, `declaring`, `forwarding`, `reading`,
# `walk`, `refusal`, `bursts`, `steady`, `old_steady`, `leased`) and of the
# helpers of crates/js-sched-placer/src/sizes_curve_rig.rs that they call
# (`booking`, `spec_of_class`, `busy_until`, `teach_ends`, `teach_shaped`,
# `teach_brief_burst`).
#
# Differences from the Rust helpers:
#
#   - A tuple argument is separate arguments, in order.
#   - The placements of a walk are an `OrderedMap[JobId, HostId]` (a `BTreeMap`
#     in Rust), the jobs that wait a `List[Waiting]`; `placed_text` and
#     `waiting_text` say them as `job@host` and `job:capable` lines, which a test
#     compares whole.
#   - `refusal` answers a `Said` of the figures of one refusal, where Rust
#     answers a tuple; `said` adds the terms.
#   - The capturing of log lines is `PlaceLog.capturing_targets()`, set on the
#     engine's sizes (`capture`).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import (
    AllocationId,
    Booked,
    Capacity,
    CpuPeak,
    DeclaredPort,
    JobEnd,
    JobId,
    JobRecord,
    JobSpec,
    NetworkPolicy,
    Output,
    ResourceUsage,
)
from js_sched.ordered import OrderedMap, set_of
from js_sched.refusal import RefusalKind
from js_sizing import Key
from js_types import CpuSeries, HostId, JobNetwork, MemorySeries, Shape
from js_types.sched.usage import NodeLoad
from js_wire import NetworkCeiling, PortRange

from .curve_room_book import Ended, LiveJob
from .curve_table import HostTable
from .curves import CurveHosts, CurveSettings
from .engine import Engine, Settings
from .engine_curve import table_of
from .engine_hosts import curve_view, heard, host_up
from .sizes_base import bounds_of
from .sizes_mean_on import set_bounds
from .engine_jobs import take_job
from .engine_predict import take_refused
from .engine_walk import walk_jobs
from .engine_jobs import Waiting
from .log import PlaceLog
from .room import OpenHost
from .sizes import JobSizes
from .sizes_class import Curves
from .sizes_mean import MeanKeys, mean_keys_of
from .sizes_observe_on import observe
from .testing import Tables, at, host, spec_of
from .testing_curves import GRANULARITY, IDLE, burst_at, queued_of, run_booking, series_run, teach
from .testing_engine import capped_shape
from .testing_sizes import booked, of_class, needs, output, ran_for

comptime NOW_MS: UInt64 = 5_000_000
"""The farm time of the walks, in milliseconds."""
comptime MIB: UInt64 = 1 << 20
"""One mebibyte."""
comptime GIB: UInt64 = 1 << 30
"""One gibibyte."""
comptime LIMIT: UInt64 = 88_000
"""The cores a host of the tests has, the limit of a curve host: 88 000 m."""


def shape() raises -> Shape:
    """A host of 88 cores and 256 GiB."""
    return capped_shape(88_000, 256 * GIB)


def mode(curves: Curves) -> Settings:
    """The settings of mode `curves`."""
    var settings = Settings()
    settings.curves = curves
    return settings^


def names_of(*names: String) -> List[String]:
    """The names given, as a list."""
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def engine_in(var settings: Settings, var curve: CurveSettings, names: List[String]) raises -> Engine:
    """An engine in the mode of `settings` that books by curve as `curve` says, over the hosts `names`."""
    var engine = Engine.build(settings^, at(0)).with_curve_settings(curve^)
    for name in names:
        host_up(engine, host(name), shape(), at(0))
    return engine^


def naming(named: List[String]) raises -> CurveSettings:
    """The curve settings that name the hosts `named`."""
    var hosts = List[HostId]()
    for name in named:
        hosts.append(host(name))
    var settings = CurveSettings()
    settings.hosts = CurveHosts(set_of(hosts^))
    return settings^


def booking(cpu_millis: UInt64, memory_bytes: UInt64) -> Booked:
    """What a job of `cpu_millis` and `memory_bytes` books."""
    return booked(cpu_millis, memory_bytes)


def spec_of_class(class_: String, cpu_millis: UInt64, memory_bytes: UInt64) raises -> JobSpec:
    """The spec of a job of `class_` that names `cpu_millis` and `memory_bytes`."""
    return of_class(class_, needs(cpu_millis, memory_bytes))


def busy_until(until: Int, level: UInt16, length: Int) -> List[UInt16]:
    """A series of `length` seconds at `level` sixteenths of a core until second `until`, then at `IDLE`."""
    var points = List[UInt16]()
    for _ in range(length // GRANULARITY):
        points.append(IDLE)
    for i in range(until // GRANULARITY):
        points[i] = level
    return points^


def teach_bursts(mut engine: Engine, mut tables: Tables) raises:
    """Teaches the engine's history the classes `early` and `late` (24 runs each): each idles at a quarter core and bursts to 22 cores from its 20th second (`early`) or 60th (`late`) for 4 s."""
    teach(engine.sizes, tables, "early", 24, burst_at(20, 352, 140))
    teach(engine.sizes, tables, "late", 24, burst_at(60, 352, 140))


def _bits_of(name: String) -> List[UInt8]:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(0)
    var text = name.as_bytes()
    for i in range(min(len(text), 16)):
        bits[i] = text[i]
    return bits^


def live(
    mut engine: Engine,
    on: String,
    name: String,
    flat: UInt64,
    class_: Optional[JobRecord],
    age_ms: Optional[UInt64],
) raises:
    """The live allocation `name` of `flat` millicores on `on`, as the pass holds it: of the class of `class_` (none: its record is not read) and `age_ms` old at `NOW_MS` (none: not started)."""
    var job = JobId.parse(name)
    var where_ = host(on)
    take_job(engine, job, where_, Booked.shape(flat, 64 * MIB, 0, 0, 0), List[UInt16](), False)
    var keys = Optional[MeanKeys]()
    if class_:
        keys = Optional[MeanKeys](mean_keys_of(class_.value()))
    var started = Optional[UInt64]()
    if age_ms:
        started = Optional[UInt64](NOW_MS - age_ms.value())
    var held = LiveJob(
        AllocationId.from_bits(_bits_of(name)),
        where_.copy(),
        flat,
        64 * MIB,
        keys^,
        Optional[Key](),
        Optional[MeanKeys](),
        started,
        Optional[Ended](),
    )
    engine.book.live.insert(job^, held^)


def no_class() -> Optional[JobRecord]:
    """No class: the record of the job is not read."""
    return Optional[JobRecord]()


def of(job: JobRecord) -> Optional[JobRecord]:
    """The class of `job`."""
    return Optional[JobRecord](job.copy())


def aged(age_ms: UInt64) -> Optional[UInt64]:
    """An age of `age_ms`."""
    return Optional[UInt64](age_ms)


def unstarted() -> Optional[UInt64]:
    """A job that has not started."""
    return Optional[UInt64]()


def port_held(mut engine: Engine, on: String, port: UInt16) raises:
    """A job on `on` that books nothing and holds host port `port`, so a job that declares the port has no room on `on` while it runs."""
    var job = JobId.parse("port-" + String(port) + "-" + on)
    var ports = List[UInt16]()
    ports.append(port)
    take_job(engine, job, host(on), Booked.shape(0, 0, 0, 0, 0), ports^, False)


def declaring(var spec: JobSpec, port: UInt16) -> JobSpec:
    """`spec`, declaring host port `port` (the open network a host port is forwarded on)."""
    spec.network = NetworkPolicy.Open
    spec.ports = List[DeclaredPort]()
    spec.ports.append(DeclaredPort(host=port, container=port))
    return spec^


def forwarding(port: UInt16, capacity: Optional[Capacity]) -> OpenHost:
    """A host as the walk offers it with `capacity`, whose ceiling forwards host port `port` on the open network, so a job of `declaring` that port may run there."""
    var offer = OpenHost()
    var ceiling = NetworkCeiling()
    ceiling.level = JobNetwork.Open
    var range_ = PortRange.new(port, port)
    if range_:
        ceiling.ports.append(range_.value())
    offer.ceiling = ceiling^
    offer.capacity = capacity.copy()
    return offer^


def reading(seq: UInt64, used: UInt64) -> NodeLoad:
    """A reading numbered `seq` of a host that has used `used` millicore-windows since its agent started (the difference of two readings is the cores busy over their window, in millicores)."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = used * 5_000
    load.memory_working_set_bytes = GIB
    return load^


def plain_open(names: List[String]) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts `names`, each open with no capacity."""
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        open.insert(host(name), OpenHost())
    return open^


struct Walk(Movable):
    """What a walk decided: where each job was placed, and the jobs that were not."""

    var placed: OrderedMap[JobId, HostId]
    """The host each placed job went to."""
    var waiting: List[Waiting]
    """The jobs placed nowhere, each with whether a host could run it."""

    def __init__(out self, var placed: OrderedMap[JobId, HostId], var waiting: List[Waiting]):
        """The walk that placed `placed` and left `waiting`."""
        self.placed = placed^
        self.waiting = waiting^

    def on(self, job: String) raises -> Optional[HostId]:
        """The host the job named `job` was placed on."""
        return self.placed.get(JobId.parse(job))

    def placed_text(self) -> List[String]:
        """Each placement as `job@host`, in the order of the jobs' ids."""
        var out = List[String]()
        for i in range(len(self.placed)):
            out.append(String(self.placed.key_at(i).as_str()) + "@" + String(self.placed.value_ref(i).as_str()))
        return out^

    def waiting_text(self) -> List[String]:
        """Each waiting job as `job:capable`, in the order the walk left them."""
        var out = List[String]()
        for w in self.waiting:
            out.append(String(w.job.as_str()) + (":true" if w.capable else ":false"))
        return out^


def walk(mut engine: Engine, queued: List[JobRecord], names: List[String], now_ms: UInt64) raises -> Walk:
    """Walks `queued` over the hosts `names`, all open and each heard from at `now_ms` first: where each job was placed and the jobs that were not, with whether a host could run them."""
    for name in names:
        heard(engine, host(name), Optional[NodeLoad](), at(now_ms))
    var open = plain_open(names)
    var walked = walk_jobs(engine, queued, open, at(now_ms))
    var placed = OrderedMap[JobId, HostId]()
    for decided in walked[0]:
        placed.insert(decided.job.copy(), decided.host.copy())
    return Walk(placed^, walked[1].copy())


def jobs_of(job: JobRecord) -> List[JobRecord]:
    """The queue of `job` alone."""
    var out = List[JobRecord]()
    out.append(job.copy())
    return out^


def no_jobs() -> List[JobRecord]:
    """No queued job."""
    return List[JobRecord]()


@fieldwise_init
struct Said(Copyable, Equatable, Movable, Writable):
    """The figures of a refusal: the job refused, what the host counted, what the job added and the limit, with the offset and the correction the refusal names (0 and 0 when it names none)."""

    var job: String
    """The job refused."""
    var counted: UInt64
    """What the host counted."""
    var new: UInt64
    """What the job added."""
    var limit: UInt64
    """The limit."""
    var offset_ms: UInt64
    """Where the host's sum is largest over the first point that does not fit."""
    var correction: Int128
    """What the readings add to the sum there."""

    def __eq__(self, other: Self) -> Bool:
        return (
            self.job == other.job
            and self.counted == other.counted
            and self.new == other.new
            and self.limit == other.limit
            and self.offset_ms == other.offset_ms
            and self.correction == other.correction
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the figures."""
        writer.write(
            self.job, " counted=", self.counted, " new=", self.new, " limit=", self.limit,
            " offset_ms=", self.offset_ms, " correction=", self.correction,
        )


def said_of(mut engine: Engine, on: String, kind: RefusalKind) raises -> Optional[Said]:
    """The latest refusal of `kind` the walk booked for `on`: its figures, with the terms it names (0 and 0 when it names none)."""
    var refused = take_refused(engine)
    var found = refused.latest(host(on), kind)
    if not found:
        return Optional[Said]()
    var latest = found.take()
    var offset = UInt64(0)
    var correction = Int128(0)
    if latest.refusal.terms:
        offset = latest.refusal.terms.value().offset_ms
        correction = latest.refusal.terms.value().correction
    return Optional[Said](
        Said(
            String(latest.job.as_str()),
            latest.refusal.counted,
            latest.refusal.new,
            latest.refusal.limit,
            offset,
            correction,
        )
    )


def said(mut engine: Engine, on: String) raises -> Optional[Said]:
    """The latest `cpu-curve` refusal of `on` since the last call, with the terms it names (none when it names none)."""
    var refused = take_refused(engine)
    var found = refused.latest(host(on), RefusalKind.CpuCurve)
    if not found:
        return Optional[Said]()
    var latest = found.take()
    if not latest.refusal.terms:
        return Optional[Said]()
    var terms = latest.refusal.terms.value()
    return Optional[Said](
        Said(
            String(latest.job.as_str()),
            latest.refusal.counted,
            latest.refusal.new,
            latest.refusal.limit,
            terms.offset_ms,
            terms.correction,
        )
    )


def assert_said(got: Optional[Said], expected: Optional[Said], label: String = "") raises:
    """Asserts that `got` is `expected`: both none, or the same figures."""
    assert_equal(Bool(got), Bool(expected), label + " (a refusal or none)")
    if got:
        assert_true(got.value() == expected.value(), label + ": " + String(got.value()) + " against " + String(expected.value()))


def bursts(mut tables: Tables, var settings: Settings, var curve: CurveSettings, names: List[String]) raises -> Engine:
    """Each host of `names`, with three running jobs of 20 000 m with no class (60 000 m) and a job of `early` a second old; `early` and `late` taught. A job of either, flat, is 1000 m."""
    var engine = engine_in(settings^, curve^, names)
    teach_bursts(engine, tables)
    var early = queued_of(tables, "model", "early")
    for name in names:
        for n in range(3):
            live(engine, name, name + "-fill-" + String(n), 20_000, no_class(), aged(60_000))
        live(engine, name, name + "-running", 1_000, of(early), aged(1_000))
    return engine^


def steady(mut engine: Engine, mut tables: Tables) raises -> JobRecord:
    """A class `steady` that uses 4 cores for its first 100 s and a quarter core after, over runs of 140 s: 3000 m flat, and a quarter core booked once a job is 100 s old."""
    teach(engine.sizes, tables, "steady", 24, busy_until(100, 64, 140))
    return queued_of(tables, "model-steady", "steady")


def old_steady(mut engine: Engine, names: List[String], model: JobRecord) raises:
    """Thirty-two jobs of `steady` of 3000 m each, 110 s old, on `names`."""
    for name in names:
        for n in range(32):
            var number = String(n)
            if n < 10:
                var joined = "0" + number
                number = joined^
            live(engine, name, name + "-old-" + number, 3_000, of(model), aged(110_000))


def leased(mut engine: Engine, on: String, name: String, flat: UInt64) raises:
    """The lease `name` of `flat` millicores on `on` that no live job accounts for: what the scheduler books beyond the jobs."""
    live(engine, on, name, flat, no_class(), aged(60_000))
    _ = engine.book.live.remove(JobId.parse(name))


def capture(mut engine: Engine) -> PlaceLog:
    """Makes the engine's log one that keeps its INFO and WARN lines with their targets, and answers it."""
    var log = PlaceLog.capturing_targets()
    engine.sizes.log = log.copy()
    return log^


def teach_shaped(
    mut sizes: JobSizes, mut tables: Tables, class_: String, runs: Int, cpu: List[UInt16], memory: UInt32
) raises:
    """Teaches `sizes` `runs` runs of `class_` that each record both series: the CPU series `cpu`, in sixteenths of a core at `GRANULARITY` seconds a point, and a memory series of `memory` MiB at every second it lasts, so the class has the CPU curve `cpu` and a flat memory curve, both ending where the run does."""
    var secs = len(cpu) * GRANULARITY
    var sixteenths = UInt64(0)
    for point in cpu:
        sixteenths += UInt64(point)
    var used_ns = sixteenths * UInt64(GRANULARITY) * 62_500_000
    for n in range(runs):
        var id = _run_id(class_, n)
        var out = output(UInt64(memory) * MIB, used_ns)
        var cpu_series = CpuSeries.new(UInt32(GRANULARITY), cpu.copy(), UInt64(secs) * 1_000_000, False)
        assert_true(Bool(cpu_series), "a CPU series that is well formed")
        out.cpu_series = cpu_series.take()
        var points = List[UInt32]()
        for _ in range(secs):
            points.append(memory)
        var memory_series = MemorySeries.new(1, points^, UInt64(secs) * 1_000_000, False)
        assert_true(Bool(memory_series), "a memory series that is well formed")
        out.memory_series = memory_series.take()
        _without_peak(out)
        var job = _ran(tables, id, class_, out^, UInt64(secs))
        assert_true(observe(sizes, job, booked(2000, 4 * GIB)), "the run " + id + " was not observed")


def _run_id(class_: String, at: Int) -> String:
    var number = String(at)
    if at < 10:
        var joined = "0" + number
        number = joined^
    return class_ + "-" + number


def _without_peak(mut out: Output):
    # Takes the five-second CPU peak out of what a run reports.
    var usage = out.usage.value().copy()
    usage.cpu_peak = Optional[CpuPeak]()
    out.usage = Optional[ResourceUsage](usage^)


def _ran(mut tables: Tables, id: String, class_: String, var out: Output, secs: UInt64) raises -> JobRecord:
    var end = JobEnd.exited(0, out^)
    return ran_for(tables, id, Optional[String](), of_class(class_, needs(0, 0)), booked(2000, 4 * GIB), end^, secs * 1_000_000_000)


def teach_ends(
    mut sizes: JobSizes, mut tables: Tables, class_: String, runs: Int, secs: Int, cpu_secs: Int, memory_secs: Int
) raises:
    """Teaches `sizes` `runs` runs of `class_` that each last `secs` seconds and record both series at 4 s a point: a core (16 sixteenths) for the first `cpu_secs` seconds and 64 MiB for the first `memory_secs`, nothing after, so the class's CPU curve ends at the first and its memory curve at the second."""
    var points = secs // 4
    var cpu = List[UInt16]()
    var memory = List[UInt32]()
    for i in range(points):
        cpu.append(UInt16(16) if i < cpu_secs // 4 else UInt16(0))
        memory.append(UInt32(64) if i < memory_secs // 4 else UInt32(0))
    var used_ns = UInt64(16) * UInt64(cpu_secs) * 62_500_000
    for n in range(runs):
        var id = _run_id(class_, n)
        var out = output(64 * MIB, used_ns)
        var cpu_series = CpuSeries.new(4, cpu.copy(), UInt64(secs) * 1_000_000, False)
        assert_true(Bool(cpu_series), "a CPU series that is well formed")
        out.cpu_series = cpu_series.take()
        var memory_series = MemorySeries.new(4, memory.copy(), UInt64(secs) * 1_000_000, False)
        assert_true(Bool(memory_series), "a memory series that is well formed")
        out.memory_series = memory_series.take()
        _without_peak(out)
        var job = _ran(tables, id, class_, out^, UInt64(secs))
        assert_true(observe(sizes, job, booked(2000, 4 * GIB)), "the run " + id + " was not observed")


comptime BRIEF_BURST: UInt16 = 640
"""The CPU of the burst of `teach_brief_burst`, in sixteenths of a core: 40 cores."""


def _brief_points(coarse: Bool) -> List[UInt16]:
    # A run of 300 s at 4 s a point (75 points, which makes its class's period 4 s) at idle but for
    # the burst over its points 5 and 6 (20 s to 28 s) when `coarse`; else a run of 200 s at 2 s a
    # point (100 points) at idle but for the burst over its points 11 and 12 (22 s to 26 s).
    var length = 75 if coarse else 100
    var from_ = 5 if coarse else 11
    var points = List[UInt16]()
    for i in range(length):
        points.append(BRIEF_BURST if i >= from_ and i < from_ + 2 else IDLE)
    return points^


def teach_brief_burst(mut sizes: JobSizes, mut tables: Tables, class_: String) raises:
    """Teaches `sizes` the class `class_` of a compile whose CPU bursts briefly to 40 cores and idles at `IDLE` otherwise: first a run at 4 s a point, then seven at 2 s a point. Every run holds 40 cores somewhere in each of the class's 4 s points from 20 s to 28 s."""
    for n in range(8):
        var id = _run_id(class_, n)
        var every = UInt32(4) if n == 0 else UInt32(2)
        var job = series_run(tables, id, class_, _brief_points(n == 0), every)
        assert_true(observe(sizes, job, run_booking()), "the run " + id + " was not observed")


def assert_texts(got: List[String], expected: List[String], label: String = "") raises:
    """Asserts that the lines `got` are the lines `expected`, each as it is."""
    var said = String(" | ").join(got)
    var wanted = String(" | ").join(expected)
    assert_equal(said, wanted, label)


def assert_totals(table: HostTable, offsets: List[UInt64], expected: List[UInt64], label: String = "") raises:
    """Asserts that the total of `table` at each of `offsets` (milliseconds from now) is the figure of `expected`."""
    var found = List[String]()
    for offset in offsets:
        found.append(String(table.total_at(offset)))
    var wanted = List[String]()
    for figure in expected:
        wanted.append(String(figure))
    assert_texts(found, wanted, label)


def ms_list(*values: Int) -> List[UInt64]:
    """The figures given, as a list of `UInt64`."""
    var out = List[UInt64]()
    for value in values:
        out.append(UInt64(value))
    return out^


def peak_of(engine: Engine, on: String) raises -> UInt64:
    """The largest total of the sum of host `on` as the last walk ended, as `/metrics` reads it."""
    var view = curve_view(engine)
    assert_true(Bool(view), "a curve view")
    var found = view.value().host_peaks.get(host(on))
    assert_true(Bool(found), "a peak of host " + on)
    return found.value()


def table_of_host(engine: Engine, on: String) raises -> HostTable:
    """The table the last walk built for host `on`."""
    var found = engine.book.tables.get(host(on))
    assert_true(Bool(found), "a table of host " + on)
    return found.take()


def job_of(tables: Tables, id: String, cpu_millis: UInt64, memory_bytes: UInt64) raises -> JobRecord:
    """A queued job `id` that names `cpu_millis` and `memory_bytes`, of a wall limit of 600 s."""
    return tables.submit_with(id, spec_of(needs(cpu_millis, memory_bytes), 600))


def table_total(engine: Engine, on: String, ahead_ms: UInt64) raises -> UInt64:
    """What the table of host `on` of the last walk totals `ahead_ms` ahead."""
    return table_of_host(engine, on).total_at(ahead_ms)


def sum_of(mut engine: Engine, on: String) raises -> HostTable:
    """The table of host `on` as the walk at `NOW_MS` builds it, after the curves the history holds are read afresh."""
    set_bounds(engine.sizes, bounds_of(engine.capacities()))
    engine.book.curves.clear()
    return table_of(engine, host(on), at(NOW_MS))


def read_host(mut engine: Engine, on: String, used: UInt64) raises:
    """Host `on` read over its newest window (5 s, closing at `NOW_MS`) as `used` busy millicores, after a window with none."""
    heard(engine, host(on), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000))
    heard(engine, host(on), Optional[NodeLoad](reading(2, used)), at(NOW_MS))


def totals(table: HostTable, offsets: List[UInt64]) -> List[String]:
    """The totals of `table` at `offsets` (milliseconds from now), as text."""
    var out = List[String]()
    for offset in offsets:
        out.append(String(table.total_at(offset)))
    return out^


def figures(*values: Int) -> List[String]:
    """The figures given, as text, to compare with `totals`."""
    var out = List[String]()
    for value in values:
        out.append(String(value))
    return out^


def teach_at(
    mut engine: Engine, mut tables: Tables, class_: String, runs: Int, points: List[UInt16], seconds: UInt32
) raises:
    """Teaches `engine` `runs` runs of `class_` whose CPU series is `points` sixteenths of a core at `seconds` seconds a point."""
    for n in range(runs):
        var id = _run_id(class_, n)
        var job = series_run(tables, id, class_, points, seconds)
        assert_true(observe(engine.sizes, job, booking(2000, 4 * GIB)), id)


def named(tables: Tables, id: String, cpu: UInt64) raises -> JobRecord:
    """A named job of `cpu` millicores, which has no class and so no curve."""
    return job_of(tables, id, cpu, MIB)


def one_job_read_at(flat: UInt64, used: UInt64) raises -> Engine:
    """A host `a` of a job that books `flat` millicores, has no class and so is charged that figure for its life, 60 s old (in every reading), read at `used` busy millicores."""
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    live(engine, "a", "held", flat, no_class(), aged(60_000))
    read_host(engine, "a", used)
    return engine^


def refusal(mut engine: Engine, on: String, kind: RefusalKind) raises -> Optional[Said]:
    """The refusal of `kind` the last walk booked for `on`: the job, what the host counted, what the job added and the limit (the terms are not read: 0 and 0)."""
    var refused = take_refused(engine)
    var found = refused.latest(host(on), kind)
    if not found:
        return Optional[Said]()
    var latest = found.take()
    return Optional[Said](
        Said(String(latest.job.as_str()), latest.refusal.counted, latest.refusal.new, latest.refusal.limit, 0, 0)
    )
