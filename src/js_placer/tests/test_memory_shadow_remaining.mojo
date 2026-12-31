# =============================================================================
# test_memory_shadow_remaining.mojo: what the memory shadow counts of the host's
# memory sum: placements the sum would have made at the same walk, sooner, or not
# at all, and the fullest point of each host's sum `H`; what its readings later
# showed against it is recorded by the recorder.
#
# The port of crates/js-sched-placer/src/memory_shadow_remaining_tests.rs. Walked
# at farm times the tests set over a host whose room holds it to 20 GiB of memory,
# under `shadow`, so the walk books it flat and only counts. A class `rise` holds
# 512 MiB for 40 s and then 2 GiB until its 60th second and is taught 24 runs; a
# class `short` holds 2 GiB throughout its 20 s. A queued job here names its memory
# (10 GiB), so its flat booking and its curve at every point from age 0 are the
# same figure.
#
# Differences from Rust:
#
#   - The lines are read from `PlaceLog.capturing_targets()` set as the engine's
#     log.
#   - The view's host entry is read by field.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, JobId, JobRecord, Needs
from js_placer.curve_room_book import Ended, LiveJob
from js_placer.curves import (
    CurveSettings,
    HostErrors,
    HostMemoryShadow,
    RecordDefinition,
    RecordResource,
)
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import curve_view, heard, host_up
from js_placer.engine_jobs import job_failed, take_job
from js_placer.engine_memory_shadow import memory_shadow_view_of
from js_placer.engine_walk import walk_jobs
from js_placer.log import PlaceLog
from js_placer.room import OpenHost, Room
from js_placer.sizes_base import class_name, key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_profile_on import memory_charge_of
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_curves import queued_of, teach_memory
from js_placer.testing_engine import capped_shape
from js_placer.testing_memory import held_mib, assert_list, bytes_list
from js_sched.ordered import OrderedMap
from js_sizing import GIB, MEMORY_SLOTS, MIB, Key
from js_types import HostId, Resources, Shape
from js_types.sched.usage import NodeLoad

comptime NOW_MS: UInt64 = 5_000_000
comptime ROOM: UInt64 = 20 * GIB
comptime RUNNING_FLAT: UInt64 = 12 * GIB
comptime NAMED: UInt64 = 10 * GIB


def _engine_in(curves: Curves) raises -> Engine:
    var settings = Settings()
    settings.curves = curves
    var engine = Engine.build(settings^, at(0)).with_curve_settings(CurveSettings())
    host_up(engine, host("a"), capped_shape(88_000, 256 * GIB), at(0))
    return engine^


def _taught(mut engine: Engine, mut tables: Tables) raises:
    var rise = held_mib(60, 512)
    for i in range(40, 60):
        rise[i] = 2048
    teach_memory(engine.sizes, tables, "rise", 24, rise)
    teach_memory(engine.sizes, tables, "short", 24, held_mib(20, 2048))


def _open() raises -> OrderedMap[HostId, OpenHost]:
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=88_000,
            memory_bytes=ROOM,
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](),
        )
    )
    var out = OrderedMap[HostId, OpenHost]()
    out.insert(host("a"), offer^)
    return out^


def _running_booking() -> Booked:
    return Booked.shape(1_000, RUNNING_FLAT, 0, 0, 0)


def _bits(value: UInt8) -> AllocationId:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(value)
    return AllocationId.from_bits(bits)


def _running(mut engine: Engine, name: String, class_: JobRecord, age_ms: UInt64) raises -> Booked:
    # The job `name` of the class of `class_`, booked as `_running_booking`, live on `a` and `age_ms` old at NOW_MS, as the pass holds it.
    var job = JobId.parse(name)
    var booked = _running_booking()
    take_job(engine, job, host("a"), booked, List[UInt16](), False)
    var held = LiveJob(
        _bits(7),
        host("a"),
        1_000,
        RUNNING_FLAT,
        Optional[MeanKeys](),
        Optional[Key](key_of(class_)),
        Optional[MeanKeys](mean_keys_of(class_)),
        Optional[UInt64](NOW_MS - age_ms),
        Optional[Ended](),
    )
    engine.book.live.insert(job^, held^)
    return booked


