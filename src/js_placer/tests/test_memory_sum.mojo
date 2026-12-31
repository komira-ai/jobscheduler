# =============================================================================
# test_memory_sum.mojo: the memory sum's terms: what each live job adds to its
# host's sum (its class's curve read from the age it is at, or its flat figure for
# as long as it runs when its classes have kept no run or it has outlived every
# run, held at least at its own fresh report until its curve ends), what the host's reading adds beside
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
#   - The rig is js_placer.testing_memory_sum: `sum_world` (hosts `a` and `b`, host `a`
#     named for memory), `live_on`, `hear_used`, `report_held`, `walk_ab`, `sum_of`,
#     `place_on_a`.
#   - A series of a class is a `List[UInt32]`; a list of series a
#     `List[List[UInt32]]`.
#   - `peak_run` is `_peak_run`, built from the helpers of testing_sizes.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationId, JobRecord
from js_placer.curve_room_book import Ended, LiveJob
from js_placer.engine import Engine
from js_placer.engine_hosts import heard
from js_placer.engine_memory import live_memory, queued_memory
from js_placer.engine_predict import take_refused
from js_placer.memory_charge import HostCharge
from js_placer.memory_room import FOR_LIFE_MS
from js_placer.sizes_class import Curves
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of
from js_placer.testing_memory import assert_list, bytes_list, held_mib, joined, ms_list
from js_placer.testing_memory_sum import (
    NOW_MS,
    ROOM,
    hear_used,
    live_on,
    mib,
    mibs,
    named,
    place_on_a,
    report_held,
    reports_of,
    same_series,
    sum_of,
    sum_world,
    teach_all,
    teach_run,
    term_of,
    walk_ab,
)
from js_placer.testing_sizes import booked as booking, exited, needs, of_class, ran_for
from js_sched import RefusalKind
from js_sizing import GIB, HALF_LIFE_MS, JobCurve, Key, MIB, faded
from js_types.sched.usage import NodeLoad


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
    var w = sum_world(Curves.Shadow)
    var rise = joined(held_mib(10, 1000), held_mib(10, 3000))
    teach_all(w.engine, w.tables, "rise", same_series(4, rise))
    var model = queued_of(w.tables, "rise-model", "rise")
    _ = live_on(w.engine, "a", "rise-new", Optional[JobRecord](model.copy()), 8 * GIB, 0)
    _ = live_on(w.engine, "a", "rise-ten", Optional[JobRecord](model^), 8 * GIB, 10_000)
    hear_used(w.engine, "a", mib(3000), NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = sum_of(w.engine, "a")
    var offsets = ms_list(0, 9_999, 10_000, 19_999, 20_000)
    assert_list(term_of(held, "rise-new", offsets), mibs(1000, 1000, 3000, 3000, 0), "new")
    assert_list(term_of(held, "rise-ten", offsets), mibs(3000, 3000, 0, 0, 0), "ten")
    var all = List[UInt64]()
    for ms in offsets:
        all.append(held.total_at(ms))
    assert_list(all, mibs(4000, 4000, 3000, 3000, 0), "all")
    assert_equal(held.correction_at(0), 0)


# Asserts a class-mate's higher report does not raise another job's term: the class
# `steady` holds 1 GiB for 20 s in each of its four runs; a job of it 10 s old runs on
# `a`, and one 200 s old (past every run) runs on `b` and reports holding 50 GiB. The
# job on `a` is 1 GiB for 10 s and nothing after; the job on `b` is its own report, 50
# GiB, now and for its life (its flat figure is below the report). Catches a class live
# floor, which would charge the job on `a` the 50 GiB, and a report of a job past every run
# faded away after 62 s.
def test_a_class_mate_s_higher_report_does_not_raise_another_job_s_term() raises:
    var w = sum_world(Curves.Shadow)
    teach_all(w.engine, w.tables, "steady", same_series(4, held_mib(20, 1024)))
    var model = queued_of(w.tables, "steady-model", "steady")
    _ = live_on(w.engine, "a", "young", Optional[JobRecord](model.copy()), 2 * GIB, 10_000)
    _ = live_on(w.engine, "b", "old", Optional[JobRecord](model^), 2 * GIB, 200_000)
    report_held(w.engine, "b", reports_of("old", 50 * GIB))
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", 51 * GIB, NOW_MS - 1_000)
    var on_a = sum_of(w.engine, "a")
    assert_list(term_of(on_a, "young", ms_list(0, 9_999, 10_000)), bytes_list(GIB, GIB, 0))
    var on_b = sum_of(w.engine, "b")
    assert_list(
        term_of(on_b, "old", ms_list(0, 62_000, 10_000_000_000)), bytes_list(50 * GIB, 50 * GIB, 50 * GIB)
    )


struct _Reported(Movable):
    var terms: List[UInt64]
    var total: UInt64

    def __init__(out self, var terms: List[UInt64], total: UInt64):
        self.terms = terms^
        self.total = total


def _reported(bytes: UInt64) raises -> _Reported:
    var w = sum_world(Curves.Shadow)
    teach_all(w.engine, w.tables, "flat", same_series(4, held_mib(60, 1000)))
    var model = queued_of(w.tables, "flat-model", "flat")
    _ = live_on(w.engine, "a", "above", Optional[JobRecord](model^), 2 * GIB, 10_000)
    report_held(w.engine, "a", reports_of("above", bytes))
    hear_used(w.engine, "a", 2 * GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = sum_of(w.engine, "a")
    var offsets = ms_list(0, 2_000, 20_000, 49_999, 50_000, 61_999, 62_000)
    return _Reported(term_of(held, "above", offsets), held.total_at(0))


# Asserts a job's fresh report is a floor under its term until its curve ends, and never
# lowers it: four runs of `flat` hold 1000 MiB for 60 s, and a job of it 10 s old (1000 MiB
# for 50 s) reports 1100 MiB. Its term is 1100 MiB at every offset before its curve ends at
# 50 s and nothing from 50 s (at 20 s, just before 50 s, at 50 s, just before 62 s and at 62
# s); a report of 900 MiB leaves the curve, 1000 MiB for 50 s and nothing after. The host
# term is the reading (2 GiB) less the reports, so the sum at offset 0 is the reading with
# the report of 1100 MiB and 100 MiB more with the report of 900 MiB, whose term is its
# curve. Catches a report not taken (1000 MiB), a report that lowers the term (900 MiB now),
# a report faded away over 62 s, a report held past the curve's end (1100 MiB at 50 s), a
# report added to the curve (2100 MiB), and a margin, which would charge 1328 MiB whatever
# it reports.
def test_a_job_s_report_is_a_floor_under_its_term_until_its_curve_ends() raises:
    var above = _reported(mib(1100))
    assert_list(above.terms, mibs(1100, 1100, 1100, 1100, 0, 0, 0), "above")
    assert_equal(above.total, 2 * GIB)
    var below = _reported(mib(900))
    assert_list(below.terms, mibs(1000, 1000, 1000, 1000, 0, 0, 0), "below")
    assert_equal(below.total, 2 * GIB + mib(100))


# Asserts a report is held for the whole of the curve's run and is not added to the curve:
# two runs of `mixed` hold 1 GiB for 20 s and two for 60 s, and a job of it 10 s old reports
# 3 GiB. Its term is the 3 GiB at every offset up to its curve's end at 50 s (the runs still
# running hold 1 GiB at every point, to the last run's end at its age 60 s) and nothing from
# 50 s. Catches a report faded toward the curve (3 GiB falling to 1 GiB), a report added to
# the curve (4 GiB), a report held past the curve's end, and a curve diluted by the ended
# runs once the 20 s runs end (512 MiB, under the report).
def test_a_report_above_the_curve_is_held_to_the_curve_s_end_not_added_to_it() raises:
    var w = sum_world(Curves.Shadow)
    var short = held_mib(20, 1024)
    var long = held_mib(60, 1024)
    var series = List[List[UInt32]]()
    series.append(short.copy())
    series.append(long.copy())
    series.append(short.copy())
    series.append(long.copy())
    teach_all(w.engine, w.tables, "mixed", series)
    var model = queued_of(w.tables, "mixed-model", "mixed")
    _ = live_on(w.engine, "a", "holder", Optional[JobRecord](model^), 2 * GIB, 10_000)
    report_held(w.engine, "a", reports_of("holder", 3 * GIB))
    hear_used(w.engine, "a", 3 * GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = sum_of(w.engine, "a")
    var expected = bytes_list(3 * GIB, 3 * GIB, 3 * GIB, 3 * GIB, 0, 0)
    assert_list(term_of(held, "holder", ms_list(0, 9_999, 10_000, 49_999, 50_000, 62_000)), expected)


# Asserts a class with two kept runs is charged their weighted mean, not the larger: one
# run of `pair` held 4000 MiB for 20 s and ended a half-life and a few seconds before the
# walk, so it weighs a half (a weight steps by a 64th of a half-life, so ending exactly a
# half-life before could weigh a little more); the other held 1000 MiB for 20 s and ended
# at the walk. A job of the class that started at the walk is charged (4000 / 2 + 1000) /
# 1.5 = 2000 MiB for 20 s and nothing after. Catches a percentile of the runs (the larger
# one) and runs counted alike whatever their age (2500 MiB).
def test_a_class_with_two_kept_runs_is_charged_their_weighted_mean_not_the_larger() raises:
    var w = sum_world(Curves.Shadow)
    var old = held_mib(20, 4000)
    var new = held_mib(20, 1000)
    var end = HALF_LIFE_MS - 10_000
    teach_run(w.engine, w.tables, "pair-0", "pair", 1, old, end)
    teach_run(w.engine, w.tables, "pair-1", "pair", 1, new, NOW_MS)
    var model = queued_of(w.tables, "pair-model", "pair")
    _ = live_on(w.engine, "a", "pair-new", Optional[JobRecord](model^), 8 * GIB, 0)
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = sum_of(w.engine, "a")
    assert_list(term_of(held, "pair-new", ms_list(0, 19_999, 20_000)), mibs(2000, 2000, 0))


# Asserts the population of a job's curve: two runs of `ends` hold 1200 MiB for 10 s and
# two for 40 s. A job that started at the walk (on `a`) is charged, at each moment, the mean
# of the runs still running then: 1200 MiB for 10 s, then the long runs' 1200 MiB to 40 s
# (the two that ended are left out, not counted 0) and nothing after; a job 20 s old (on
# `b`) is charged the long runs' 1200 MiB until they end, 20 s on, and nothing after.
# Catches an ended run counted 0 (600 MiB from 10 s on `a`), a charge kept after the runs
# ended, and a run short of the job's age counted 0 in its curve (600 MiB at the start on
# `b`).
def test_an_ended_run_is_left_out_of_the_points_past_its_end() raises:
    var w = sum_world(Curves.Shadow)
    var short = held_mib(10, 1200)
    var long = held_mib(40, 1200)
    var series = List[List[UInt32]]()
    series.append(short.copy())
    series.append(long.copy())
    series.append(short.copy())
    series.append(long.copy())
    teach_all(w.engine, w.tables, "ends", series)
    var model = queued_of(w.tables, "ends-model", "ends")
    _ = live_on(w.engine, "a", "ends-new", Optional[JobRecord](model.copy()), 8 * GIB, 0)
    _ = live_on(w.engine, "b", "ends-old", Optional[JobRecord](model^), 8 * GIB, 20_000)
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var young = sum_of(w.engine, "a")
    assert_list(term_of(young, "ends-new", ms_list(0, 9_999, 10_000, 39_999, 40_000)), mibs(1200, 1200, 1200, 1200, 0))
    var older = sum_of(w.engine, "b")
    assert_list(term_of(older, "ends-old", ms_list(0, 19_999, 20_000)), mibs(1200, 1200, 0))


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
    var w = sum_world(Curves.Shadow)
    var peaks = bytes_list(GIB, 2 * GIB, 6 * GIB)
    for n in range(len(peaks)):
        var job = _peak_run(w.tables, "plain-" + String(n), "plain", peaks[n])
        assert_true(observe(w.engine.sizes, job, booking(2_000, 16 * GIB)), String(n))
    var model = queued_of(w.tables, "plain-model", "plain")
    var flat = 30 * 256 * MIB
    _ = live_on(w.engine, "a", "plain-run", Optional[JobRecord](model^), flat, 10_000)
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = sum_of(w.engine, "a")
    var offsets = ms_list(0, 61_999, 62_000, 10_000_000_000)
    assert_list(term_of(held, "plain-run", offsets), bytes_list(6 * GIB, 6 * GIB, 6 * GIB, 6 * GIB))


# Asserts a key never seen takes the server's cold memory for its life: nothing was
# taught, so the class `fresh`, its client and any fallback have no sample, and a job of
# it 10 s old on `a`, booked at the cold memory (4 GiB), is charged 4 GiB for as long as
# it runs, while a class-mate 200 s old on `b` reports holding 10 GiB and is charged its
# own report, above its 4 GiB, for its life. Catches a class live floor (10 GiB on `a`), a
# figure other than the cold memory, and a report faded back to the 4 GiB after 62 s.
def test_a_key_never_seen_takes_cold_memory_bytes_for_its_life() raises:
    var w = sum_world(Curves.Shadow)
    var model = queued_of(w.tables, "fresh-model", "fresh")
    _ = live_on(w.engine, "a", "fresh-young", Optional[JobRecord](model.copy()), 4 * GIB, 10_000)
    _ = live_on(w.engine, "b", "fresh-old", Optional[JobRecord](model^), 4 * GIB, 200_000)
    report_held(w.engine, "b", reports_of("fresh-old", 10 * GIB))
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", 11 * GIB, NOW_MS - 1_000)
    var on_a = sum_of(w.engine, "a")
    var offsets = ms_list(0, 61_999, 62_000, 10_000_000_000)
    assert_list(term_of(on_a, "fresh-young", offsets), bytes_list(4 * GIB, 4 * GIB, 4 * GIB, 4 * GIB))
    var on_b = sum_of(w.engine, "b")
    assert_list(term_of(on_b, "fresh-old", offsets), bytes_list(10 * GIB, 10 * GIB, 10 * GIB, 10 * GIB))


# Asserts what the sum holds beside the jobs' curves and what a job past every kept run is
# charged: on `a`, a job of `short` (four runs of 1 GiB for 20 s) 50 s old has outlived them
# and reports 1536 MiB, so it is its report, above its flat figure of 1 GiB, for its life; a
# job that named 4 GiB and started a minute before the walk is its 5 GiB report, above its 4
# GiB, for its life; a job of `short` that started at the walk is its curve, 1 GiB for 20 s,
# and is not in the reading. The reading shows 10 GiB: the host term is what it shows beyond
# what the jobs it saw are predicted to hold now (1536 MiB and 5 GiB), 3.5 GiB, and the sum
# at offset 0 is the reading and the unseen job's 1 GiB: 11 GiB. At 62 s the reading has
# faded and the two reports are left for good, 1536 MiB and 5 GiB (6.5 GiB). A job past
# every run with no report is its flat figure (1 GiB) for its life on `b`. Catches a job past
# its runs charged nothing or only for 62 s, a named job that ends, a report faded away
# after 62 s (5 GiB), a reading netted of a figure other than what the jobs hold now, and a
# job started since the reading netted from it.
def test_the_sum_holds_the_host_term_and_jobs_without_a_curve() raises:
    var w = sum_world(Curves.Shadow)
    teach_all(w.engine, w.tables, "short", same_series(4, held_mib(20, 1024)))
    var model = queued_of(w.tables, "short-model", "short")
    _ = live_on(w.engine, "a", "past", Optional[JobRecord](model.copy()), 2 * GIB, 50_000)
    _ = live_on(w.engine, "a", "named", Optional[JobRecord](), 4 * GIB, 60_000)
    _ = live_on(w.engine, "a", "new", Optional[JobRecord](model.copy()), 2 * GIB, 0)
    _ = live_on(w.engine, "b", "quiet", Optional[JobRecord](model^), 2 * GIB, 50_000)
    var reports = reports_of("past", 1536 * MIB)
    reports.append(Tuple[String, UInt64](String("named"), 5 * GIB))
    report_held(w.engine, "a", reports)
    hear_used(w.engine, "a", 10 * GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var held = sum_of(w.engine, "a")
    assert_equal(held.leases(), UInt64(0))
    assert_equal(held.limit(), ROOM)
    assert_equal(held.total_at(0), 11 * GIB)
    var plain = Int64(512 * MIB + GIB + 7 * GIB // 2)
    assert_equal(held.correction_at(0), plain)
    assert_list(term_of(held, "past", ms_list(0)), bytes_list(1536 * MIB))
    assert_list(term_of(held, "past", ms_list(62_000, 1 << 40)), bytes_list(1536 * MIB, 1536 * MIB))
    assert_list(term_of(held, "named", ms_list(0)), bytes_list(5 * GIB))
    assert_list(term_of(held, "named", ms_list(62_000, 1 << 40)), bytes_list(5 * GIB, 5 * GIB))
    assert_list(term_of(held, "new", ms_list(0, 19_999, 20_000)), bytes_list(GIB, GIB, 0))
    assert_equal(held.total_at(62_000), 13 * GIB // 2)
    assert_equal(held.total_at(UInt64(1) << 40), 13 * GIB // 2)
    var on_b = sum_of(w.engine, "b")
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
    var w = sum_world(Curves.Shadow)
    var rise = joined(held_mib(10, 1000), held_mib(10, 3000))
    teach_all(w.engine, w.tables, "rise", same_series(4, rise))
    var waiting = queued_of(w.tables, "rise-waiting", "rise")
    var big = named(w.tables, "big", 6 * GIB)
    var fresh = queued_of(w.tables, "fresh-waiting", "fresh")
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    walk_ab(w.engine, _jobs_of(waiting, big, fresh))
    var now = at(NOW_MS)
    var by_class = queued_memory(w.engine, waiting, 8 * GIB, now)
    var got = List[UInt64]()
    for ms in ms_list(0, 9_999, 10_000, 19_999, 20_000):
        got.append(by_class.value_at(ms))
    assert_list(got, mibs(1000, 1000, 3000, 3000, 0))
    assert_equal(by_class.end_ms(), UInt64(20_000))
    var by_name = queued_memory(w.engine, big, 6 * GIB, now)
    assert_equal(by_name.value_at(0), 6 * GIB)
    assert_equal(by_name.value_at(FOR_LIFE_MS - 1), 6 * GIB)
    var unseen = queued_memory(w.engine, fresh, 4 * GIB, now)
    assert_equal(unseen.value_at(FOR_LIFE_MS - 1), 3000 * MIB)
    assert_equal(unseen.end_ms(), FOR_LIFE_MS)

    var off = sum_world(Curves.Off)
    var again = queued_of(off.tables, "rise-waiting", "rise")
    assert_equal(queued_memory(off.engine, again, 8 * GIB, now).end_ms(), UInt64(0))


def _group_walked(group: Optional[UInt64]) raises -> Tuple[UInt64, UInt64]:
    var w = sum_world(Curves.Shadow)
    _ = live_on(w.engine, "a", "keeper", Optional[JobRecord](), 0, 10_000)
    var reading = NodeLoad.default()
    reading.seq = 1
    reading.mono_usec = 1_000
    reading.memory_working_set_bytes = 3 * GIB
    reading.host_swap_used_bytes = 2 * GIB
    reading.jobs_memory_bytes = group
    heard(w.engine, host("a"), Optional[NodeLoad](reading.copy()), at(NOW_MS - 1_000))
    heard(w.engine, host("b"), Optional[NodeLoad](reading^), at(NOW_MS - 1_000))
    var held = sum_of(w.engine, "a")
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
    var w = sum_world(Curves.On)
    var series = same_series(9, held_mib(10, 1000))
    series.append(held_mib(40, 1000))
    teach_all(w.engine, w.tables, "mixed", series)
    var model = queued_of(w.tables, "mixed-model", "mixed")
    _ = live_on(w.engine, "a", "mixed-old", Optional[JobRecord](model^), 8 * GIB, 20_000)
    hear_used(w.engine, "a", mib(1000), NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "q-1", "mixed"))
    queued.append(queued_of(w.tables, "q-2", "mixed"))
    var placed = place_on_a(w.engine, queued, mib(2200))
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "q-1@a")
    var held = w.engine.remaining.charges.get(host("a")).value().copy()
    assert_list(term_of(held, "mixed-old", ms_list(0, 19_999, 20_000)), mibs(1000, 1000, 0))
    var young = term_of(held, "q-1", ms_list(0, 9_999, 10_000, 39_999, 40_000))
    assert_equal(young[0], mib(1000))
    assert_equal(young[1], mib(1000))
    assert_equal(young[4], UInt64(0))
    assert_equal(young[2], mib(1000))
    assert_equal(young[3], mib(1000))
    var totals = List[UInt64]()
    for ms in ms_list(0, 9_999, 10_000, 19_999, 20_000, 39_999, 40_000):
        totals.append(held.total_at(ms))
    assert_equal(totals[0], mib(2000))
    assert_equal(totals[1], mib(2000))
    assert_equal(totals[2], mib(1000) + young[2])
    assert_equal(totals[3], totals[2])
    assert_equal(totals[4], young[2])
    assert_equal(totals[5], young[2])
    assert_equal(totals[6], UInt64(0))
    var refused = take_refused(w.engine)
    var latest = refused.latest(host("a"), RefusalKind.MemoryCurve).value().copy()
    assert_equal(String(latest.job.as_str()), "q-2")
    assert_equal(latest.refusal.counted, mib(2000))
    assert_equal(latest.refusal.new, mib(1000))
    assert_equal(latest.refusal.limit, mib(2200))


# Asserts a point where the new job's term is 0 does not refuse, even where the host's sum is
# over the limit: a host held to 20 GiB, running a job of `steady` 10 s old, is read at 24 GiB,
# so its sum is 24 GiB at offset 0 (the 23 GiB beyond the job fading over 62 s). A queued job
# of `gap`, whose four runs hold 0 for 2 s and then 1 GiB to 20 s, is placed: its first point,
# 0 over the full host, is not tested, and its 1 GiB from 2 s on (the host's sum, 18.48 GiB at
# most, fits it). Catches a fit that refuses a job for the memory it does not hold, and a job
# whose term is 0 at a point left out of the curve.
def test_a_point_where_the_new_term_is_zero_does_not_refuse() raises:
    var w = sum_world(Curves.On)
    teach_all(w.engine, w.tables, "steady", same_series(4, held_mib(20, 1024)))
    var gap = joined(held_mib(2, 0), held_mib(18, 1024))
    teach_all(w.engine, w.tables, "gap", same_series(4, gap))
    var model = queued_of(w.tables, "steady-model", "steady")
    _ = live_on(w.engine, "a", "holder", Optional[JobRecord](model^), 2 * GIB, 10_000)
    hear_used(w.engine, "a", 24 * GIB, NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "gap-1", "gap"))
    var placed = place_on_a(w.engine, queued, 20 * GIB)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "gap-1@a")
    var held = w.engine.remaining.charges.get(host("a")).value().copy()
    assert_equal(held.total_at(0), 25 * GIB - GIB)
    assert_list(term_of(held, "gap-1", ms_list(0, 1_999, 2_000)), bytes_list(0, 0, GIB))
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
    var w = sum_world(Curves.On)
    teach_all(w.engine, w.tables, "flat", same_series(4, held_mib(20, 1000)))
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
    var w = sum_world(Curves.On)
    _ = live_on(w.engine, "a", "keeper", Optional[JobRecord](), 0, 10_000)
    hear_used(w.engine, "a", GIB, NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(named(w.tables, "n-1", 2 * GIB))
    var placed = place_on_a(w.engine, queued, ROOM)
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
    assert_list(term_of(held, "n-1", offsets), bytes_list(2 * GIB, 2 * GIB, 2 * GIB, 2 * GIB))


# Asserts a job whose memory is all a host's room is placed on a host with no job running
# whose reading shows only the host's own memory: `a`, held to 20 GiB, is read at 4 GiB of the
# whole host's non-file memory (no figure of its jobs' group, as a Mac's agent sends it) with
# nothing on it; its sum is 0 now, with no correction, and a job that names the 20 GiB is
# placed there with no `memory-curve` refusal. Catches an idle host's own memory counted in its
# sum as a reading correction, which refused the job with 4 GiB counted on every pass.
def test_a_job_that_names_all_the_room_is_placed_on_a_host_whose_reading_saw_no_job() raises:
    var w = sum_world(Curves.On)
    hear_used(w.engine, "a", 4 * GIB, NOW_MS - 1_000)
    var idle = sum_of(w.engine, "a")
    assert_equal(idle.total_at(0), UInt64(0))
    assert_equal(idle.correction_at(0), 0)
    var queued = List[JobRecord]()
    queued.append(named(w.tables, "all", ROOM))
    var placed = place_on_a(w.engine, queued, ROOM)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], "all@a")
    assert_false(Bool(take_refused(w.engine).latest(host("a"), RefusalKind.MemoryCurve)))


# Asserts a job's own report still raises its term when the host's reading saw no job: on
# `a`, read at 4 GiB a second before the walk, a job that names 1 GiB started at the walk (after
# the reading) and its agent reports it holding 3 GiB. Its term is the report, 3 GiB, now and
# for its life, the correction now is its +2 GiB, and the sum now is those 3 GiB: the reading,
# which saw no job, adds nothing. Catches a reading that saw no job counted on top of the jobs
# (7 GiB), a report dropped with the host term (1 GiB), and a report faded back to the 1 GiB
# after 62 s.
def test_a_job_s_report_raises_its_term_when_the_reading_saw_no_job() raises:
    var w = sum_world(Curves.On)
    _ = live_on(w.engine, "a", "late", Optional[JobRecord](), GIB, 0)
    report_held(w.engine, "a", reports_of("late", 3 * GIB))
    hear_used(w.engine, "a", 4 * GIB, NOW_MS - 1_000)
    var held = sum_of(w.engine, "a")
    assert_list(term_of(held, "late", ms_list(0, 62_000, 1 << 40)), bytes_list(3 * GIB, 3 * GIB, 3 * GIB))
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
        var w = sum_world(Curves.On)
        _ = live_on(w.engine, "a", "seen", Optional[JobRecord](), GIB, 10_000)
        hear_used(w.engine, "a", 5 * GIB, NOW_MS - 1_000)
        var queued = List[JobRecord]()
        queued.append(named(w.tables, "next", gib * GIB))
        var placed = place_on_a(w.engine, queued, ROOM)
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
    test_a_job_s_report_is_a_floor_under_its_term_until_its_curve_ends()
    test_a_report_above_the_curve_is_held_to_the_curve_s_end_not_added_to_it()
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
    test_a_job_s_report_raises_its_term_when_the_reading_saw_no_job()
    test_a_reading_that_saw_a_job_keeps_all_it_shows_beyond_the_jobs()
    print("test_memory_sum: PASS")
