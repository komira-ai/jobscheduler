# =============================================================================
# test_memory_slots.mojo: the memory sum judged over the offsets ahead under
# `--placement-curves on`: a job fits a memory curve host when, at every point of
# its own curve from age 0, the largest the host's sum is over the point (each of
# the host's jobs at its own age: the mean over its class's kept runs still
# running at the age it will be there of what each held then, a run that ended
# left out, no margin; and the reading, faded over 62 s) and the point's figure
# are within the host's schedulable memory. A job the walk places is then in the
# sum by the curve it was tested by.
#
# The port of crates/js-sched-placer/src/memory_slots_tests.rs. Each walk is over
# host `a`, 88 cores and 256 GiB held to a room the test names, read once 1 s
# before the walk with `USED` in use (a fresh memory reading, and no CPU window,
# so the CPU is judged by the jobs' curves alone). The host also holds `KEEPER`,
# a job of nothing that started long before the reading, so the reading saw a job
# and counts in full as the host's own memory beside the jobs.
#
# The classes are taught 24 runs each, memory only: `compile` holds 1 GiB for 40
# s, then 15 GiB for 20 s; `short` holds 8 GiB for 10 s; `long` holds 8 GiB for 60
# s.
#
# Differences from Rust:
#
#   - `host_a` returns a `_Host` struct; a walk's answer is a `_Walked` struct.
#   - `series` is `_series`, over a list of `(secs, mib)` pairs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationId, Booked, Capacity, JobId, JobRecord
from js_placer.curve_room_book import Ended, LiveJob
from js_placer.curves import CurveSettings
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_jobs import take_job
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.memory_charge import HostCharge
from js_placer.room import OpenHost, Room
from js_placer.sizes_base import key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run, queued_of, run_booking, teach_memory
from js_placer.testing_engine import capped_shape
from js_sched import RefusalKind
from js_sched.ordered import OrderedMap
from js_sizing import GIB, Key, faded
from js_types import HostId
from js_types.sched.usage import NodeLoad
from js_jobs import AllocationRecord

comptime NOW_MS: UInt64 = 5_000_000
comptime USED: UInt64 = GIB
"""What host `a` reads in use before the walk beside its jobs: 1 GiB, which no job accounts for."""
comptime PEAK: UInt64 = 15 * GIB
"""What a job of `compile` is charged at its peak, from its 40th second to its 60th."""
comptime EIGHT: UInt64 = 8 * GIB
"""What a job of `short` or `long` is charged while its runs held memory."""
comptime KEEPER = "keeper"
"""The job of nothing host `a` holds: it books no memory and no cores, has no class, and started 100 s before `NOW_MS`."""
comptime BOOKED: UInt64 = 16 * GIB
"""What a running job books flat: the mean charge does not read it."""


def _series(parts: List[Tuple[Int, UInt32]]) -> List[UInt32]:
    # `secs` seconds as the parts `(seconds, MiB)` in order, a point a second.
    var out = List[UInt32]()
    for part in parts:
        for _ in range(part[0]):
            out.append(part[1])
    return out^


def _parts(*pairs: Tuple[Int, Int]) -> List[Tuple[Int, UInt32]]:
    var out = List[Tuple[Int, UInt32]]()
    for pair in pairs:
        out.append((pair[0], UInt32(pair[1])))
    return out^


struct _Host(Movable):
    var engine: Engine
    var tables: Tables
    var open: OrderedMap[HostId, OpenHost]

    def __init__(out self, var engine: Engine, var tables: Tables, var open: OrderedMap[HostId, OpenHost]):
        self.engine = engine^
        self.tables = tables^
        self.open = open^


def _bits_of(name: String) -> AllocationId:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(0)
    var text = name.as_bytes()
    for i in range(len(text)):
        bits[i] = text[i]
    return AllocationId.from_bits(bits)