def _keeper(mut engine: Engine) raises:
    # A job of nothing on `a` that started long before any reading of these tests: it books no CPU and no memory and has no class, so the sum charges it 0, and it ran in every reading.
    var held = LiveJob(
        _bits(8),
        host("a"),
        0,
        0,
        Optional[MeanKeys](),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](0),
        Optional[Ended](),
    )
    engine.book.live.insert(JobId.parse("keeper-job"), held^)


def _named(tables: Tables, id: String) raises -> JobRecord:
    var needs = Needs.shape(Resources.new(1_000, NAMED, 0, Optional[String]()))
    return tables.submit_with(id, spec_of(needs, 600))


def _walk(mut engine: Engine, queued: List[JobRecord], booked: List[Booked], now_ms: UInt64) raises -> List[String]:
    # Walks `queued` over `a` at `now_ms`, its room holding `booked`: where each job was placed, as `job@host`.
    var open = _open()
    var room = Room.of(open, List[AllocationRecord]())
    for one in booked:
        room.add(host("a"), one)
    engine.set_room(room^)
    heard(engine, host("a"), Optional[NodeLoad](), at(now_ms))
    var walked = walk_jobs(engine, queued, open, at(now_ms))
    var out = List[String]()
    for one in walked[0]:
        out.append(String(one.job.as_str()) + "@" + String(one.host.as_str()))
    return out^


def _reading(seq: UInt64, used: UInt64) -> NodeLoad:
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.memory_working_set_bytes = used
    return load^


def _remaining_lines(lines: List[String]) -> List[String]:
    var out = List[String]()
    for line in lines:
        if "remaining max" in line:
            out.append(line)
    return out^


def _verdicts_are(engine: Engine, same: UInt64, sooner: UInt64, later: UInt64, sooner_ms: UInt64) -> Bool:
    # The remaining maximum's three verdicts of the view, as (same, sooner, later), and its sooner milliseconds.
    var view = memory_shadow_view_of(engine).value().copy()
    return (
        view.remaining_same == same
        and view.remaining_sooner == sooner
        and view.remaining_later == later
        and view.remaining_sooner_ms == sooner_ms
    )


def _seen(engine: Engine) raises -> HostMemoryShadow:
    var view = memory_shadow_view_of(engine).value().copy()
    return view.hosts.get(host("a")).value().copy()


def _install(mut engine: Engine, log: PlaceLog):
    engine.sizes.log = log.copy()


def _one(var job: JobRecord) -> List[JobRecord]:
    var out = List[JobRecord]()
    out.append(job^)
    return out^


def _with(var booked: Booked) -> List[Booked]:
    var out = List[Booked]()
    out.append(booked^)
    return out^


