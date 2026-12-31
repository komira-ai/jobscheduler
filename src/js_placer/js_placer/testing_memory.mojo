# =============================================================================
# testing_memory.mojo: what the memory tests of the engine share: an engine over
# capped hosts taught four classes, the walks over open hosts at a farm time the
# test sets, and the reads of a host's memory charge and of the refusals a walk
# booked.
#
# The port of the helpers of crates/js-sched-placer/src/memory_room_tests.rs
# (`naming`, `teach`, `world`, `flat_of`, `memory_of`, `open_of`, `hear`,
# `running`, `take_action`, `walk`, `placed_on`, `charge`, `memory_refusal`,
# `memory_refusal_at`, `totals`, `without_readings`, `Scene`) that the other
# memory tests call.
#
# Differences from Rust:
#
#   - A tuple argument is separate arguments, in order.
#   - `Scene` and `World` are structs that own the engine and the tables; the
#     queued jobs a scene makes are `Scene.queue(id, class)`.
#   - A walk's placements are `List[Decided]`; `placed_on` says each as
#     `job@host`.
#   - A refusal and where it was found are one `MemoryRefusal`.
#   - A list of bytes is a `List[UInt64]`; `joined` and `held_mib` make the
#     series of the classes (`vec![..; n]` and `.concat()`).
# =============================================================================

from std.testing import assert_true

from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, JobId, JobRecord
from js_sizing import GIB, Key
from js_sched import RefusalKind
from js_sched.ordered import OrderedMap, set_of
from js_sched.scheduler.recover import take_in
from js_sched.scheduler.view import next_operation
from js_types import HostId, Shape
from js_types.sched import LeaseId, LeaseKind, WorkKey
from js_types.sched import Resources as SchedResources
from js_types.sched.usage import NodeLoad

from .curve_room_book import Ended, LiveJob
from .curves import CurveSettings, MemoryCurveHosts
from .engine import Engine, Placed, Settings
from .engine_hosts import heard, host_up, recovered_as
from .engine_jobs import take_job
from .engine_predict import take_refused
from .engine_walk import walk_jobs
from .memory_charge import HostCharge
from .room import OpenHost, Room
from .sizes_base import key_of
from .sizes_class import Curves
from .sizes_mean import MeanKeys, mean_keys_of
from .testing import Tables, at, host
from .testing_curves import queued_of, teach_memory
from .testing_engine import capped_shape
from .walker import Decided

comptime NOW_MS: UInt64 = 5_000_000
"""The farm time of the walks, in milliseconds."""
comptime ROOM: UInt64 = 20 * GIB
"""The memory the room holds host `a` to."""
comptime BIG: UInt64 = 256 * GIB
"""The memory the scheduler's hosts have unless a test says less."""


def shape(memory_bytes: UInt64) raises -> Shape:
    """A host of 88 cores and `memory_bytes`, whose agent reports it as the cap of its jobs."""
    return capped_shape(88_000, memory_bytes)


def names_of(*names: String) -> List[String]:
    """The host names `names` as a list."""
    var out = List[String]()
    for name in names:
        out.append(String(name))
    return out^


def naming(hosts: List[String]) raises -> CurveSettings:
    """The settings that name `hosts` for memory and leave the rest as they are by default."""
    var named = List[HostId]()
    for name in hosts:
        named.append(host(name))
    var settings = CurveSettings()
    settings.memory_hosts = MemoryCurveHosts(set_of(named))
    return settings^


def held_mib(secs: Int, mib: UInt32) -> List[UInt32]:
    """`secs` one-second points of `mib`."""
    var out = List[UInt32]()
    for _ in range(secs):
        out.append(mib)
    return out^


def joined(a: List[UInt32], b: List[UInt32]) -> List[UInt32]:
    """`a` followed by `b`."""
    var out = a.copy()
    for point in b:
        out.append(point)
    return out^


def teach(mut engine: Engine, mut tables: Tables) raises:
    """Teaches the engine's history the four classes, 24 runs each: `compile` holds 10 GiB for 20 s and 1 GiB for 40, `link` 1 GiB for 40 s and 10 GiB for 20, `spike` 1 GiB for 20 s, 10 GiB for 10 and 1 GiB for 70, `short` 2 GiB for 20 s."""
    var compile = joined(held_mib(20, 10_240), held_mib(40, 1_024))
    var link = joined(held_mib(40, 1_024), held_mib(20, 10_240))
    var spike = joined(joined(held_mib(20, 1_024), held_mib(10, 10_240)), held_mib(70, 1_024))
    teach_memory(engine.sizes, tables, "compile", 24, compile)
    teach_memory(engine.sizes, tables, "link", 24, link)
    teach_memory(engine.sizes, tables, "spike", 24, spike)
    teach_memory(engine.sizes, tables, "short", 24, held_mib(20, 2_048))


