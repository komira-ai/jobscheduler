# =============================================================================
# testing_recorder.mojo: what the tests of the recorder and of the predictions a
# walk makes share: an engine over host `a` of 88 cores and 256 GiB in a curve
# mode, walks over it at the farm times the test sets, readings heard from it,
# the live jobs the pass holds, and what its records hold.
#
# The port of the helpers of crates/js-sched-placer/src/recorder_tests.rs,
# recorder_cpu_tests.rs, predict_tests.rs and of those of curve_room_tests.rs
# (`engine_in`, `live`, `reading`, `walk`, `teach_bursts`) that they use. Every
# clock is the test's: milliseconds passed by hand.
#
# Differences from Rust:
#
#   - The helpers of curve_room_tests.rs are `cpu_engine`, `cpu_live`,
#     `cpu_reading`, `cpu_walk` and `teach_bursts`; the recorder's `engine_in`
#     is `engine_in` here.
#   - `Errors` figures read back are copied; `HostErrors` has no equality, so
#     `same_errors` compares each of its sixteen figures.
#   - `keeper` and `found` take the class by value as an `Optional`.
# =============================================================================

from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, JobId, JobRecord
from js_sizing import JobCurve, Key
from js_types import HostId, Prediction, Shape
from js_types.sched import FarmTime
from js_types.sched.usage import NodeLoad

from .curve_room_book import Ended, LiveJob
from .curves import (
    CurveHosts,
    CurveSettings,
    Errors,
    HostErrors,
    MemoryCurveHosts,
    RecordDefinition,
    RecordResource,
    record_offsets_ms,
)
from js_sched.ordered import OrderedMap

from .engine import Engine, Settings
from .engine_hosts import curve_view, heard, host_up
from .engine_jobs import take_job
from .engine_walk import walk_jobs
from .room import OpenHost, Room
from .sizes_base import bounds_of, key_of
from .sizes_class import Curves
from .sizes_kind import KindCurves
from .sizes_mean_on import set_bounds
from .sizes_profile_ahead import CurveCache, Resource, prediction_slots
from .sizes_profile_ahead_on import ahead_of
from .sizes_mean import MeanKeys, mean_keys_of
from .sizes_observe_on import observe
from .testing import Tables, at, host
from .testing_curves import burst_at, memory_run_at, queued_of, queued_spec, run_booking, teach
from .testing_sizes import needs, of_class
from .testing_engine import capped_shape, hosts

comptime NOW_MS: UInt64 = 5_000_000
"""The farm time of the first walk, in milliseconds."""
comptime MIB: UInt64 = 1 << 20
"""One mebibyte."""
comptime GIB: UInt64 = 1 << 30
"""One gibibyte."""
comptime READ: UInt64 = 5_000_000_000
"""The memory a reading shows in most tests, in bytes (a figure whose fade is exact)."""
comptime LIMIT: UInt64 = 88_000
"""The cores a host of the tests has, the limit of a curve host: 88 000 m."""


def shape() raises -> Shape:
    """A host of 88 cores and 256 GiB."""
    return capped_shape(88_000, 256 * GIB)


def settings_of(curves: Curves) -> Settings:
    """The settings of mode `curves`."""
    var settings = Settings()
    settings.curves = curves
    return settings^


def engine_in(curves: Curves) raises -> Engine:
    """An engine in mode `curves` over host `a` of 88 cores and 256 GiB."""
    var engine = Engine.build(settings_of(curves), at(0)).with_curve_settings(CurveSettings())
    host_up(engine, host("a"), shape(), at(0))
    return engine^


def judged_engine(curves: Curves) raises -> Engine:
    """An engine in mode `curves` over host `a` of 88 cores and 256 GiB whose memory is named for the curve books, so that under `Curves.On` the walks judge it."""
    var curve = CurveSettings()
    var named = List[HostId]()
    named.append(host("a"))
    curve.memory_hosts = MemoryCurveHosts(named^)
    var engine = Engine.build(settings_of(curves), at(0)).with_curve_settings(curve^)
    host_up(engine, host("a"), shape(), at(0))
    return engine^


def cpu_engine(var settings: Settings, var curve: CurveSettings, names: List[String]) raises -> Engine:
    """An engine in the mode of `settings` that books by curve as `curve` says, over the hosts `names`."""
    var engine = Engine.build(settings^, at(0)).with_curve_settings(curve^)
    for name in names:
        host_up(engine, host(name), shape(), at(0))
    return engine^


def names_of(*names: String) -> List[String]:
    """The names given, as a list."""
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def capped_open() -> OpenHost:
    """Host `a` as a walk offers it, held to 20 GiB of memory."""
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(cpu_millis=88_000, memory_bytes=20 * GIB, disk_bytes=0, accelerators=0, open_files=None)
    )
    return offer^