def _repeat(value: UInt64, count: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for _ in range(count):
        out.append(value)
    return out^


def _cat(a: List[UInt64], b: List[UInt64]) -> List[UInt64]:
    var out = a.copy()
    for v in b:
        out.append(v)
    return out^


# Asserts the sooner placement: a running job of `rise`, 50 s old, books 12 GiB flat on a
# host of 20 GiB, so a queued job naming 10 GiB waits by the flat booking; the job is charged
# its class's remaining row at each slot ahead (the 2 GiB its runs held at each of those ages,
# with no margin, for the five slots until they ended at 60 s, and nothing after), the host's
# charge `H` is the 3 GiB its fresh reading shows at those slots (the 1 GiB beyond what the job
# holds now, by its mean row, stays at every slot) and 3 + 10 GiB fits at every slot: the first
# walk places nothing and counts nothing, but starts the job's time. Ten seconds on, the running
# job has ended (a job of nothing that ran in the reading takes its place, so the reading still
# counts in full) and the placement is counted sooner by 10 000 ms and logged with the job, its
# class and its host, and the host's charge then includes the new job's remaining row from age 0
# (its 10 GiB at every slot). A queued job's mean row from age 0 is what it is tested by: `rise`
# is 512 MiB for its first 20 slots, 2 GiB for the next 10 and nothing after (its remaining row
# from age 0 is 2 GiB for 30 slots and nothing after); `short`, 2 GiB for ten slots at age 0 (its
# remaining row is the same), is charged what a job that outlived its runs reports (7 GiB) at
# every slot once it is 50 s old. Catches a running job charged at its flat booking to its end, a
# charge that does not follow the runs slot by slot, a margin kept in the charge, a placement
# that is not counted, and a time that is not kept from the first walk.
def test_a_job_the_remaining_maximum_fits_while_the_flat_booking_refuses_is_counted_sooner() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Shadow)
    _taught(engine, tables)
    var rise = queued_of(tables, "rise-model", "rise")
    var short = queued_of(tables, "short-model", "short")
    var now = at(NOW_MS)
    var rise_curve = memory_charge_of(engine.sizes, key_of(rise), RUNNING_FLAT, now).value().copy()
    var young = _cat(_cat(_repeat(512 * MIB, 20), _repeat(2 * GIB, 10)), _repeat(0, MEMORY_SLOTS - 30))
    assert_list(rise_curve.mean_charge(0, Optional[UInt64]()).value().copy(), young, "rise at 0")
    var older = _cat(_repeat(2 * GIB, 5), _repeat(0, MEMORY_SLOTS - 5))
    assert_list(rise_curve.mean_charge(50_000, Optional[UInt64]()).value().copy(), older, "rise at 50 s")
    var short_curve = memory_charge_of(engine.sizes, key_of(short), RUNNING_FLAT, now).value().copy()
    var flat = _cat(_repeat(2 * GIB, 10), _repeat(0, MEMORY_SLOTS - 10))
    assert_list(short_curve.mean_charge(0, Optional[UInt64]()).value().copy(), flat, "short at 0")
    assert_false(Bool(short_curve.mean_charge(50_000, Optional[UInt64](7 * GIB))))
    var waiting = _named(tables, "named-job")
    var lines = PlaceLog.capturing_targets()
    _install(engine, lines)
    var booked = _running(engine, "rise-running", rise, 50_000)
    heard(engine, host("a"), Optional[NodeLoad](_reading(1, 3 * GIB)), at(NOW_MS - 1_000))
    var first = _walk(engine, _one(waiting.copy()), _with(booked^), NOW_MS)
    assert_equal(len(first), 0)
    assert_true(_verdicts_are(engine, 0, 0, 0, 0))
    assert_equal(_seen(engine).remaining_bytes.value(), 3 * GIB)
    job_failed(engine, JobId.parse("rise-running"))
    engine.book.live = OrderedMap[JobId, LiveJob]()
    _keeper(engine)
    var second = _walk(engine, _one(waiting.copy()), List[Booked](), NOW_MS + 10_000)
    assert_equal(len(second), 1)
    assert_equal(second[0], String(waiting.id.as_str()) + "@a")
    assert_true(_verdicts_are(engine, 0, 1, 0, 10_000))
    assert_equal(_seen(engine).remaining_bytes.value(), 3 * GIB + NAMED)
    var class_ = class_name(waiting)
    var line = (
        " INFO js_sched_placer::sizes::profile: placement curves: a job's remaining maximum would have placed it sooner"
        " job=named-job class="
        + class_
        + " host=a sooner_ms=10000"
    )
    var said = _remaining_lines(lines.taken())
    assert_equal(len(said), 1)
    assert_equal(said[0], line)