def _keeper(mut engine: Engine) raises:
    # `KEEPER` on host `a`: a live job booking nothing, charged 0, started before the reading.
    var job = JobId.parse(KEEPER)
    take_job(engine, job, host("a"), Booked.shape(0, 0, 0, 0, 0), List[UInt16](), False)
    var held = LiveJob(
        _bits_of(KEEPER),
        host("a"),
        0,
        0,
        Optional[MeanKeys](),
        Optional[Key](),
        Optional[MeanKeys](),
        Optional[UInt64](NOW_MS - 100_000),
        Optional[Ended](),
    )
    engine.book.live.insert(job^, held^)


def _host_a(room: UInt64, used: UInt64) raises -> _Host:
    # Host `a` under `--placement-curves on`, held to `room` of memory, taught the three classes and read once with `used` in use, and holding `KEEPER`.
    var settings = Settings()
    settings.curves = Curves.On
    var engine = Engine.build(settings^, at(0)).with_curve_settings(CurveSettings())
    host_up(engine, host("a"), capped_shape(88_000, 256 * GIB), at(0))
    var tables = Tables()
    teach_memory(engine.sizes, tables, "compile", 24, _series(_parts((40, 1024), (20, 15 * 1024))))
    teach_memory(engine.sizes, tables, "short", 24, _series(_parts((10, 8192))))
    teach_memory(engine.sizes, tables, "long", 24, _series(_parts((60, 8192))))
    var reading = NodeLoad.default()
    reading.seq = 1
    reading.mono_usec = 5_000_000
    reading.memory_working_set_bytes = used
    heard(engine, host("a"), Optional[NodeLoad](reading^), at(NOW_MS - 1_000))
    _keeper(engine)
    var offer = OpenHost()
    offer.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=88_000,
            memory_bytes=room,
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](),
        )
    )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer^)
    return _Host(engine^, tables^, open^)


def _running(mut engine: Engine, mut tables: Tables, name: String, class_: String, age_ms: UInt64) raises:
    # A job of `class_` on host `a`, started `age_ms` before `NOW_MS` and booking `BOOKED` flat, as the pass holds it once its record is read.
    var record = queued_of(tables, name, class_)
    take_job(engine, record.id.copy(), host("a"), Booked.shape(1_000, BOOKED, 0, 0, 0), List[UInt16](), False)
    var held = LiveJob(
        _bits_of(name),
        host("a"),
        1_000,
        BOOKED,
        Optional[MeanKeys](),
        Optional[Key](key_of(record)),
        Optional[MeanKeys](mean_keys_of(record)),
        Optional[UInt64](NOW_MS - age_ms),
        Optional[Ended](),
    )
    engine.book.live.insert(record.id.copy(), held^)


struct _Walked(Movable):
    # What one walk showed: the jobs it placed, in order, and the latest `memory-curve` refusal of host `a` (the job, what the host counted at the first point over, what the job added there and the limit), with the offset in milliseconds it was found at and how many there were.
    var placed: List[String]
    var refused: Optional[Tuple[String, UInt64, UInt64, UInt64]]
    var at_ms: Optional[UInt64]
    var refusals: UInt64

    def __init__(
        out self,
        var placed: List[String],
        var refused: Optional[Tuple[String, UInt64, UInt64, UInt64]],
        at_ms: Optional[UInt64],
        refusals: UInt64,
    ):
        self.placed = placed^
        self.refused = refused^
        self.at_ms = at_ms
        self.refusals = refusals


def _walk(mut h: _Host, queued: List[JobRecord]) raises -> _Walked:
    # Walks `queued` over `h`'s host at `NOW_MS`.
    h.engine.set_room(Room.of(h.open, List[AllocationRecord]()))
    heard(h.engine, host("a"), Optional[NodeLoad](), at(NOW_MS))
    var walked = walk_jobs(h.engine, queued, h.open, at(NOW_MS))
    var refused = take_refused(h.engine)
    var latest = refused.latest(host("a"), RefusalKind.MemoryCurve)
    var at_ms = Optional[UInt64]()
    var figures = Optional[Tuple[String, UInt64, UInt64, UInt64]]()
    if latest:
        var found = latest.take()
        if found.refusal.terms:
            at_ms = Optional[UInt64](found.refusal.terms.value().offset_ms)
        figures = Optional[Tuple[String, UInt64, UInt64, UInt64]](
            Tuple[String, UInt64, UInt64, UInt64](
                String(found.job.as_str()), found.refusal.counted, found.refusal.new, found.refusal.limit
            )
        )
    var placed = List[String]()
    for one in walked[0]:
        placed.append(String(one.job.as_str()))
    return _Walked(placed^, figures^, at_ms, refused.count(host("a"), RefusalKind.MemoryCurve))