struct World(Movable):
    """An engine and the tables its history was taught from."""

    var engine: Engine
    """The engine."""
    var tables: Tables
    """The tables the queued jobs and the classes' runs are recorded in."""

    def __init__(out self, var engine: Engine, var tables: Tables):
        """The world of `engine` and `tables`."""
        self.engine = engine^
        self.tables = tables^

    def split(deinit self, mut tables: Tables) -> Engine:
        """The engine of the world, its tables moved into `tables`: a caller cannot move the two fields out of a world one by one."""
        tables = self.tables^
        return self.engine^


def world(curves: Curves, var curve: CurveSettings, names: List[String], memory_bytes: UInt64) raises -> World:
    """An engine in mode `curves` with `curve`, over the hosts `names` of `memory_bytes` each, taught the four classes."""
    var settings = Settings()
    settings.curves = curves
    var engine = Engine.build(settings^, at(0)).with_curve_settings(curve^)
    for name in names:
        host_up(engine, host(name), shape(memory_bytes), at(0))
    var tables = Tables()
    teach(engine, tables)
    return World(engine^, tables^)


def memory_of(booked: Booked) -> UInt64:
    """The memory `booked` books."""
    return booked.memory_bytes


def _capacity_of(memory_bytes: UInt64) -> Capacity:
    return Capacity(
        cpu_millis=88_000,
        memory_bytes=memory_bytes,
        disk_bytes=0,
        accelerators=0,
        open_files=Optional[UInt64](),
    )