# Asserts the placement the memory charge would not have made: the host holds a job of nothing
# that ran in the reading, and its fresh reading shows 15 GiB in use while the room books nothing,
# so the flat booking places a job naming 10 GiB, while the host's charge `H` (15 GiB at every
# slot) and the job's 10 GiB are over the 20 GiB at the first slot; it is counted and logged as
# later, and the host's fullest slot then holds the 25 GiB. Catches a reading left out of the
# charge and a placement counted the same when the charge refuses it.
def test_a_placement_the_remaining_maximum_would_not_have_made_is_counted_later() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Shadow)
    var waiting = _named(tables, "named-job")
    _keeper(engine)
    heard(engine, host("a"), Optional[NodeLoad](_reading(1, 15 * GIB)), at(NOW_MS - 1_000))
    var lines = PlaceLog.capturing_targets()
    _install(engine, lines)
    var placed = _walk(engine, _one(waiting.copy()), List[Booked](), NOW_MS)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], String(waiting.id.as_str()) + "@a")
    assert_true(_verdicts_are(engine, 0, 0, 1, 0))
    assert_equal(_seen(engine).remaining_bytes.value(), 15 * GIB + NAMED)
    var line = (
        " INFO js_sched_placer::sizes::profile: placement curves: a job's remaining maximum would not have placed it on"
        " its host job=named-job class="
        + class_name(waiting)
        + " host=a"
    )
    var said = _remaining_lines(lines.taken())
    assert_equal(len(said), 1)
    assert_equal(said[0], line)


# Asserts that a placement on a host with no fresh reading is the same and never later: with no
# reading at all, and with a reading 16 s old (stale), the same 10 GiB job that is later on a host
# with a 15 GiB reading is counted the same, with no line; the host has no charge
# (`remaining_bytes` is none), and a reading heard after the walk meets no prediction of a charge
# (the recorder keeps nothing for the host), though the reading is kept as the host's measured
# memory. Catches a stale reading kept in the charge, a host with no reading charged 0 and judged,
# and a comparison made against no charge.
def test_a_placement_on_a_host_with_no_fresh_reading_is_the_same_never_later() raises:
    for trial in range(2):
        var tables = Tables()
        var engine = _engine_in(Curves.Shadow)
        var waiting = _named(tables, "named-job")
        if trial == 1:
            heard(engine, host("a"), Optional[NodeLoad](_reading(1, 15 * GIB)), at(NOW_MS - 16_000))
        var lines = PlaceLog.capturing_targets()
        _install(engine, lines)
        var placed = _walk(engine, _one(waiting.copy()), List[Booked](), NOW_MS)
        assert_equal(len(placed), 1)
        assert_equal(placed[0], String(waiting.id.as_str()) + "@a")
        assert_true(_verdicts_are(engine, 1, 0, 0, 0))
        heard(engine, host("a"), Optional[NodeLoad](_reading(2, 20 * GIB)), at(NOW_MS + 1_000))
        var seen = _seen(engine)
        assert_false(Bool(seen.remaining_bytes))
        var predictions = curve_view(engine).value().predictions.copy()
        assert_false(predictions.contains(host("a")))
        assert_equal(seen.measured_bytes.value(), 20 * GIB)
        assert_equal(len(_remaining_lines(lines.taken())), 0)


# Asserts that a job the remaining maximum would not have fitted either earns no time: the room
# books 12 GiB (no job of the engine's but a job of nothing that ran in the reading, so the
# reading counts in full) and the host's reading shows 15 GiB, so a 10 GiB job is refused by the
# flat booking and by the charge (25 GiB); the first walk counts nothing. Ten seconds on the room
# is empty, the flat booking places the job, and the charge still refuses it, so it is counted
# later, not sooner, with no sooner milliseconds. Catches a job whose first refused round starts a
# time though the charge refused it too.
def test_a_job_the_charge_refuses_too_does_not_start_its_time() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Shadow)
    var waiting = _named(tables, "named-job")
    _keeper(engine)
    heard(engine, host("a"), Optional[NodeLoad](_reading(1, 15 * GIB)), at(NOW_MS - 1_000))
    var first = _walk(engine, _one(waiting.copy()), _with(_running_booking()), NOW_MS)
    assert_equal(len(first), 0)
    assert_true(_verdicts_are(engine, 0, 0, 0, 0))
    var second = _walk(engine, _one(waiting.copy()), List[Booked](), NOW_MS + 10_000)
    assert_equal(len(second), 1)
    assert_true(_verdicts_are(engine, 0, 0, 1, 0))