def _queued(mut tables: Tables, names: List[Tuple[String, String]]) raises -> List[JobRecord]:
    # The queued jobs `names`, each `(id, class)`.
    var out = List[JobRecord]()
    for entry in names:
        out.append(queued_of(tables, entry[0], entry[1]))
    return out^


def _pair(id: String, class_: String) -> Tuple[String, String]:
    return Tuple[String, String](id, class_)


def _reading_at(ms: UInt64) -> UInt64:
    # What the reading's 1 GiB adds at `ms` ahead, faded.
    return UInt64(faded(Int64(USED), ms))


def _sum(engine: Engine) raises -> HostCharge:
    # The sum of host `a` as the last walk left it.
    return engine.remaining.charges.get(host("a")).value().copy()


def _jobs_at(held: HostCharge, ms: UInt64) -> UInt64:
    # What `held`'s jobs alone hold `ms` ahead: its total less the readings' correction.
    return UInt64(Int128(held.total_at(ms)) - Int128(held.correction_at(ms)))


def _assert_placed(got: List[String], expected: List[String], label: String = "") raises:
    assert_equal(len(got), len(expected), label)
    for n in range(len(expected)):
        assert_equal(got[n], expected[n], label)


def _strings(*values: String) -> List[String]:
    var out = List[String]()
    for v in values:
        out.append(String(v))
    return out^


def _jobs_list(held: HostCharge, offsets: List[UInt64]) -> List[UInt64]:
    var out = List[UInt64]()
    for ms in offsets:
        out.append(_jobs_at(held, ms))
    return out^


def _offsets(*values: Int) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(UInt64(v))
    return out^


