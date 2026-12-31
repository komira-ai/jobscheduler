# =============================================================================
# testing_memory_sum.mojo: what the tests of the memory sum share: an engine over
# two capped hosts, the teaching of a class's runs a second a point, the live
# jobs, the readings and reports of the hosts, and the walks whose sums the tests
# read.
#
# The port of the helpers of crates/js-sched-placer/src/memory_sum_tests.rs
# (`world`, `teach`, `teach_all`, `live`, `hear`, `report`, `walk`, `sum_of`,
# `term_of`, `named`, `place`, and the constants `NOW_MS`, `BIG`, `ROOM`) that
# memory_sum_tests.rs and memory_own_reading_tests.rs call.
#
# Differences from Rust:
#
#   - The names that the package already has for another helper differ:
#     `sum_world`, `teach_run`, `live_on`, `hear_used`, `report_held`,
#     `walk_ab` and `place_on_a`; Rust's `held` is `testing_memory.held_mib`.
#   - A tuple argument is separate arguments, in order; a series of a class is a
#     `List[UInt32]`.
# =============================================================================

from std.testing import assert_true

from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, JobId, JobRecord, Needs
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_memory import jobs_memory_heard
from js_placer.engine_walk import walk_jobs
from js_placer.memory_charge import HostCharge
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_curves import memory_run_at, run_booking
from js_placer.testing_engine import capped_shape
from js_placer.testing_memory import World, naming, names_of, running
from js_sched.ordered import OrderedMap
from js_sizing import GIB, HALF_LIFE_MS, MIB
from js_types import HostId, Resources
from js_types.sched.usage import NodeLoad

comptime NOW_MS: UInt64 = 2 * HALF_LIFE_MS
"""The farm time of the walks, in milliseconds: two half-lives."""
comptime BIG: UInt64 = 256 * GIB
comptime ROOM: UInt64 = 20 * GIB


def sum_world(curves: Curves) raises -> World:
    """An engine in mode `curves` over hosts `a` and `b` of `BIG` each, whose agents report it as their jobs' cap, with host `a` named for memory."""
    var settings = Settings()
    settings.curves = curves
    var engine = Engine.build(settings^, at(0)).with_curve_settings(naming(names_of("a")))
    host_up(engine, host("a"), capped_shape(88_000, BIG), at(0))
    host_up(engine, host("b"), capped_shape(88_000, BIG), at(0))
    return World(engine^, Tables())


def teach_run(
    mut engine: Engine, tables: Tables, id: String, class_: String, every: UInt32, points: List[UInt32], end_ms: UInt64
) raises:
    """Teaches the engine's history a run `id` of `class_` whose memory series is `points`
    MiB, `every` seconds a point, ending at `end_ms` on the clock of the history (the
    run is made in a store of its own, so that its end is exactly `end_ms` whatever the
    runs before it did). The shared store `tables` is moved on to `end_ms`."""
    var secs = UInt64(len(points)) * UInt64(every)
    var own = Tables()
    own.set_ms(end_ms - secs * 1_000)
    tables.set_ms(end_ms)
    var job = memory_run_at(own, id, class_, every, points)
    assert_true(observe(engine.sizes, job, run_booking()), id)


def teach_all(mut engine: Engine, tables: Tables, class_: String, series: List[List[UInt32]]) raises:
    """Teaches `class_` one run of each of `series`, a second a point, each ending a second
    after the one before and the last a second before NOW_MS: the runs end within one
    step of the weight's decay (a 64th of the half-life, 337.5 s), so they all weigh the
    same and a figure that is a mean of the runs is the plain mean."""
    var count = UInt64(len(series))
    for n in range(len(series)):
        var id = class_ + "-" + String(n)
        var end_ms = NOW_MS - (count - UInt64(n)) * 1_000
        teach_run(engine, tables, id, class_, 1, series[n], end_ms)


def same_series(count: Int, points: List[UInt32]) -> List[List[UInt32]]:
    """`count` copies of the series `points`."""
    var out = List[List[UInt32]]()
    for _ in range(count):
        out.append(points.copy())
    return out^


