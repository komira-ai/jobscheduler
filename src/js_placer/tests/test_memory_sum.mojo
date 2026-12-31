# =============================================================================
# test_memory_sum.mojo: the memory sum's terms: what each live job adds to its
# host's sum (its class's curve read from the age it is at, or its flat figure for
# as long as it runs when its classes have kept no run or it has outlived every
# run, corrected by its own fresh report), what the host's reading adds beside
# them, and what a queued job is tested by from age 0.
#
# The port of crates/js-sched-placer/src/memory_sum_tests.rs. They are read from the
# sum a walk keeps of a host with a fresh reading (the rig's capped hosts). Every
# walk is a whole walk over open hosts at a farm time the test sets, two half-lives
# after the store's clock starts; a run that ends within a few minutes before the
# walk weighs 1, and one that ended a half-life before weighs a half. A class's runs
# are one second a point of memory in MiB, so a term is exact to the second.
#
# Differences from Rust:
#
#   - The rig is local: `_world` (hosts `a` and `b`, host `a` named for memory),
#     `_live`, `_hear`, `_report`, `_walk`, `_sum_of`, `_place`.
#   - A series of a class is a `List[UInt32]`; a list of series a
#     `List[List[UInt32]]`.
#   - `peak_run` is `_peak_run`, built from the helpers of testing_sizes.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationId, AllocationRecord, Booked, Capacity, JobId, JobRecord, Needs
from js_placer.curve_room_book import Ended, LiveJob
from js_placer.engine import Engine, Settings
from js_placer.engine_hosts import heard, host_up
from js_placer.engine_memory import jobs_memory_heard, live_memory, queued_memory
from js_placer.engine_predict import take_refused
from js_placer.engine_walk import walk_jobs
from js_placer.memory_charge import HostCharge
from js_placer.memory_room import FOR_LIFE_MS
from js_placer.room import OpenHost, Room
from js_placer.sizes_class import Curves
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_curves import memory_run_at, queued_of, run_booking
from js_placer.testing_engine import capped_shape
from js_placer.testing_memory import (
    World,
    assert_list,
    bytes_list,
    held_mib,
    joined,
    ms_list,
    naming,
    names_of,
    running,
)
from js_placer.testing_sizes import booked as booking, exited, needs, of_class, ran_for
from js_sched import RefusalKind
from js_sched.ordered import OrderedMap
from js_sizing import GIB, HALF_LIFE_MS, JobCurve, Key, MIB, faded
from js_types import HostId, Resources
from js_types.sched.usage import NodeLoad

comptime NOW_MS: UInt64 = 2 * HALF_LIFE_MS
"""The farm time of the walks, in milliseconds: two half-lives."""
comptime BIG: UInt64 = 256 * GIB
comptime ROOM: UInt64 = 20 * GIB


def _world(curves: Curves) raises -> World:
    var settings = Settings()
    settings.curves = curves
    var engine = Engine.build(settings^, at(0)).with_curve_settings(naming(names_of("a")))
    host_up(engine, host("a"), capped_shape(88_000, BIG), at(0))
    host_up(engine, host("b"), capped_shape(88_000, BIG), at(0))
    return World(engine^, Tables())


# Teaches the engine's history a run `id` of `class_` whose memory series is `points`
# MiB, `every` seconds a point, ending at `end_ms` on the clock of the history (the
# run is made in a store of its own, so that its end is exactly `end_ms` whatever the
# runs before it did). The shared store `tables` is moved on to `end_ms`.
def _teach(
    mut engine: Engine, tables: Tables, id: String, class_: String, every: UInt32, points: List[UInt32], end_ms: UInt64
) raises:
    var secs = UInt64(len(points)) * UInt64(every)
    var own = Tables()
    own.set_ms(end_ms - secs * 1_000)
    tables.set_ms(end_ms)
    var job = memory_run_at(own, id, class_, every, points)
    assert_true(observe(engine.sizes, job, run_booking()), id)


# Teaches `class_` one run of each of `series`, a second a point, each ending a second
# after the one before and the last a second before NOW_MS: the runs end within one
# step of the weight's decay (a 64th of the half-life, 337.5 s), so they all weigh the
# same and a figure that is a mean of the runs is the plain mean.
def _teach_all(mut engine: Engine, tables: Tables, class_: String, series: List[List[UInt32]]) raises:
    var count = UInt64(len(series))
    for n in range(len(series)):
        var id = class_ + "-" + String(n)
        var end_ms = NOW_MS - (count - UInt64(n)) * 1_000
        _teach(engine, tables, id, class_, 1, series[n], end_ms)


def _same_series(count: Int, points: List[UInt32]) -> List[List[UInt32]]:
    var out = List[List[UInt32]]()
    for _ in range(count):
        out.append(points.copy())
    return out^


# The job `name` booking `flat` of memory, live on `on` as the pass holds it: of the
# class of `class_` (none: it named its memory) and `age_ms` old at NOW_MS.
def _live(
    mut engine: Engine, on: String, name: String, class_: Optional[JobRecord], flat: UInt64, age_ms: UInt64
) raises -> Booked:
    return running(engine, on, name, class_, flat, Optional[UInt64](age_ms), NOW_MS)


def _hear(mut engine: Engine, on: String, used: UInt64, at_ms: UInt64) raises:
    # Host `on` is heard at `at_ms` with a reading that shows `used` bytes in use.
    var reading = NodeLoad.default()
    reading.seq = at_ms
    reading.mono_usec = at_ms * 1_000
    reading.memory_working_set_bytes = used
    heard(engine, host(on), Optional[NodeLoad](reading^), at(at_ms))