def _gibs(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for v in values:
        out.append(v * GIB)
    return out^


def _assert_figures(
    got: Optional[Tuple[String, UInt64, UInt64, UInt64]], job: String, counted: UInt64, new: UInt64, limit: UInt64
) raises:
    assert_true(Bool(got), "a memory-curve refusal")
    var found = got.value()
    assert_equal(found[0], job)
    assert_equal(found[1], counted)
    assert_equal(found[2], new)
    assert_equal(found[3], limit)


# Asserts that five compiles queued together, whose peaks come late, are in the sum at their peak
# where they reach it once placed, so a short job fits beside them before it and a long one that
# would meet it does not. Host `a` is held to 80 GiB and reads 1 GiB in use. Each compile is tested
# by its curve and added by it once placed, 1 GiB for 40 s and 15 GiB for the 20 after, so the walk
# places all five: the fifth is tested against four compiles' 60 GiB and the reading's 0.1 GiB left
# at 40 s, and its 15 GiB at their peak, 75.1 GiB, within 80. The short job behind them (8 GiB for
# 10 s) is placed: the compiles hold 5 GiB and the reading 1 GiB over its 10 s. The long job (8 GiB
# for 60 s) is refused as `memory-curve` at offset 40 000 ms, where the five compiles' 75 GiB and the
# reading's 0.1 GiB beside them are counted, its 8 GiB new, the 80 GiB limit. The jobs' part of the
# host's sum is 13 GiB for 10 s, 5 GiB to 40 s, 75 GiB for the 20 s after and nothing after. Catches
# the compiles' peak charged from their first second (75 GiB at offset 0, refusing the short job
# there), and a peak not charged where they reach it together, which placed the long job into it.
def test_compiles_with_late_peaks_leave_room_before_their_peak_and_none_at_it() raises:
    var room = 80 * GIB
    var h = _host_a(room, USED)
    var names = List[Tuple[String, String]]()
    for id in _strings("c0", "c1", "c2", "c3", "c4"):
        names.append(_pair(id, "compile"))
    names.append(_pair("short-0", "short"))
    names.append(_pair("long-0", "long"))
    var walked = _walk(h, _queued(h.tables, names))
    _assert_placed(walked.placed, _strings("c0", "c1", "c2", "c3", "c4", "short-0"))
    var at_peak = 5 * PEAK + _reading_at(40_000)
    # The long job is refused at offset 40 000 ms, where the compiles' peak is counted and its 8 GiB does not fit beside it.
    _assert_figures(walked.refused, "long-0", at_peak, EIGHT, room)
    assert_equal(walked.at_ms.value(), UInt64(40_000))
    assert_equal(walked.refusals, UInt64(1))
    assert_true(at_peak + EIGHT > room)
    var held = _sum(h.engine)
    var found = _jobs_list(held, _offsets(0, 9_999, 10_000, 39_999, 40_000, 59_999, 60_000))
    var expected = _gibs(13, 13, 5, 5, 75, 75, 0)
    for n in range(len(expected)):
        assert_equal(found[n], expected[n], String(n))
    assert_equal(held.total_at(0), 5 * GIB + EIGHT + USED)


# Asserts that two compiles whose peaks would meet are never placed together past the host's
# memory, and that two whose peaks fall apart are. Host `a` is held to 30 GiB, less than two
# compiles' peaks (30 GiB) with the reading's 0.1 GiB left at 40 s, and more than one's with it.
# Two compiles queued at once: the first is placed, the second is refused as `memory-curve` at
# offset 40 000 ms, where both would peak, with the first's 15 GiB and the reading's 0.1 GiB
# beside it counted and its own 15 GiB new. A compile 4 s old on the host (1 GiB for its next 36 s
# and its 15 GiB peak for the 20 after) refuses a new one (its peak 40 to 60 s ahead) the same way,
# with the old one's 15 GiB and the reading's 0.1 GiB counted where both peak. A compile 30 s old
# (1 GiB for its next 30 s, then it ends) leaves room for a new one, whose peak comes after it
# ended. Catches a test of memory at one point alone (now, or the new job's peak by itself), which
# either places two peaks that meet, as when a host swapped and a job was left 1 GiB, or keeps a
# host from a job whose peak comes after the running one's.
def test_two_compiles_whose_peaks_would_meet_are_never_placed_together_past_memory() raises:
    var room = 30 * GIB
    var meeting = PEAK + _reading_at(40_000)
    assert_true(meeting + PEAK > room)

    var h = _host_a(room, USED)
    var both = List[Tuple[String, String]]()
    both.append(_pair("c0", "compile"))
    both.append(_pair("c1", "compile"))
    var walked = _walk(h, _queued(h.tables, both))
    _assert_placed(walked.placed, _strings("c0"))
    _assert_figures(walked.refused, "c1", meeting, PEAK, room)
    assert_equal(walked.at_ms.value(), UInt64(40_000))

    for trial in range(2):
        var age_ms = UInt64(4_000) if trial == 0 else UInt64(30_000)
        var placed = trial == 1
        # The host reads 2 GiB: the running compile's 1 GiB now and 1 GiB beside it.
        var beside = _host_a(room, USED + GIB)
        _running(beside.engine, beside.tables, "old", "compile", age_ms)
        var one = List[Tuple[String, String]]()
        one.append(_pair("new", "compile"))
        var seen = _walk(beside, _queued(beside.tables, one))
        var label = "beside a compile " + String(age_ms) + " ms old"
        if placed:
            _assert_placed(seen.placed, _strings("new"), label)
            assert_false(Bool(seen.refused), label)
        else:
            assert_equal(len(seen.placed), 0, label)
            assert_true(Bool(seen.refused), label)
            var found = seen.refused.value()
            assert_equal(found[0], "new", label)
            assert_true(found[1] + found[2] > found[3], label)
            assert_equal(found[2], PEAK, label)
            assert_equal(found[3], room, label)


# Asserts the edges of a running job's term against the reading. A job of `compile` exactly 38 s
# old is 1 GiB for its next 2 s, its 15 GiB peak for the 20 s after and nothing after, as its runs
# ended. One 39 s old is 1 GiB for 1 s and 15 GiB for 20, to the second its runs ended in (a term
# is exact to the second, not to a slot of two). And a job of `short` started 500 ms ago, after the
# reading, is not netted from it: a reading of 3 GiB is carried in full beside the job's own 8
# GiB. Catches a point that charges a job the larger or the mean of the ages it covers, and a
# reading netted of a job it never saw, which hides what the host holds.
def test_a_job_partway_into_a_point_is_charged_exactly_and_a_late_one_is_not_netted() raises:
    for trial in range(2):
        var age_ms = UInt64(38_000) if trial == 0 else UInt64(39_000)
        var edge = UInt64(2_000) if trial == 0 else UInt64(1_000)
        var h = _host_a(96 * GIB, USED)
        _running(h.engine, h.tables, "run-1", "compile", age_ms)
        assert_equal(len(_walk(h, List[JobRecord]()).placed), 0)
        var held = _sum(h.engine)
        var job = JobId.parse("run-1")
        var end = edge + 20_000
        var offsets = List[UInt64]()
        offsets.append(0)
        offsets.append(edge - 1)
        offsets.append(edge)
        offsets.append(end - 1)
        offsets.append(end)
        var expected = List[UInt64]()
        expected.append(GIB)
        expected.append(GIB)
        expected.append(PEAK)
        expected.append(PEAK)
        expected.append(0)
        for n in range(5):
            assert_equal(held.job_at(job, offsets[n]).value(), expected[n], String(age_ms) + " " + String(n))
    var late = _host_a(96 * GIB, 3 * GIB)
    _running(late.engine, late.tables, "run-1", "short", 500)
    assert_equal(len(_walk(late, List[JobRecord]()).placed), 0)
    assert_equal(_sum(late.engine).total_at(0), EIGHT + 3 * GIB)


def _teach_build(mut engine: Engine, long: List[Int]) raises:
    # Teaches host `a`'s engine the class `build`: ten runs in order, the `long` ones (by position) holding 2 GiB for 20 s and then 50 GiB until their 120th second, the rest 2 GiB for 20 s.
    var short_run = _series(_parts((20, 2048)))
    var long_run = _series(_parts((20, 2048), (100, 50 * 1024)))
    for at in range(10):
        var is_long = False
        for l in long:
            if l == at:
                is_long = True
        var points = long_run.copy() if is_long else short_run.copy()
        # Each run is made in a store of its own and ends a second after the one before, the last a second before the walk: they end within one step of the weight's decay, so they weigh the same and the mean of the runs is the plain mean.
        var end_ms = NOW_MS - UInt64(10 - at) * 1_000
        var own = Tables()
        own.set_ms(end_ms - UInt64(len(points)) * 1_000)
        var run = memory_run(own, "build-run-" + String(at), "build", points)
        assert_true(observe(engine.sizes, run, run_booking()), String(at))


def _builds(mut tables: Tables, count: Int) raises -> List[JobRecord]:
    # The `count` queued jobs `b00`, `b01`, ... of `build`.
    var names = List[Tuple[String, String]]()
    for n in range(count):
        names.append(_pair("b" + (String("0") if n < 10 else String("")) + String(n), "build"))
    return _queued(tables, names)


def _long_five() -> List[Int]:
    var out = List[Int]()
    for n in range(5, 10):
        out.append(n)
    return out^


def _one_long() -> List[Int]:
    var out = List[Int]()
    out.append(0)
    return out^


def _assert_build(mut h: _Host, walked: _Walked, room: UInt64) raises:
    var held = _sum(h.engine)
    var jobs = _jobs_list(held, _offsets(0, 19_999, 20_000, 119_999, 120_000))
    assert_equal(len(walked.placed), 2)
    assert_equal(jobs[0], 4 * GIB)
    assert_equal(jobs[1], 4 * GIB)
    assert_equal(jobs[2], 100 * GIB)
    assert_equal(jobs[3], 100 * GIB)
    assert_equal(jobs[4], UInt64(0))
    assert_true(Bool(walked.refused), "the next job is refused as memory-curve")
    var found = walked.refused.value()
    assert_equal(found[0], "b02")
    assert_equal(found[3], room)
    assert_equal(found[1], jobs[2] + _reading_at(20_000))
    assert_equal(found[2], 50 * GIB)
    assert_equal(walked.at_ms.value(), UInt64(20_000))
    assert_true(found[1] + found[2] > room)


# Asserts that jobs of a class whose runs are half short and half long and large are each charged,
# once past the short runs' end, what the runs still running then hold, so a walk places no more
# of them on a host than fit if every one of them runs long. The class `build` keeps five runs
# that hold 2 GiB for 20 s and five, the newest, that then hold 50 GiB until their 120th second. A
# queued job is tested by the curve it is added by once placed: 2 GiB for 20 s and 50 GiB (the
# long runs, the only ones still running) for the 100 s after. Host `a` is held to 101 GiB and
# reads 1 GiB; of thirty queued jobs exactly two are placed (the 2nd is tested at 20 s against
# 50 GiB, the reading's 0.15 GiB left there and its own 50 GiB, which fit; the 3rd against
# 2 x 50 GiB, which do not), the 3rd is refused as `memory-curve` at offset 20 000 ms with its own
# 50 GiB there and holds the host, and the jobs' part of the host's sum is 4 GiB for 20 s, 100 GiB
# to the 120th second and nothing after. A job that ends at 20 s, as half in ten do, leaves the
# host at the next walk with its curve, so the jobs behind wait the 20 s it takes to tell a short
# job from a long one. Catches the short runs that ended counted 0 (each job 25 GiB from 20 s: four
# placed, which count 200 GiB once they outlive the short runs) and the long runs' peak charged
# from the first second.
def test_jobs_of_a_class_with_half_its_runs_long_are_charged_the_long_runs_past_the_short_ones_end() raises:
    var room = 101 * GIB
    var h = _host_a(room, USED)
    _teach_build(h.engine, _long_five())
    var walked = _walk(h, _builds(h.tables, 30))
    _assert_build(h, walked, room)
    var held = _sum(h.engine)
    assert_equal(held.total_at(0), 4 * GIB + USED)
    assert_true(held.peak().total <= room)


# Asserts how many runs are long does not dilute what a job is charged past the short runs' end:
# with nine short runs and one long one taught, a queued job of the class is tested, as it is
# added once placed, by 2 GiB for 20 s and the long run's 50 GiB for the 100 s after (the one run
# still running there), as with five long runs in ten. Host `a` is held to 101 GiB and reads
# 1 GiB; of fifteen queued jobs two are placed and the 3rd is refused as `memory-curve` at offset
# 20 000 ms with its own 50 GiB; the jobs' part of the sum is 4 GiB for 20 s, 100 GiB to the 120th
# second and nothing after. Catches the long run's figure diluted by the nine short runs that
# ended (a tenth of it, 5 GiB, so all fifteen placed and none refused), and a long run ignored
# (2 GiB for the job's life).
def test_a_job_of_a_class_with_one_long_run_in_ten_is_charged_the_long_run_past_the_short_ones_end() raises:
    var room = 101 * GIB
    var h = _host_a(room, USED)
    _teach_build(h.engine, _one_long())
    var walked = _walk(h, _builds(h.tables, 15))
    _assert_build(h, walked, room)


def main() raises:
    test_compiles_with_late_peaks_leave_room_before_their_peak_and_none_at_it()
    test_two_compiles_whose_peaks_would_meet_are_never_placed_together_past_memory()
    test_a_job_partway_into_a_point_is_charged_exactly_and_a_late_one_is_not_netted()
    test_jobs_of_a_class_with_half_its_runs_long_are_charged_the_long_runs_past_the_short_ones_end()
    test_a_job_of_a_class_with_one_long_run_in_ten_is_charged_the_long_run_past_the_short_ones_end()
    print("test_memory_slots: PASS")