def open_of(offers: List[Tuple[String, Optional[UInt64]]]) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts of `offers`, each held to the memory it names (none: to no capacity at all)."""
    var out = OrderedMap[HostId, OpenHost]()
    for offer in offers:
        var open = OpenHost()
        if offer[1]:
            open.capacity = Optional[Capacity](_capacity_of(offer[1].value()))
        out.insert(host(offer[0]), open^)
    return out^


def offer_a(memory: Optional[UInt64]) -> List[Tuple[String, Optional[UInt64]]]:
    """The offer of host `a` alone, held to `memory`."""
    var out = List[Tuple[String, Optional[UInt64]]]()
    out.append(Tuple[String, Optional[UInt64]](String("a"), memory))
    return out^


def offer_ab(a: Optional[UInt64], b: Optional[UInt64]) -> List[Tuple[String, Optional[UInt64]]]:
    """The offer of hosts `a` and `b`, held to `a` and `b`."""
    var out = offer_a(a)
    out.append(Tuple[String, Optional[UInt64]](String("b"), b))
    return out^


def reading(seq: UInt64, used: UInt64) -> NodeLoad:
    """A reading numbered `seq` that shows `used` bytes of memory in use."""
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.memory_working_set_bytes = used
    return load^


def hear(mut engine: Engine, on: String, seq: UInt64, used: UInt64, at_ms: UInt64) raises:
    """Host `on` is heard at `at_ms` with reading `seq` showing `used`."""
    heard(engine, host(on), Optional[NodeLoad](reading(seq, used)), at(at_ms))


def running(
    mut engine: Engine,
    on: String,
    name: String,
    class_: Optional[JobRecord],
    flat: UInt64,
    age_ms: Optional[UInt64],
    now_ms: UInt64 = NOW_MS,
) raises -> Booked:
    """The job `name` booking `flat` of memory, live on `on` as the pass holds it: of `class_` (none: it named its memory) and `age_ms` old at `now_ms` (`NOW_MS` unless given; none: not started). What it books."""
    var job = JobId.parse(name)
    var where_ = host(on)
    var booked = Booked.shape(1_000, flat, 0, 0, 0)
    take_job(engine, job, where_, booked, List[UInt16](), False)
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(0)
    var text = name.as_bytes()
    for i in range(len(text)):
        bits[i] = text[i]
    var key = Optional[Key]()
    var keys = Optional[MeanKeys]()
    if class_:
        key = Optional[Key](key_of(class_.value()))
        keys = Optional[MeanKeys](mean_keys_of(class_.value()))
    var started = Optional[UInt64]()
    if age_ms:
        started = Optional[UInt64](now_ms - age_ms.value())
    var live = LiveJob(
        AllocationId.from_bits(bits),
        where_.copy(),
        1_000,
        flat,
        Optional[MeanKeys](),
        key^,
        keys^,
        started,
        Optional[Ended](),
    )
    engine.book.live.insert(job^, live^)
    return booked


def take_action(mut engine: Engine, on: String, name: String, memory: UInt64) raises:
    """A lease that is no job on `on`, `memory` of flat memory, as the scheduler holds an action lease it was handed."""
    var placed = Placed(LeaseId.new(0, engine.taken), next_operation(engine.sched))
    engine.taken = engine.taken + 1
    var key = WorkKey.new("action", name)
    var recovered = recovered_as(placed, host(on), key^, LeaseKind.Action, SchedResources.new(1_000, memory), False)
    assert_true(take_in(engine.sched, recovered^), "the action lease was not taken in")


def walk(
    mut engine: Engine,
    queued: List[JobRecord],
    open: OrderedMap[HostId, OpenHost],
    booked: List[Tuple[String, Booked]],
    now_ms: UInt64,
) raises -> List[Decided]:
    """Walks `queued` over `open` at `now_ms`, its room holding `booked` (host and booking of each): where each job was placed and what it books."""
    var room = Room.of(open, List[AllocationRecord]())
    for entry in booked:
        room.add(host(entry[0]), entry[1])
    engine.set_room(room^)
    var walked = walk_jobs(engine, queued, open, at(now_ms))
    return walked[0].copy()


def no_jobs() -> List[JobRecord]:
    """No queued job."""
    return List[JobRecord]()


def one_job(var job: JobRecord) -> List[JobRecord]:
    """The queue of `job` alone."""
    var out = List[JobRecord]()
    out.append(job^)
    return out^


def placed_on(decided: List[Decided]) -> List[String]:
    """Each placement as `job@host`, in the order the walk made them."""
    var out = List[String]()
    for one in decided:
        out.append(String(one.job.as_str()) + "@" + String(one.host.as_str()))
    return out^


def charge(engine: Engine, on: String) raises -> Optional[HostCharge]:
    """The charge of host `on` as the last walk found it."""
    return engine.remaining.charges.get(host(on))


def charged(engine: Engine, on: String) raises -> HostCharge:
    """The charge of host `on` as the last walk found it; raises when it has none."""
    var found = charge(engine, on)
    if not found:
        raise Error("host " + on + " has no charge")
    return found.take()


struct MemoryRefusal(Copyable, Equatable, Movable, Writable):
    """A `memory-curve` refusal as a walk booked it: the job refused, what the host counted, what the job added, the limit, the offset in milliseconds the refusal was found at and the readings' correction in the sum there."""

    var job: String
    """The job refused."""
    var counted: UInt64
    """What the host counted."""
    var new: UInt64
    """What the job added."""
    var limit: UInt64
    """The memory the host can book."""
    var offset_ms: UInt64
    """The offset the refusal was found at."""
    var correction: Int128
    """The readings' correction in the sum there."""

    def __init__(
        out self, var job: String, counted: UInt64, new: UInt64, limit: UInt64, offset_ms: UInt64, correction: Int128
    ):
        """A refusal of `job` with these figures."""
        self.job = job^
        self.counted = counted
        self.new = new
        self.limit = limit
        self.offset_ms = offset_ms
        self.correction = correction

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
        """Writes the refusal's figures."""
        writer.write(
            "MemoryRefusal(", self.job, " counted=", self.counted, " new=", self.new, " limit=", self.limit
        )
        writer.write(" offset_ms=", self.offset_ms, " correction=", String(self.correction), ")")


def memory_refusal_at(mut engine: Engine, on: String) raises -> Optional[MemoryRefusal]:
    """The `memory-curve` refusal the walks since the last call booked for `on`, with the offset in milliseconds it was found at and the readings' correction in the sum there."""
    var refused = take_refused(engine)
    var latest = refused.latest(host(on), RefusalKind.MemoryCurve)
    if not latest:
        return Optional[MemoryRefusal]()
    var figures = latest.value().refusal.copy()
    if not figures.terms:
        return Optional[MemoryRefusal]()
    var terms = figures.terms.value()
    return Optional[MemoryRefusal](
        MemoryRefusal(
            String(latest.value().job.as_str()),
            figures.counted,
            figures.new,
            figures.limit,
            terms.offset_ms,
            terms.correction,
        )
    )


def memory_refusal(mut engine: Engine, on: String) raises -> Optional[MemoryRefusal]:
    """`memory_refusal_at` with the offset and correction left 0: the job, what the host counted, what the job added and the limit."""
    var found = memory_refusal_at(engine, on)
    if not found:
        return found^
    var out = found.take()
    out.offset_ms = 0
    out.correction = 0
    return Optional[MemoryRefusal](out^)