def _report(mut engine: Engine, on: String, jobs: List[Tuple[String, UInt64]]) raises:
    # Host `on`'s agent reports, 1 s before NOW_MS, that each of `jobs` holds its bytes.
    var held = OrderedMap[String, UInt64]()
    for job in jobs:
        held.insert(job[0], job[1])
    jobs_memory_heard(engine, host(on), held, at(NOW_MS - 1_000))


def _reports(name: String, bytes: UInt64) -> List[Tuple[String, UInt64]]:
    var out = List[Tuple[String, UInt64]]()
    out.append(Tuple[String, UInt64](name, bytes))
    return out^


def _open(names: List[String]) raises -> OrderedMap[HostId, OpenHost]:
    # The hosts `names`, each held to ROOM.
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


def _ab() -> List[String]:
    var out = List[String]()
    out.append("a")
    out.append("b")
    return out^


def _walk(mut engine: Engine, queued: List[JobRecord]) raises:
    # Walks `queued` over `a` and `b` at NOW_MS, each held to ROOM.
    var open = _open(_ab())
    engine.set_room(Room.of(open, List[AllocationRecord]()))
    _ = walk_jobs(engine, queued, open, at(NOW_MS))


def _sum_of(mut engine: Engine, on: String) raises -> HostCharge:
    # Walks no job over `a` and `b` at NOW_MS, to build their sums: the sum of host `on`.
    _walk(engine, List[JobRecord]())
    return engine.remaining.charges.get(host(on)).value().copy()


def _term_of(charge: HostCharge, job: String, offsets_ms: List[UInt64]) raises -> List[UInt64]:
    # What `job`'s term in `charge` is at each of `offsets_ms` ahead.
    var id = JobId.parse(job)
    var out = List[UInt64]()
    for ms in offsets_ms:
        out.append(charge.job_at(id, ms).value())
    return out^


def _mib(count: UInt64) -> UInt64:
    return count * MIB