def open_a() raises -> OrderedMap[HostId, OpenHost]:
    """Host `a` as the walks offer it, held to 20 GiB of memory."""
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), capped_open())
    return open^


def walk(mut engine: Engine, queued: List[JobRecord], now_ms: UInt64) raises -> OrderedMap[JobId, HostId]:
    """Walks `queued` over `a` at `now_ms`: where each job was placed."""
    var open = open_a()
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    heard(engine, host("a"), Optional[NodeLoad](), at(now_ms))
    var walked = walk_jobs(engine, queued, open, at(now_ms))
    var placed = OrderedMap[JobId, HostId]()
    for decided in walked[0]:
        placed.insert(decided.job.copy(), decided.host.copy())
    return placed^


def no_jobs() -> List[JobRecord]:
    """No queued job."""
    return List[JobRecord]()


def one_job(var job: JobRecord) -> List[JobRecord]:
    """The queued jobs `job` alone."""
    var out = List[JobRecord]()
    out.append(job^)
    return out^


def hear(mut engine: Engine, used: UInt64, at_ms: UInt64) raises:
    """Host `a` is heard at `at_ms` with a reading that shows `used` bytes in use (the readings of the tests are as many seconds apart as their time says)."""
    var reading = NodeLoad.default()
    reading.seq = at_ms
    reading.mono_usec = at_ms * 1_000
    reading.memory_working_set_bytes = used
    heard(engine, host("a"), Optional[NodeLoad](reading^), at(at_ms))


def recorded(engine: Engine) raises -> HostErrors:
    """What the records of host `a` hold, none when it has none."""
    var view = curve_view(engine).value().copy()
    var found = view.predictions.get(host("a"))
    if found:
        return found.take()
    return HostErrors()


def same_errors(a: HostErrors, b: HostErrors) -> Bool:
    """Whether `a` and `b` hold the same figures for each resource, offset and definition."""
    for resource in RecordResource.all():
        for offset in range(len(record_offsets_ms())):
            for definition in RecordDefinition.all():
                if a.of(resource, offset, definition) != b.of(resource, offset, definition):
                    return False
    return True


def is_untouched(errors: HostErrors) -> Bool:
    """Whether `errors` holds no pair anywhere."""
    return same_errors(errors, HostErrors())


def pairs_of(errors: HostErrors, resource: RecordResource, offset: Int) -> Tuple[Errors, Errors]:
    """The pairs of `resource` at the offset numbered `offset` as `(ended0, survivor)`."""
    return (
        errors.of(resource, offset, RecordDefinition.Ended0),
        errors.of(resource, offset, RecordDefinition.Survivor),
    )


def met(reads: List[UInt64], predicted: UInt64) -> Errors:
    """The figures `reads` make against `predicted`, as both definitions keep them when the two predicted the same: one pair for each read, in order."""
    var errors = Errors()
    for read in reads:
        errors.add(read, predicted)
    return errors


def met_one(seen: UInt64, predicted: UInt64) -> Errors:
    """The figures of the one reading `seen` against `predicted`."""
    var errors = Errors()
    errors.add(seen, predicted)
    return errors


def keeper(mut engine: Engine) raises:
    """A job `keeper` on `a` that books nothing of memory, has no class, and started 60 s before `NOW_MS`, before any reading of the tests: it holds 0 bytes, and it ran in every reading, so a reading counts in full as the host's use beyond the jobs, as the reading of a host with a job running does."""
    var job = JobId.parse("keeper")
    var on = host("a")
    take_job(engine, job, on, Booked.shape(1_000, 0, 0, 0, 0), List[UInt16](), False)
    var held = LiveJob(
        AllocationId.from_bits(_bits(8)),
        on.copy(),
        1_000,
        0,
        Optional[MeanKeys](),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](NOW_MS - 60_000),
        Optional[Ended](),
    )
    engine.book.live.insert(job^, held^)


def _bits(fill: UInt8) -> List[UInt8]:
    """Sixteen bytes of `fill`."""
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(fill)
    return bits^


def found(mut engine: Engine, name: String, class_: Optional[JobRecord], age_ms: UInt64) raises:
    """A job `name` of `class_` that another server placed on `a`, `age_ms` old at `NOW_MS`, booked 1 GiB: the engine finds it among the host's jobs without having placed it."""
    var job = JobId.parse(name)
    var on = host("a")
    take_job(engine, job, on, Booked.shape(1_000, GIB, 0, 0, 0), List[UInt16](), False)
    var key = Optional[Key]()
    var keys = Optional[MeanKeys]()
    if class_:
        key = Optional[Key](key_of(class_.value()))
        keys = Optional[MeanKeys](mean_keys_of(class_.value()))
    var held = LiveJob(
        AllocationId.from_bits(_bits(7)),
        on.copy(),
        1_000,
        GIB,
        Optional[MeanKeys](),
        key^,
        keys^,
        Optional[UInt64](NOW_MS - age_ms),
        Optional[Ended](),
    )
    engine.book.live.insert(job^, held^)