def live_on(
    mut engine: Engine, on: String, name: String, class_: Optional[JobRecord], flat: UInt64, age_ms: UInt64
) raises -> Booked:
    """The job `name` booking `flat` of memory, live on `on` as the pass holds it: of the
    class of `class_` (none: it named its memory) and `age_ms` old at NOW_MS."""
    return running(engine, on, name, class_, flat, Optional[UInt64](age_ms), NOW_MS)


def hear_used(mut engine: Engine, on: String, used: UInt64, at_ms: UInt64) raises:
    """Host `on` is heard at `at_ms` with a reading that shows `used` bytes in use."""
    var reading = NodeLoad.default()
    reading.seq = at_ms
    reading.mono_usec = at_ms * 1_000
    reading.memory_working_set_bytes = used
    heard(engine, host(on), Optional[NodeLoad](reading^), at(at_ms))


def report_held(mut engine: Engine, on: String, jobs: List[Tuple[String, UInt64]]) raises:
    """Host `on`'s agent reports, 1 s before NOW_MS, that each of `jobs` holds its bytes."""
    var held = OrderedMap[String, UInt64]()
    for job in jobs:
        held.insert(job[0], job[1])
    jobs_memory_heard(engine, host(on), held, at(NOW_MS - 1_000))


def reports_of(name: String, bytes: UInt64) -> List[Tuple[String, UInt64]]:
    """The one report of `name` holding `bytes`."""
    var out = List[Tuple[String, UInt64]]()
    out.append(Tuple[String, UInt64](name, bytes))
    return out^


def open_hosts(names: List[String]) raises -> OrderedMap[HostId, OpenHost]:
    """The hosts `names`, each held to ROOM."""
    var out = OrderedMap[HostId, OpenHost]()
    for name in names:
        var open = OpenHost()
        open.capacity = Optional[Capacity](
            Capacity(
                cpu_millis=88_000,
                memory_bytes=ROOM,
                disk_bytes=0,
                accelerators=0,
                open_files=Optional[UInt64](),
            )
        )
        out.insert(host(name), open^)
    return out^


def host_names() -> List[String]:
    """The names of the two hosts of the rig."""
    var out = List[String]()
    out.append("a")
    out.append("b")
    return out^


def walk_ab(mut engine: Engine, queued: List[JobRecord]) raises:
    """Walks `queued` over `a` and `b` at NOW_MS, each held to ROOM."""
    var open = open_hosts(host_names())
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    _ = walk_jobs(engine, queued, open, at(NOW_MS))


def sum_of(mut engine: Engine, on: String) raises -> HostCharge:
    """Walks no job over `a` and `b` at NOW_MS, to build their sums: the sum of host `on`."""
    walk_ab(engine, List[JobRecord]())
    return engine.remaining.charges.get(host(on)).value().copy()


def term_of(charge: HostCharge, job: String, offsets_ms: List[UInt64]) raises -> List[UInt64]:
    """What `job`'s term in `charge` is at each of `offsets_ms` ahead."""
    var id = JobId.parse(job)
    var out = List[UInt64]()
    for ms in offsets_ms:
        out.append(charge.job_at(id, ms).value())
    return out^


def mib(count: UInt64) -> UInt64:
    """`count` MiB in bytes."""
    return count * MIB


def mibs(*counts: UInt64) -> List[UInt64]:
    """Each of `counts` in MiB, in bytes."""
    var out = List[UInt64]()
    for c in counts:
        out.append(c * MIB)
    return out^


def named(tables: Tables, id: String, memory: UInt64) raises -> JobRecord:
    """A queued job `id` of the tables that names `memory` bytes."""
    var needs_ = Needs.shape(Resources.new(1_000, memory, 0, Optional[String]()))
    return tables.submit_with(id, spec_of(needs_, 600))


def place_on_a(mut engine: Engine, queued: List[JobRecord], limit: UInt64) raises -> List[String]:
    """A walk of `queued` over host `a` alone, held to `limit`, at NOW_MS: each placement as `job@host`."""
    var open = OrderedMap[HostId, OpenHost]()
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=88_000,
            memory_bytes=limit,
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](),
        )
    )
    open.insert(host("a"), offer^)
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    var walked = walk_jobs(engine, queued, open, at(NOW_MS))
    var out = List[String]()
    for one in walked[0]:
        out.append(String(one.job.as_str()) + "@" + String(one.host.as_str()))
    return out^