def _mibs(*counts: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for c in counts:
        out.append(c * MIB)
    return out^


def _named(tables: Tables, id: String, memory: UInt64) raises -> JobRecord:
    # A queued job `id` of the tables that names `memory` bytes.
    var needs_ = Needs.shape(Resources.new(1_000, memory, 0, Optional[String]()))
    return tables.submit_with(id, spec_of(needs_, 600))


def _place(mut engine: Engine, queued: List[JobRecord], limit: UInt64) raises -> List[String]:
    # A walk of `queued` over host `a` alone, held to `limit`, at NOW_MS: each placement as `job@host`.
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


def _jobs_part(charge: HostCharge, ms: UInt64) raises -> UInt64:
    # What the jobs and the leases of `charge` alone hold `ms` ahead: its total less the readings' correction.
    var total = Int128(charge.total_at(ms)) - Int128(charge.correction_at(ms))
    if total < 0:
        raise Error("the jobs' part is below 0")
    return UInt64(total)


def _jobs_of(a: JobRecord, b: JobRecord, c: JobRecord) -> List[JobRecord]:
    var out = List[JobRecord]()
    out.append(a.copy())
    out.append(b.copy())
    out.append(c.copy())
    return out^


# Asserts two running jobs are summed at their own ages: four runs of `rise` hold 1000
# MiB for 10 s and then 3000 MiB for 10 s, a job of the class that started at the walk
# is charged what the runs held at each age ahead, 1000 MiB for 10 s and 3000 MiB for
# 10, and nothing after (the growth to 3000 MiB is charged at the second it is made
# in), and a job of it 10 s old, on the same host, 3000 MiB for 10 s. The host's sum,
# with a reading of 3000 MiB (the older job's, which started before it), is 4000 MiB
# for 10 s, 3000 MiB for 10 and nothing after, and the reading nets the older job alone
# (the new one started after it). Catches a margin on a term (`x1.2 + 128 MiB`: 3728
# MiB), a class's later peak charged from the first second (3000 MiB for 10 s), two
# jobs charged at one age, and a charge kept after the runs ended.
def test_two_running_jobs_are_charged_exactly_their_curves_at_their_own_ages() raises:
    var w = _world(Curves.Shadow)
    var rise = joined(held_mib(10, 1000), held_mib(10, 3000))
    _teach_all(w.engine, w.tables, "rise", _same_series(4, rise))
    var model = queued_of(w.tables, "rise-model", "rise")
    _ = _live(w.engine, "a", "rise-new", Optional[JobRecord](model.copy()), 8 * GIB, 0)
    _ = _live(w.engine, "a", "rise-ten", Optional[JobRecord](model^), 8 * GIB, 10_000)
    _hear(w.engine, "a", _mib(3000), NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = _sum_of(w.engine, "a")
    var offsets = ms_list(0, 9_999, 10_000, 19_999, 20_000)
    assert_list(_term_of(held, "rise-new", offsets), _mibs(1000, 1000, 3000, 3000, 0), "new")
    assert_list(_term_of(held, "rise-ten", offsets), _mibs(3000, 3000, 0, 0, 0), "ten")
    var all = List[UInt64]()
    for ms in offsets:
        all.append(held.total_at(ms))
    assert_list(all, _mibs(4000, 4000, 3000, 3000, 0), "all")
    assert_equal(held.correction_at(0), 0)


# Asserts a class-mate's higher report does not raise another job's term: the class
# `steady` holds 1 GiB for 20 s in each of its four runs; a job of it 10 s old runs on
# `a`, and one 200 s old (past every run) runs on `b` and reports holding 50 GiB. The
# job on `a` is 1 GiB for 10 s and nothing after; the job on `b` is its own report, 50
# GiB, now. Catches a class live floor, which would charge the job on `a` the 50 GiB.
def test_a_class_mate_s_higher_report_does_not_raise_another_job_s_term() raises:
    var w = _world(Curves.Shadow)
    _teach_all(w.engine, w.tables, "steady", _same_series(4, held_mib(20, 1024)))
    var model = queued_of(w.tables, "steady-model", "steady")
    _ = _live(w.engine, "a", "young", Optional[JobRecord](model.copy()), 2 * GIB, 10_000)
    _ = _live(w.engine, "b", "old", Optional[JobRecord](model^), 2 * GIB, 200_000)
    _report(w.engine, "b", _reports("old", 50 * GIB))
    _hear(w.engine, "a", GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", 51 * GIB, NOW_MS - 1_000)
    var on_a = _sum_of(w.engine, "a")
    assert_list(_term_of(on_a, "young", ms_list(0, 9_999, 10_000)), bytes_list(GIB, GIB, 0))
    var on_b = _sum_of(w.engine, "b")
    assert_list(_term_of(on_b, "old", ms_list(0)), bytes_list(50 * GIB))


struct _Corrected(Movable):
    var terms: List[UInt64]
    var total: UInt64

    def __init__(out self, var terms: List[UInt64], total: UInt64):
        self.terms = terms^
        self.total = total


def _corrected(bytes: UInt64) raises -> _Corrected:
    var w = _world(Curves.Shadow)
    _teach_all(w.engine, w.tables, "flat", _same_series(4, held_mib(60, 1000)))
    var model = queued_of(w.tables, "flat-model", "flat")
    _ = _live(w.engine, "a", "above", Optional[JobRecord](model^), 2 * GIB, 10_000)
    _report(w.engine, "a", _reports("above", bytes))
    _hear(w.engine, "a", 2 * GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = _sum_of(w.engine, "a")
    var offsets = ms_list(0, 2_000, 20_000, 49_999, 50_000, 61_999, 62_000)
    return _Corrected(_term_of(held, "above", offsets), held.total_at(0))


def _owed(ms: UInt64, delta: Int64) -> UInt64:
    return UInt64(Int64(_mib(1000)) + faded(delta, ms))


# Asserts a job's fresh report replaces its figure now and fades over 62 s, above or
# below its curve: four runs of `flat` hold 1000 MiB for 60 s, and a job of it 10 s old
# (1000 MiB for 50 s) reports 1100 MiB. Its term is 1100 MiB now and 1000 MiB plus the
# 100 MiB faded after, the correction outliving the curve's end at 50 s until 62 s; a
# report of 900 MiB lowers it the same way (900 MiB now, 1000 MiB less 100 MiB faded
# after). The host term is the reading less the reports, so the sum at offset 0 is the
# reading in each case. Catches a report not taken (1000 MiB), one carried as a floor
# under the curve (the larger of the two, so a lower report changes nothing), a margin,
# which would charge 1328 MiB whatever it reports, and a report that does not fade.
def test_a_job_s_report_replaces_its_figure_now_and_fades_over_62_s() raises:
    var plus = Int64(_mib(100))
    var above = _corrected(_mib(1100))
    var expected = bytes_list(
        _mib(1100),
        _owed(2_000, plus),
        _owed(20_000, plus),
        _owed(49_999, plus),
        UInt64(faded(plus, 50_000)),
        UInt64(faded(plus, 61_999)),
        0,
    )
    assert_list(above.terms, expected, "above")
    assert_equal(above.total, 2 * GIB)
    var below = _corrected(_mib(900))
    assert_equal(below.terms[0], _mib(900))
    assert_equal(below.terms[1], _owed(2_000, -plus))
    assert_equal(below.terms[3], _owed(49_999, -plus))
    assert_equal(below.terms[6], UInt64(0))
    assert_equal(below.total, 2 * GIB)


# Asserts a report is a correction of the curve: two runs of `mixed` hold 1 GiB for 20 s
# and two for 60 s, and a job of it 10 s old reports 3 GiB. Its term is the 3 GiB now,
# then its curve (1 GiB to the last run's end at its age 60 s: the runs still running
# hold 1 GiB at every point) plus the 2 GiB faded, and nothing from 62 s. Catches a
# report charged as the larger of the report and the curve, a curve diluted by the ended
# runs once the 20 s runs end (512 MiB), and a report charged at every offset.
def test_a_report_is_a_correction_of_the_curve_not_a_floor_under_it() raises:
    var w = _world(Curves.Shadow)
    var short = held_mib(20, 1024)
    var long = held_mib(60, 1024)
    var series = List[List[UInt32]]()
    series.append(short.copy())
    series.append(long.copy())
    series.append(short.copy())
    series.append(long.copy())
    _teach_all(w.engine, w.tables, "mixed", series)
    var model = queued_of(w.tables, "mixed-model", "mixed")
    _ = _live(w.engine, "a", "holder", Optional[JobRecord](model^), 2 * GIB, 10_000)
    _report(w.engine, "a", _reports("holder", 3 * GIB))
    _hear(w.engine, "a", 3 * GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = _sum_of(w.engine, "a")
    var two = Int64(2 * GIB)
    var expected = bytes_list(
        3 * GIB,
        GIB + UInt64(faded(two, 9_999)),
        GIB + UInt64(faded(two, 10_000)),
        GIB + UInt64(faded(two, 49_999)),
        UInt64(faded(two, 50_000)),
        0,
    )
    assert_list(_term_of(held, "holder", ms_list(0, 9_999, 10_000, 49_999, 50_000, 62_000)), expected)


# Asserts a class with two kept runs is charged their weighted mean, not the larger: one
# run of `pair` held 4000 MiB for 20 s and ended a half-life and a few seconds before the
# walk, so it weighs a half (a weight steps by a 64th of a half-life, so ending exactly a
# half-life before could weigh a little more); the other held 1000 MiB for 20 s and ended
# at the walk. A job of the class that started at the walk is charged (4000 / 2 + 1000) /
# 1.5 = 2000 MiB for 20 s and nothing after. Catches a percentile of the runs (the larger
# one) and runs counted alike whatever their age (2500 MiB).
def test_a_class_with_two_kept_runs_is_charged_their_weighted_mean_not_the_larger() raises:
    var w = _world(Curves.Shadow)
    var old = held_mib(20, 4000)
    var new = held_mib(20, 1000)
    var end = HALF_LIFE_MS - 10_000
    _teach(w.engine, w.tables, "pair-0", "pair", 1, old, end)
    _teach(w.engine, w.tables, "pair-1", "pair", 1, new, NOW_MS)
    var model = queued_of(w.tables, "pair-model", "pair")
    _ = _live(w.engine, "a", "pair-new", Optional[JobRecord](model^), 8 * GIB, 0)
    _hear(w.engine, "a", GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = _sum_of(w.engine, "a")
    assert_list(_term_of(held, "pair-new", ms_list(0, 19_999, 20_000)), _mibs(2000, 2000, 0))


# Asserts the population of a job's curve: two runs of `ends` hold 1200 MiB for 10 s and
# two for 40 s. A job that started at the walk (on `a`) is charged, at each moment, the mean
# of the runs still running then: 1200 MiB for 10 s, then the long runs' 1200 MiB to 40 s
# (the two that ended are left out, not counted 0) and nothing after; a job 20 s old (on
# `b`) is charged the long runs' 1200 MiB until they end, 20 s on, and nothing after.
# Catches an ended run counted 0 (600 MiB from 10 s on `a`), a charge kept after the runs
# ended, and a run short of the job's age counted 0 in its curve (600 MiB at the start on
# `b`).
def test_an_ended_run_is_left_out_of_the_points_past_its_end() raises:
    var w = _world(Curves.Shadow)
    var short = held_mib(10, 1200)
    var long = held_mib(40, 1200)
    var series = List[List[UInt32]]()
    series.append(short.copy())
    series.append(long.copy())
    series.append(short.copy())
    series.append(long.copy())
    _teach_all(w.engine, w.tables, "ends", series)
    var model = queued_of(w.tables, "ends-model", "ends")
    _ = _live(w.engine, "a", "ends-new", Optional[JobRecord](model.copy()), 8 * GIB, 0)
    _ = _live(w.engine, "b", "ends-old", Optional[JobRecord](model^), 8 * GIB, 20_000)
    _hear(w.engine, "a", GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    var young = _sum_of(w.engine, "a")
    assert_list(_term_of(young, "ends-new", ms_list(0, 9_999, 10_000, 39_999, 40_000)), _mibs(1200, 1200, 1200, 1200, 0))
    var older = _sum_of(w.engine, "b")
    assert_list(_term_of(older, "ends-old", ms_list(0, 19_999, 20_000)), _mibs(1200, 1200, 0))


def _peak_run(mut tables: Tables, id: String, class_: String, peak: UInt64) raises -> JobRecord:
    # A run of `class_` that recorded no series and peaked at `peak` over ten seconds.
    var end = exited(0, peak, 10_000_000_000)
    var spec = of_class(class_, needs(0, 0))
    return ran_for(tables, id, Optional[String](), spec^, booking(2_000, 16 * GIB), end^, 10_000_000_000)


# Asserts a class with no kept run whose runs measured their peaks is the most they
# measured for as long as the job runs: the class `plain` records no memory series, so it
# keeps no memory run, and its three runs peaked at 1, 2 and 6 GiB. A job of it is charged
# the largest, 6 GiB, from now to the end of its life (at 0, just before 62 s and at 62 s),
# not their mean (3 GiB), its flat booking (7.5 GiB), a margin on the peak, a cold figure or
# nothing once 62 s have passed. Catches each of those.
def test_a_class_with_no_kept_run_is_the_most_of_its_peaks_for_its_life() raises:
    var w = _world(Curves.Shadow)
    var peaks = bytes_list(GIB, 2 * GIB, 6 * GIB)
    for n in range(len(peaks)):
        var job = _peak_run(w.tables, "plain-" + String(n), "plain", peaks[n])
        assert_true(observe(w.engine.sizes, job, booking(2_000, 16 * GIB)), String(n))
    var model = queued_of(w.tables, "plain-model", "plain")
    var flat = 30 * 256 * MIB
    _ = _live(w.engine, "a", "plain-run", Optional[JobRecord](model^), flat, 10_000)
    _hear(w.engine, "a", GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = _sum_of(w.engine, "a")
    var offsets = ms_list(0, 61_999, 62_000, 10_000_000_000)
    assert_list(_term_of(held, "plain-run", offsets), bytes_list(6 * GIB, 6 * GIB, 6 * GIB, 6 * GIB))


# Asserts a key never seen takes the server's cold memory for its life: nothing was
# taught, so the class `fresh`, its client and any fallback have no sample, and a job of
# it 10 s old on `a`, booked at the cold memory (4 GiB), is charged 4 GiB for as long as
# it runs, while a class-mate 200 s old on `b` reports holding 10 GiB and is charged its
# own report. Catches a class live floor (10 GiB on `a`) and a figure other than the cold
# memory.
def test_a_key_never_seen_takes_cold_memory_bytes_for_its_life() raises:
    var w = _world(Curves.Shadow)
    var model = queued_of(w.tables, "fresh-model", "fresh")
    _ = _live(w.engine, "a", "fresh-young", Optional[JobRecord](model.copy()), 4 * GIB, 10_000)
    _ = _live(w.engine, "b", "fresh-old", Optional[JobRecord](model^), 4 * GIB, 200_000)
    _report(w.engine, "b", _reports("fresh-old", 10 * GIB))
    _hear(w.engine, "a", GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", 11 * GIB, NOW_MS - 1_000)
    var on_a = _sum_of(w.engine, "a")
    var offsets = ms_list(0, 61_999, 62_000, 10_000_000_000)
    assert_list(_term_of(on_a, "fresh-young", offsets), bytes_list(4 * GIB, 4 * GIB, 4 * GIB, 4 * GIB))
    var on_b = _sum_of(w.engine, "b")
    assert_list(_term_of(on_b, "fresh-old", ms_list(0)), bytes_list(10 * GIB))


# Asserts what the sum holds beside the jobs' curves and what a job past every kept run is
# charged: on `a`, a job of `short` (four runs of 1 GiB for 20 s) 50 s old has outlived them
# and reports 1536 MiB, so it is its flat figure, 1 GiB, corrected to its report now; a job
# that named 4 GiB and started a minute before the walk is 4 GiB for its life, corrected to
# its 5 GiB report now; a job of `short` that started at the walk is its curve, 1 GiB for 20
# s, and is not in the reading. The reading shows 10 GiB: the host term is what it shows
# beyond what the jobs it saw are predicted to hold now (1536 MiB and 5 GiB), 3.5 GiB, and
# the sum at offset 0 is the reading and the unseen job's 1 GiB: 11 GiB. At 62 s the reports
# and the reading have faded and only the named job's 4 GiB and the job past every run's
# flat 1 GiB are left, for good (5 GiB). A job past every run with no report is its flat
# figure (1 GiB) for its life on `b`. Catches a job past its runs charged nothing or only for
# 62 s, a named job that ends, a reading netted of a figure other than what the jobs are
# predicted to hold, and a job started since the reading netted from it.
def test_the_sum_holds_the_host_term_and_jobs_without_a_curve() raises:
    var w = _world(Curves.Shadow)
    _teach_all(w.engine, w.tables, "short", _same_series(4, held_mib(20, 1024)))
    var model = queued_of(w.tables, "short-model", "short")
    _ = _live(w.engine, "a", "past", Optional[JobRecord](model.copy()), 2 * GIB, 50_000)
    _ = _live(w.engine, "a", "named", Optional[JobRecord](), 4 * GIB, 60_000)
    _ = _live(w.engine, "a", "new", Optional[JobRecord](model.copy()), 2 * GIB, 0)
    _ = _live(w.engine, "b", "quiet", Optional[JobRecord](model^), 2 * GIB, 50_000)
    var reports = _reports("past", 1536 * MIB)
    reports.append(Tuple[String, UInt64](String("named"), 5 * GIB))
    _report(w.engine, "a", reports)
    _hear(w.engine, "a", 10 * GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = _sum_of(w.engine, "a")
    assert_equal(held.leases(), UInt64(0))
    assert_equal(held.limit(), ROOM)
    assert_equal(held.total_at(0), 11 * GIB)
    var plain = Int64(512 * MIB + GIB + 7 * GIB // 2)
    assert_equal(held.correction_at(0), plain)
    assert_list(_term_of(held, "past", ms_list(0)), bytes_list(1536 * MIB))
    assert_list(_term_of(held, "named", ms_list(0)), bytes_list(5 * GIB))
    assert_list(_term_of(held, "new", ms_list(0, 19_999, 20_000)), bytes_list(GIB, GIB, 0))
    assert_equal(held.total_at(62_000), 5 * GIB)
    assert_equal(held.total_at(UInt64(1) << 40), 5 * GIB)
    var on_b = _sum_of(w.engine, "b")
    for ms in ms_list(0, 61_999, 62_000, 10_000_000_000):
        assert_equal(on_b.total_at(ms), GIB)
    assert_equal(_jobs_part(on_b, 0), GIB)


# Asserts what a queued job is tested by from age 0: four runs of `rise` hold 1000 MiB for
# 10 s and then 3000 MiB for 10 s, and a queued job of `rise` is its curve from age 0 (1000
# MiB for 10 s, 3000 MiB for 10, nothing after), a job that names 6 GiB is 6 GiB for its
# life, and a job of the class `fresh` (no run of its own) is its client's mean peak, 3000
# MiB (the client's history holds the runs of `rise`), for its life rather than the 4 GiB it
# books; under `off`, which judges no memory by curve, it is nothing. Catches a queued job
# charged a margin, a named memory replaced by its class's curve, and a class with no run
# charged nothing or its booking.
def test_a_queued_job_is_tested_by_its_curve_from_age_0() raises:
    var w = _world(Curves.Shadow)
    var rise = joined(held_mib(10, 1000), held_mib(10, 3000))
    _teach_all(w.engine, w.tables, "rise", _same_series(4, rise))
    var waiting = queued_of(w.tables, "rise-waiting", "rise")
    var big = _named(w.tables, "big", 6 * GIB)
    var fresh = queued_of(w.tables, "fresh-waiting", "fresh")
    _hear(w.engine, "a", GIB, NOW_MS - 1_000)
    _hear(w.engine, "b", GIB, NOW_MS - 1_000)
    _walk(w.engine, _jobs_of(waiting, big, fresh))
    var now = at(NOW_MS)
    var by_class = queued_memory(w.engine, waiting, 8 * GIB, now)
    var got = List[UInt64]()
    for ms in ms_list(0, 9_999, 10_000, 19_999, 20_000):
        got.append(by_class.value_at(ms))
    assert_list(got, _mibs(1000, 1000, 3000, 3000, 0))
    assert_equal(by_class.end_ms(), UInt64(20_000))
    var by_name = queued_memory(w.engine, big, 6 * GIB, now)
    assert_equal(by_name.value_at(0), 6 * GIB)
    assert_equal(by_name.value_at(FOR_LIFE_MS - 1), 6 * GIB)
    var unseen = queued_memory(w.engine, fresh, 4 * GIB, now)
    assert_equal(unseen.value_at(FOR_LIFE_MS - 1), 3000 * MIB)
    assert_equal(unseen.end_ms(), FOR_LIFE_MS)

    var off = _world(Curves.Off)
    var again = queued_of(off.tables, "rise-waiting", "rise")
    assert_equal(queued_memory(off.engine, again, 8 * GIB, now).end_ms(), UInt64(0))


def _group_walked(group: Optional[UInt64]) raises -> Tuple[UInt64, UInt64]:
    var w = _world(Curves.Shadow)
    _ = _live(w.engine, "a", "keeper", Optional[JobRecord](), 0, 10_000)
    var reading = NodeLoad.default()
    reading.seq = 1
    reading.mono_usec = 1_000
    reading.memory_working_set_bytes = 3 * GIB
    reading.host_swap_used_bytes = 2 * GIB
    reading.jobs_memory_bytes = group
    heard(w.engine, host("a"), Optional[NodeLoad](reading.copy()), at(NOW_MS - 1_000))
    heard(w.engine, host("b"), Optional[NodeLoad](reading^), at(NOW_MS - 1_000))
    var held = _sum_of(w.engine, "a")
    return Tuple[UInt64, UInt64](held.total_at(0), held.total_at(62_000))


# Asserts the host's reading is what its actions group held when the agent sends it
# (`NodeLoad.jobs_memory_bytes`, swap and zswap counted once), and the non-file memory with
# the swap in use when it does not: a reading of 3 GiB of working set and 2 GiB of swap in
# use, with 7 GiB held by the group, makes the host's sum 7 GiB at offset 0 on a host whose
# one job holds nothing and ran in the reading (so the reading counts in full, not as the
# host's own memory with no job), and with no group figure 5 GiB. Catches a reading that adds
# the swap to what the group already counts (9 GiB), and one that ignores the group figure.
def test_the_reading_is_what_the_actions_group_held_and_falls_back_to_working_set_and_swap() raises:
    var with_group = _group_walked(Optional[UInt64](7 * GIB))
    assert_equal(with_group[0], 7 * GIB)
    assert_equal(with_group[1], UInt64(0))
    var without = _group_walked(Optional[UInt64]())
    assert_equal(without[0], 5 * GIB)
    assert_equal(without[1], UInt64(0))


# Asserts a mixed class's curve at the placer: nine runs of `mixed` hold 1000 MiB for 10 s
# and one holds it for 40 s. A job that started at the walk is, at each moment, the mean of
# the runs still running then: 1000 MiB for 40 s (the ended runs are left out, not counted
# 0); a job 20 s old is the long run, 1000 MiB for 20 s. On a host held to 2200 MiB that runs
# one of the older job (the reading, 1000 MiB, shows it), the first queued job is placed (2000
# MiB for 20 s, then 1000 to 40 s: the host's sum after) and the second is refused as
# `memory-curve` at offset 0 with 2000 MiB counted and its 1000 MiB new. Catches a young job
# charged a tenth of the long run after the short runs end (100 MiB), which rises to the long
# run's 1000 MiB once the job is older than them.
def test_nine_short_runs_and_one_long_run_charge_a_young_and_an_older_job_the_runs_still_running() raises:
    var w = _world(Curves.On)
    var series = _same_series(9, held_mib(10, 1000))
    series.append(held_mib(40, 1000))
    _teach_all(w.engine, w.tables, "mixed", series)
    var model = queued_of(w.tables, "mixed-model", "mixed")
    _ = _live(w.engine, "a", "mixed-old", Optional[JobRecord](model^), 8 * GIB, 20_000)
    _hear(w.engine, "a", _mib(1000), NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "q-1", "mixed"))
    queued.append(queued_of(w.tables, "q-2", "mixed"))
    var placed = _place(w.engine, queued, _mib(2200))
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "q-1@a")
    var held = w.engine.remaining.charges.get(host("a")).value().copy()
    assert_list(_term_of(held, "mixed-old", ms_list(0, 19_999, 20_000)), _mibs(1000, 1000, 0))
    var young = _term_of(held, "q-1", ms_list(0, 9_999, 10_000, 39_999, 40_000))
    assert_equal(young[0], _mib(1000))
    assert_equal(young[1], _mib(1000))
    assert_equal(young[4], UInt64(0))
    assert_equal(young[2], _mib(1000))
    assert_equal(young[3], _mib(1000))
    var totals = List[UInt64]()
    for ms in ms_list(0, 9_999, 10_000, 19_999, 20_000, 39_999, 40_000):
        totals.append(held.total_at(ms))
    assert_equal(totals[0], _mib(2000))
    assert_equal(totals[1], _mib(2000))
    assert_equal(totals[2], _mib(1000) + young[2])
    assert_equal(totals[3], totals[2])
    assert_equal(totals[4], young[2])
    assert_equal(totals[5], young[2])
    assert_equal(totals[6], UInt64(0))
    var refused = take_refused(w.engine)
    var latest = refused.latest(host("a"), RefusalKind.MemoryCurve).value().copy()
    assert_equal(String(latest.job.as_str()), "q-2")
    assert_equal(latest.refusal.counted, _mib(2000))
    assert_equal(latest.refusal.new, _mib(1000))
    assert_equal(latest.refusal.limit, _mib(2200))


# Asserts a point where the new job's term is 0 does not refuse, even where the host's sum is
# over the limit: a host held to 20 GiB, running a job of `steady` 10 s old, is read at 24 GiB,
# so its sum is 24 GiB at offset 0 (the 23 GiB beyond the job fading over 62 s). A queued job
# of `gap`, whose four runs hold 0 for 2 s and then 1 GiB to 20 s, is placed: its first point,
# 0 over the full host, is not tested, and its 1 GiB from 2 s on (the host's sum, 18.48 GiB at
# most, fits it). Catches a fit that refuses a job for the memory it does not hold, and a job
# whose term is 0 at a point left out of the curve.
def test_a_point_where_the_new_term_is_zero_does_not_refuse() raises:
    var w = _world(Curves.On)
    _teach_all(w.engine, w.tables, "steady", _same_series(4, held_mib(20, 1024)))
    var gap = joined(held_mib(2, 0), held_mib(18, 1024))
    _teach_all(w.engine, w.tables, "gap", _same_series(4, gap))
    var model = queued_of(w.tables, "steady-model", "steady")
    _ = _live(w.engine, "a", "holder", Optional[JobRecord](model^), 2 * GIB, 10_000)
    _hear(w.engine, "a", 24 * GIB, NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "gap-1", "gap"))
    var placed = _place(w.engine, queued, 20 * GIB)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "gap-1@a")
    var held = w.engine.remaining.charges.get(host("a")).value().copy()
    assert_equal(held.total_at(0), 25 * GIB - GIB)
    assert_list(_term_of(held, "gap-1", ms_list(0, 1_999, 2_000)), bytes_list(0, 0, GIB))
    assert_false(Bool(take_refused(w.engine).latest(host("a"), RefusalKind.MemoryCurve)))


def _live_job(keys: Optional[MeanKeys]) raises -> LiveJob:
    var bits = List[UInt8]()
    for _ in range(16):
        bits.append(7)
    return LiveJob(
        AllocationId.from_bits(bits),
        host("a"),
        1_000,
        8 * GIB,
        Optional[MeanKeys](),
        Optional[Key](),
        keys.copy(),
        Optional[UInt64](NOW_MS - 10_000),
        Optional[Ended](),
    )


# Asserts what a job is before any walk has told the engine the hosts' bounds (it reads no
# class curve until then): a job that is live is its booking for its life, and so is a queued
# one, whose class has four runs of 1000 MiB; a job that named its memory is its booking for
# its life, and a live one whose record is not read yet too. Catches a class's curve read
# before the bounds that cap it are known, and a job that is nothing for want of them.
def test_before_the_hosts_bounds_are_known_a_job_is_its_booking_for_its_life() raises:
    var w = _world(Curves.On)
    _teach_all(w.engine, w.tables, "flat", _same_series(4, held_mib(20, 1000)))
    var model = queued_of(w.tables, "flat-model", "flat")
    var now = at(NOW_MS)
    var queued = queued_memory(w.engine, model, 8 * GIB, now)
    assert_true(queued == JobCurve.held(8 * GIB, FOR_LIFE_MS))
    var held_live = _live_job(Optional[MeanKeys](mean_keys_of(model)))
    var by_booking = live_memory(w.engine, held_live, 10_000, now)
    assert_true(by_booking == JobCurve.held(8 * GIB, FOR_LIFE_MS))
    var unread = live_memory(w.engine, _live_job(Optional[MeanKeys]()), 10_000, now)
    assert_true(unread == JobCurve.held(8 * GIB, FOR_LIFE_MS))


# Asserts a job that names its memory on a judged host: a queued job that names 2 GiB is
# placed on `a`, whose reading shows 1 GiB in use, and adds those 2 GiB to the host's sum for
# its life (it has no class to charge it by, so its curve from age 0 is its booking, flat),
# beside the host term, which fades over 62 s; `a` holds a job of nothing that ran in the
# reading, so the reading counts in full. Catches a named memory charged by the class its job
# belongs to, and one that ends with a curve.
def test_a_job_that_names_its_memory_is_counted_at_what_it_names_for_its_life() raises:
    var w = _world(Curves.On)
    _ = _live(w.engine, "a", "keeper", Optional[JobRecord](), 0, 10_000)
    _hear(w.engine, "a", GIB, NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(_named(w.tables, "n-1", 2 * GIB))
    var placed = _place(w.engine, queued, ROOM)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "n-1@a")
    var held = w.engine.remaining.charges.get(host("a")).value().copy()
    var offsets = ms_list(0, 61_999, 62_000, 10_000_000_000)
    var totals = List[UInt64]()
    for ms in offsets:
        totals.append(held.total_at(ms))
    assert_equal(totals[0], 3 * GIB)
    assert_equal(totals[1], 2 * GIB + UInt64(faded(Int64(GIB), 61_999)))
    assert_equal(totals[2], 2 * GIB)
    assert_equal(totals[3], 2 * GIB)
    assert_list(_term_of(held, "n-1", offsets), bytes_list(2 * GIB, 2 * GIB, 2 * GIB, 2 * GIB))


# Asserts a job whose memory is all a host's room is placed on a host with no job running
# whose reading shows only the host's own memory: `a`, held to 20 GiB, is read at 4 GiB of the
# whole host's non-file memory (no figure of its jobs' group, as a Mac's agent sends it) with
# nothing on it; its sum is 0 now, with no correction, and a job that names the 20 GiB is
# placed there with no `memory-curve` refusal. Catches an idle host's own memory counted in its
# sum as a reading correction, which refused the job with 4 GiB counted on every pass.
def test_a_job_that_names_all_the_room_is_placed_on_a_host_whose_reading_saw_no_job() raises:
    var w = _world(Curves.On)
    _hear(w.engine, "a", 4 * GIB, NOW_MS - 1_000)
    var idle = _sum_of(w.engine, "a")
    assert_equal(idle.total_at(0), UInt64(0))
    assert_equal(idle.correction_at(0), 0)
    var queued = List[JobRecord]()
    queued.append(_named(w.tables, "all", ROOM))
    var placed = _place(w.engine, queued, ROOM)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "all@a")
    assert_false(Bool(take_refused(w.engine).latest(host("a"), RefusalKind.MemoryCurve)))


# Asserts a job's own report still corrects its term when the host's reading saw no job: on
# `a`, read at 4 GiB a second before the walk, a job that names 1 GiB started at the walk (after
# the reading) and its agent reports it holding 3 GiB. Its term now is the report, 3 GiB, the
# correction now is its +2 GiB, and the sum now is those 3 GiB: the reading, which saw no job,
# adds nothing. Catches a reading that saw no job counted on top of the jobs (7 GiB), and a
# report dropped with the host term (1 GiB).
def test_a_job_s_report_corrects_its_term_when_the_reading_saw_no_job() raises:
    var w = _world(Curves.On)
    _ = _live(w.engine, "a", "late", Optional[JobRecord](), GIB, 0)
    _report(w.engine, "a", _reports("late", 3 * GIB))
    _hear(w.engine, "a", 4 * GIB, NOW_MS - 1_000)
    var held = _sum_of(w.engine, "a")
    assert_list(_term_of(held, "late", ms_list(0)), bytes_list(3 * GIB))
    assert_equal(held.correction_at(0), Int64(2 * GIB))
    assert_equal(held.total_at(0), 3 * GIB)


# Asserts a reading that saw a job keeps all it shows beyond the jobs: on `a`, a job that names
# 1 GiB, started 10 s before the walk, is in the reading of 5 GiB a second before it, so the host
# term is +4 GiB and the sum now is 5 GiB, and a job that names 16 GiB is refused as
# `memory-curve` with 5 GiB counted against the room of 20 GiB, while one of 15 GiB is placed.
# Catches the host term dropped once a job is in the reading, which would take away the sum's
# cover for jobs that use more than they are charged.
def test_a_reading_that_saw_a_job_keeps_all_it_shows_beyond_the_jobs() raises:
    for trial in range(2):
        var gib = UInt64(15) if trial == 0 else UInt64(16)
        var fits = trial == 0
        var w = _world(Curves.On)
        _ = _live(w.engine, "a", "seen", Optional[JobRecord](), GIB, 10_000)
        _hear(w.engine, "a", 5 * GIB, NOW_MS - 1_000)
        var queued = List[JobRecord]()
        queued.append(_named(w.tables, "next", gib * GIB))
        var placed = _place(w.engine, queued, ROOM)
        assert_equal(len(placed) == 1, fits, String(gib) + " GiB")
        var latest = take_refused(w.engine).latest(host("a"), RefusalKind.MemoryCurve)
        if fits:
            assert_false(Bool(latest), String(gib) + " GiB")
        else:
            assert_true(Bool(latest), String(gib) + " GiB")
            assert_equal(latest.value().refusal.counted, 5 * GIB)
            assert_equal(latest.value().refusal.new, gib * GIB)
            assert_equal(latest.value().refusal.limit, ROOM)


def main() raises:
    test_two_running_jobs_are_charged_exactly_their_curves_at_their_own_ages()
    test_a_class_mate_s_higher_report_does_not_raise_another_job_s_term()
    test_a_job_s_report_replaces_its_figure_now_and_fades_over_62_s()
    test_a_report_is_a_correction_of_the_curve_not_a_floor_under_it()
    test_a_class_with_two_kept_runs_is_charged_their_weighted_mean_not_the_larger()
    test_an_ended_run_is_left_out_of_the_points_past_its_end()
    test_a_class_with_no_kept_run_is_the_most_of_its_peaks_for_its_life()
    test_a_key_never_seen_takes_cold_memory_bytes_for_its_life()
    test_the_sum_holds_the_host_term_and_jobs_without_a_curve()
    test_a_queued_job_is_tested_by_its_curve_from_age_0()
    test_the_reading_is_what_the_actions_group_held_and_falls_back_to_working_set_and_swap()
    test_nine_short_runs_and_one_long_run_charge_a_young_and_an_older_job_the_runs_still_running()
    test_a_point_where_the_new_term_is_zero_does_not_refuse()
    test_before_the_hosts_bounds_are_known_a_job_is_its_booking_for_its_life()
    test_a_job_that_names_its_memory_is_counted_at_what_it_names_for_its_life()
    test_a_job_that_names_all_the_room_is_placed_on_a_host_whose_reading_saw_no_job()
    test_a_job_s_report_corrects_its_term_when_the_reading_saw_no_job()
    test_a_reading_that_saw_a_job_keeps_all_it_shows_beyond_the_jobs()
    print("test_memory_sum: PASS")