# Asserts the record of a host that holds more than its charge: a host with a job of nothing that
# ran in the readings and a fresh reading of 5 GiB has the charge 5 GiB at every offset; a reading
# of 7 GiB 2 s after the walk meets the prediction for now, a pair of 2 GiB above it by both
# definitions, and one of 4 GiB 2 s later meets nothing more (the predictions for 60 s ahead and
# later are not yet at their moment); the host's record keeps the last reading and the charge's
# peak, and no line names the remaining maximum. Catches a reading compared with the wrong charge,
# a shortfall not summed, and a reading met twice.
def test_a_host_that_holds_more_than_its_charge_is_recorded_above_it() raises:
    var engine = _engine_in(Curves.Shadow)
    _keeper(engine)
    heard(engine, host("a"), Optional[NodeLoad](_reading(1, 5 * GIB)), at(NOW_MS - 1_000))
    var lines = PlaceLog.capturing_targets()
    _install(engine, lines)
    _ = _walk(engine, List[JobRecord](), List[Booked](), NOW_MS)
    assert_equal(_seen(engine).remaining_bytes.value(), 5 * GIB)
    heard(engine, host("a"), Optional[NodeLoad](_reading(2, 7 * GIB)), at(NOW_MS + 2_000))
    heard(engine, host("a"), Optional[NodeLoad](_reading(3, 4 * GIB)), at(NOW_MS + 4_000))
    var seen = _seen(engine)
    assert_equal(seen.measured_bytes.value(), 4 * GIB)
    assert_equal(seen.remaining_bytes.value(), 5 * GIB)
    assert_false(Bool(seen.judged))
    assert_false(seen.no_swap)
    var predictions = curve_view(engine).value().predictions.copy()
    var recorded = HostErrors()
    for definition in RecordDefinition.all():
        recorded.add(RecordResource.Memory, 0, definition, 7 * GIB, 5 * GIB)
    var got = predictions.get(host("a")).value().copy()
    for definition in RecordDefinition.all():
        var want = recorded.of(RecordResource.Memory, 0, definition)
        var have = got.of(RecordResource.Memory, 0, definition)
        assert_true(want == have, "the record of one definition differs")
    var pair = got.of(RecordResource.Memory, 0, RecordDefinition.Ended0)
    assert_true(pair.signed == Int128(2 * GIB))
    assert_true(pair.absolute == UInt128(2 * GIB))
    assert_equal(pair.pairs, UInt64(1))
    assert_equal(len(_remaining_lines(lines.taken())), 0)


# Asserts that `off` keeps nothing of the remaining maximum: the walk that counts a later
# placement under `shadow` (a 15 GiB reading and a 10 GiB job) places the job all the same, the
# view is none and no line is logged, and a reading heard after it is kept nowhere. Catches a
# remaining maximum judged or logged with the curves off.
def test_off_counts_and_logs_nothing_of_the_remaining_maximum() raises:
    var tables = Tables()
    var engine = _engine_in(Curves.Off)
    var waiting = _named(tables, "named-job")
    heard(engine, host("a"), Optional[NodeLoad](_reading(1, 15 * GIB)), at(NOW_MS - 1_000))
    var lines = PlaceLog.capturing_targets()
    _install(engine, lines)
    var placed = _walk(engine, _one(waiting.copy()), List[Booked](), NOW_MS)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], String(waiting.id.as_str()) + "@a")
    heard(engine, host("a"), Optional[NodeLoad](_reading(2, 30 * GIB)), at(NOW_MS + 1_000))
    assert_false(Bool(memory_shadow_view_of(engine)))
    assert_equal(len(_remaining_lines(lines.taken())), 0)


def main() raises:
    test_a_job_the_remaining_maximum_fits_while_the_flat_booking_refuses_is_counted_sooner()
    test_a_placement_the_remaining_maximum_would_not_have_made_is_counted_later()
    test_a_placement_on_a_host_with_no_fresh_reading_is_the_same_never_later()
    test_a_job_the_charge_refuses_too_does_not_start_its_time()
    test_a_host_that_holds_more_than_its_charge_is_recorded_above_it()
    test_off_counts_and_logs_nothing_of_the_remaining_maximum()
    print("test_memory_shadow_remaining: PASS")