def same_refusal(got: Optional[MemoryRefusal], expected: Optional[MemoryRefusal]) -> Bool:
    """Whether both are none or both hold equal refusals."""
    if Bool(got) != Bool(expected):
        return False
    if not got:
        return True
    return got.value() == expected.value()


def assert_refusal(got: Optional[MemoryRefusal], expected: Optional[MemoryRefusal]) raises:
    """Asserts `got` is `expected`."""
    if not same_refusal(got, expected):
        var text = String("refusal ")
        if got:
            text += String(got.value())
        else:
            text += "none"
        text += " is not "
        if expected:
            text += String(expected.value())
        else:
            text += "none"
        raise Error(text)


def totals(held: HostCharge, offsets_ms: List[UInt64]) -> List[UInt64]:
    """What `held`'s sum holds at each of `offsets_ms` ahead, readings included."""
    var out = List[UInt64]()
    for ms in offsets_ms:
        out.append(held.total_at(ms))
    return out^


def without_readings(held: HostCharge, ms: UInt64) raises -> UInt64:
    """What `held`'s jobs and leases alone hold `ms` ahead: its total less the readings' correction."""
    var total = Int128(held.total_at(ms)) - Int128(held.correction_at(ms))
    if total < 0:
        raise Error("the jobs' part is below 0")
    return UInt64(total)


def ms_list(*values: Int) -> List[UInt64]:
    """The offsets `values` as a list of `UInt64`."""
    var out = List[UInt64]()
    for v in values:
        out.append(UInt64(v))
    return out^


def bytes_list(*values: UInt64) -> List[UInt64]:
    """The figures `values` as a list."""
    var out = List[UInt64]()
    for v in values:
        out.append(v)
    return out^


def assert_list(got: List[UInt64], expected: List[UInt64], label: String = "") raises:
    """Asserts the two lists are equal, element by element."""
    if len(got) != len(expected):
        raise Error(label + " lists differ in length: " + String(len(got)) + " and " + String(len(expected)))
    for i in range(len(got)):
        if got[i] != expected[i]:
            raise Error(label + " element " + String(i) + ": " + String(got[i]) + " is not " + String(expected[i]))


def flat_of(class_: String, memory_bytes: UInt64) raises -> UInt64:
    """What a job of `class_` books flat on a host of `memory_bytes`: the memory the walk gives a queued job of the class when no memory curve is judged."""
    var w = world(Curves.Off, CurveSettings(), names_of("a"), memory_bytes)
    var probe = queued_of(w.tables, "probe", class_)
    var open = open_of(offer_a(Optional[UInt64]()))
    var decided = walk(w.engine, one_job(probe^), open, List[Tuple[String, Booked]](), NOW_MS)
    return memory_of(decided[0].booked)


struct Scene(Movable):
    """A host `a` held to `ROOM`, whose scheduler has `BIG`, named for memory, running one job of a class `age_ms` old that books its class's flat memory, and heard 1 s before the walk to show `used` in use."""

    var engine: Engine
    """The engine."""
    var tables: Tables
    """The tables."""
    var flat: UInt64
    """What a job of the class books flat."""
    var open: OrderedMap[HostId, OpenHost]
    """Host `a`, held to `ROOM`."""
    var booked: List[Tuple[String, Booked]]
    """What the room holds."""

    def __init__(out self, curves: Curves, class_: String, age_ms: UInt64, used: UInt64) raises:
        """The scene of the job of `class_` `age_ms` old, under `curves`, with a reading of `used`."""
        var w = world(curves, naming(names_of("a")), names_of("a"), BIG)
        self.flat = flat_of(class_, BIG)
        var model = queued_of(w.tables, "model", class_)
        self.booked = List[Tuple[String, Booked]]()
        var on = running(w.engine, "a", "run-1", Optional[JobRecord](model^), self.flat, Optional[UInt64](age_ms))
        hear(w.engine, "a", 1, used, NOW_MS - 1_000)
        self.open = open_of(offer_a(Optional[UInt64](ROOM)))
        self.booked.append(Tuple[String, Booked](String("a"), on^))
        self.tables = Tables()
        self.engine = w^.split(self.tables)

    def queue(mut self, id: String, class_: String) raises -> JobRecord:
        """The queued job `id` of `class_`."""
        return queued_of(self.tables, id, class_)

    def walk(mut self, queued: List[JobRecord], now_ms: UInt64) raises -> List[Decided]:
        """Walks `queued` at `now_ms`."""
        return walk(self.engine, queued, self.open, self.booked, now_ms)