def teach_one(
    mut engine: Engine, id: String, class_: String, every: UInt32, points: List[UInt32], end_ms: UInt64
) raises:
    """Teaches `class_` a run `id` of `points` MiB, `every` seconds a point, ending at `end_ms` on the clock of the history (the run is made in a store of its own, so that its end is exactly `end_ms`)."""
    var secs = UInt64(len(points)) * UInt64(every)
    var own = Tables()
    own.set_ms(end_ms - secs * 1_000)
    var job = memory_run_at(own, id, class_, every, points)
    assert_observed(engine, job, id)


def assert_observed(mut engine: Engine, job: JobRecord, id: String) raises:
    """Fails unless the history of `engine` takes the run `job` in."""
    if not observe(engine.sizes, job, run_booking()):
        raise Error("the run " + id + " was not observed")


def teach_steady(mut engine: Engine, mut tables: Tables) raises:
    """Teaches `engine` the class `steady` as a class that passes its four checks: 24 runs of a burst of 64 sixteenths for the first 100 s."""
    teach(engine.sizes, tables, "steady", 24, busy_until(100, 64, 140))


def busy_until(busy_secs: Int, burst: UInt16, secs: Int) -> List[UInt16]:
    """A series of `secs` seconds (a point every two seconds) at `burst` sixteenths of a core for the first `busy_secs` seconds and at the idle figure after."""
    var points = List[UInt16]()
    for i in range(secs // 2):
        if i * 2 < busy_secs:
            points.append(burst)
        else:
            points.append(UInt16(4))
    return points^


def teach_bursts(mut engine: Engine, mut tables: Tables) raises:
    """Teaches the engine's history the classes `early` and `late` (24 runs each): each idles at a quarter core and bursts to 22 cores from its 20th second (`early`) or 60th (`late`) for 4 s."""
    teach(engine.sizes, tables, "early", 24, burst_at(20, 352, 140))
    teach(engine.sizes, tables, "late", 24, burst_at(60, 352, 140))


def cpu_reading(seq: UInt64, used: UInt64) -> NodeLoad:
    """A reading numbered `seq` of a host that has used `used` millicore-windows since its agent started (the difference of two readings is the cores busy over their window, in millicores)."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.cpu_usage_usec = used * 5_000
    load.memory_working_set_bytes = GIB
    return load^


def cpu_live(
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
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(0)
    var text = name.as_bytes()
    for i in range(min(len(text), 16)):
        bits[i] = text[i]
    var keys = Optional[MeanKeys]()
    if class_:
        keys = Optional[MeanKeys](mean_keys_of(class_.value()))
    var started = Optional[UInt64]()
    if age_ms:
        started = Optional[UInt64](NOW_MS - age_ms.value())
    var held = LiveJob(
        AllocationId.from_bits(bits),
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


def cpu_walk(
    mut engine: Engine, queued: List[JobRecord], names: List[String], now_ms: UInt64
) raises -> OrderedMap[JobId, HostId]:
    """Walks `queued` over the hosts `names`, all open and each heard from at `now_ms` first: where each job was placed."""
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        heard(engine, host(name), Optional[NodeLoad](), at(now_ms))
        open.insert(host(name), OpenHost())
    var walked = walk_jobs(engine, queued, open, at(now_ms))
    var placed = OrderedMap[JobId, HostId]()
    for decided in walked[0]:
        placed.insert(decided.job.copy(), decided.host.copy())
    return placed^


def predict_engine(curves: Curves, named: List[String], kinds: KindCurves) raises -> Engine:
    """An engine in mode `curves` over host `a`, booking by curve on the hosts `named` names (every host when it names none), in the kind mode `kinds`."""
    var curve = CurveSettings()
    curve.hosts = CurveHosts(hosts(named))
    curve.kinds = kinds
    var engine = Engine.build(settings_of(curves), at(0)).with_curve_settings(curve^)
    host_up(engine, host("a"), shape(), at(0))
    return engine^


comptime ROOM: UInt64 = 20 * GIB
"""The memory the room holds host `a` to when it holds it to one."""


def predict_open(held: Bool) raises -> OrderedMap[HostId, OpenHost]:
    """Host `a` as the walks offer it, held to `ROOM` of memory when `held` says so, else to no capacity."""
    var offer = OpenHost()
    if held:
        offer.capacity = Optional[Capacity](
            Capacity(cpu_millis=88_000, memory_bytes=ROOM, disk_bytes=0, accelerators=0, open_files=None)
        )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer^)
    return open^


def predict_live(mut engine: Engine, name: String, flat_millis: UInt64, memory_bytes: UInt64) raises:
    """A live job `name` on `a` that books `flat_millis` and `memory_bytes` flat, as the engine holds it after a pass read it."""
    var held = LiveJob(
        AllocationId.from_bits(_bits(7)),
        host("a"),
        flat_millis,
        memory_bytes,
        Optional[MeanKeys](),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](NOW_MS - 10_000),
        Optional[Ended](),
    )
    engine.book.live.insert(JobId.parse(name), held^)


@fieldwise_init
struct Decision(Copyable, Movable):
    """What a walk decided for a job: what it books (millicores, bytes) and its prediction."""

    var cpu_millis: UInt64
    """What it books of CPU."""
    var memory_bytes: UInt64
    """What it books of memory."""
    var prediction: Optional[Prediction]
    """What the walk predicted of it."""


def memory_load(seq: UInt64, used: UInt64) -> NodeLoad:
    """A reading of `a` numbered `seq` that shows `used` bytes of memory in use."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.memory_working_set_bytes = used
    return load^


def walk_read(
    mut engine: Engine, queued: List[JobRecord], held: Bool, age_ms: Optional[UInt64], used: UInt64
) raises -> OrderedMap[JobId, Decision]:
    """Walks `queued` over `a` at `NOW_MS`, its room holding it to a memory capacity when `held`: what each placed job books and was predicted, by job. `a`'s last reading is heard `age_ms` before the walk, showing `used` bytes in use, when `age_ms` is given."""
    var open = predict_open(held)
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    if age_ms:
        heard(engine, host("a"), Optional[NodeLoad](memory_load(1, used)), at(NOW_MS - age_ms.value()))
    heard(engine, host("a"), Optional[NodeLoad](), at(NOW_MS))
    var walked = walk_jobs(engine, queued, open, at(NOW_MS))
    var out = OrderedMap[JobId, Decision]()
    for decided in walked[0]:
        out.insert(
            decided.job.copy(),
            Decision(decided.booked.cpu_millis, decided.booked.memory_bytes, decided.placement.prediction.copy()),
        )
    return out^


def walk_flat(mut engine: Engine, queued: List[JobRecord], held: Bool) raises -> OrderedMap[JobId, Decision]:
    """`walk_read` with no reading of `a`."""
    return walk_read(engine, queued, held, Optional[UInt64](), 0)


def predicted(decided: OrderedMap[JobId, Decision], job: String) raises -> Prediction:
    """The prediction the walk made of `job`."""
    return decided.get(JobId.parse(job)).value().prediction.value().copy()


def named_of(mut tables: Tables, id: String, class_: String, cpu_millis: UInt64, memory_bytes: UInt64) raises -> JobRecord:
    """The queued job `id` of `class_` that names `cpu_millis` and `memory_bytes`."""
    return queued_spec(tables, id, of_class(class_, needs(cpu_millis, memory_bytes)))


def ahead(mut engine: Engine, job: JobRecord, age_ms: UInt64) raises -> Tuple[Optional[JobCurve], Bool, UInt64]:
    """What `engine`'s history says of the CPU of `job`'s class for a job of age `age_ms`: the curve it reads there (none for a class with none or a job past its runs), whether the class has a run and the flat figure it charges a job it has no curve for."""
    set_bounds(engine.sizes, bounds_of(engine.capacities()))
    var cache = CurveCache()
    var found = ahead_of(engine.sizes, mean_keys_of(job), Resource.Cpu, age_ms, at(NOW_MS), cache).value().copy()
    return (found.curve.copy(), found.has_run, found.flat)


def curve_slots(mut engine: Engine, job: JobRecord) raises -> List[UInt64]:
    """The slots of a stored prediction of the CPU curve `engine` reads for a new job of `job`'s class: its largest figure in each of 64 windows of 2 s and in the rest of its life."""
    var found = ahead(engine, job, 0)
    var curve = found[0].take()
    return prediction_slots(curve).value().as_slice()


def held_for(figure: UInt64, windows: Int) -> List[UInt64]:
    """The 65 slots of a table of `figure` for the first `windows` windows of 2 s and 0 after."""
    var slots = List[UInt64]()
    for i in range(65):
        if i < windows:
            slots.append(figure)
        else:
            slots.append(0)
    return slots^


def same_slots(got: List[UInt64], want: List[UInt64]) -> Bool:
    """Whether `got` and `want` hold the same figures."""
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True
