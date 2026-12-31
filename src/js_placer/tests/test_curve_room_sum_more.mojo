# =============================================================================
# test_curve_room_sum_more.mojo: what the scheduler books beyond the jobs, the
# start of a waiting job, a saturated host, and which host the walk takes a job
# to under each mode, by the sum of each curve host.
#
# The port of the last seven tests of
# crates/js-sched-placer/src/curve_room_sum_tests.rs, from
# a_waiting_jobs_start_is_where_its_curve_fits_never_or_not_told_on_a_plain_host
# to a_job_the_best_fitting_curve_host_refuses_for_memory_goes_to_the_next_curve_host_it_fits.
# The others are in test_curve_room_sum.mojo.
#
# Differences from the Rust tests: a placement is the text `job@host`; a table's
# totals are compared as lines of text; a loop over cases is a helper; the tuple
# the Rust `farm` returns is a `Walk`.
# =============================================================================

from js_jobs import JobRecord
from js_placer.curve_room_book import CpuStart
from js_placer.curves import CurveSettings
from js_placer.engine import Engine
from js_placer.engine_curve import cpu_start, shaped
from js_placer.engine_hosts import curve_view, heard
from js_placer.engine_predict import take_refused
from js_placer.curve_table import HostTable
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    GIB,
    LIMIT,
    NOW_MS,
    Said,
    Walk,
    aged,
    assert_said,
    assert_texts,
    engine_in,
    figures,
    jobs_of,
    leased,
    live,
    mode,
    ms_list,
    named,
    names_of,
    no_class,
    of,
    one_job_read_at,
    read_host,
    reading,
    refusal,
    said,
    sum_of,
    teach_bursts,
    totals,
    unstarted,
    walk,
)
from js_placer.testing_curves import burst_at, queued_of, teach
from js_placer.walker import walker as walker_of
from js_sched.ordered import OrderedMap
from js_sched.refusal import RefusalKind
from js_types import HostId
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_false, assert_true


def _leased_beyond(beyond: UInt64, mut tables: Tables) raises -> Engine:
    # A host `a` with `beyond` millicores leased beyond its jobs and `early` taught.
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    teach_bursts(engine, tables)
    leased(engine, "a", "lease", beyond)
    return engine^


# Behaviour: where a waiting job's CPU fits as the walk's reservation reads it (`cpu_start`): on a curve host whose sum leaves room for
# its curve from the start (60 000 m leased beyond its jobs and a burst of 22 000 m: 82 000 m) it is `At(0)`; on one that is leased
# 80 000 m beyond its jobs, which holds that at every offset and so leaves no start the burst fits, `Never`; and on a host with no table
# in the walk (here `b`, no curve host of it) it is `NotCurved`, whose CPU the walk cannot tell ahead. Catches a start taken for a host
# whose sum the job never fits, and a plain host taken for one that has a start.
def test_a_waiting_jobs_start_is_where_its_curve_fits_never_or_not_told_on_a_plain_host() raises:
    _start_of(60_000, CpuStart.At(0))
    _start_of(80_000, CpuStart.Never())


def _start_of(beyond: UInt64, expected: CpuStart) raises:
    var label = String(beyond) + " m"
    var now = at(NOW_MS)
    var tables = Tables()
    var engine = _leased_beyond(beyond, tables)
    var early = queued_of(tables, "new-early", "early")
    var table = sum_of(engine, "a")
    engine.book.tables = OrderedMap[HostId, HostTable]()
    engine.book.tables.insert(host("a"), table^)
    var walked = shaped(engine, walker_of(early, now, engine.sizes.log).value(), early, now)
    assert_true(cpu_start(engine, walked, host("a"), 0) == expected, label)
    assert_true(cpu_start(engine, walked, host("b"), 0) == CpuStart.NotCurved(), label + " on b")


# Behaviour: what the scheduler books beyond the jobs is carried at every offset, and a reading is not: a host with 80 000 m leased
# beyond its jobs (and no reading) has 80 000 m at every offset, so a job of `early` (a burst of 22 000 m from 20 s) is refused as
# `cpu-curve` at 20 000 ms with 80 000 m counted, and with 60 000 m leased it is placed (82 000 m at the burst). A host holding one job of
# 1000 m under a reading of 80 000 m has nothing leased beyond it and 79 000 m above it: the sum is 80 000 m now, 61 040 m at 2 s, 12 850
# m at 20 s, 2580 m at 60 s and 1000 m from 62 s, where the reading is gone and the job is still charged, so the same job of `early` is
# placed (34 850 m at the burst). Catches a fade applied to what the scheduler books, a reading carried to every offset, and one added to
# the jobs twice.
def test_what_the_scheduler_books_beyond_the_jobs_is_carried_and_a_reading_fades() raises:
    _beyond(80_000, False)
    _beyond(60_000, True)
    var tables = Tables()
    var engine = one_job_read_at(1_000, 80_000)
    teach_bursts(engine, tables)
    var read = sum_of(engine, "a")
    var offsets = ms_list(0, 2_000, 20_000, 60_000, 62_000)
    assert_texts(totals(read, offsets), figures(80_000, 61_040, 12_850, 2_580, 1_000))
    var early = queued_of(tables, "new-early", "early")
    var done = walk(engine, jobs_of(early), names_of("a"), NOW_MS)
    assert_texts(done.placed_text(), names_of("new-early@a"))
    assert_false(Bool(refusal(engine, "a", RefusalKind.CpuCurve)))


def _beyond(beyond: UInt64, placed: Bool) raises:
    var label = String(beyond) + " m"
    var tables = Tables()
    var engine = _leased_beyond(beyond, tables)
    var table = sum_of(engine, "a")
    assert_texts(totals(table, ms_list(0, 40_000, 5_000_000)), figures(Int(beyond), Int(beyond), Int(beyond)), label)
    var early = queued_of(tables, "new-early", "early")
    var done = walk(engine, jobs_of(early), names_of("a"), NOW_MS)
    if placed:
        assert_texts(done.placed_text(), names_of("new-early@a"), label)
    else:
        assert_equal(len(done.placed), 0, label)
    var figures_said = said(engine, "a")
    if placed:
        assert_false(Bool(figures_said), label)
    else:
        assert_said(figures_said, Optional[Said](Said("new-early", 80_000, 22_000, LIMIT, 20_000, 0)), label)


def _saturated(waited: UInt64, cpu: UInt64, mut tables: Tables, mut engine: Engine) raises -> JobRecord:
    # A host `a` holding 1000 m of one running job, a window of 87 000 m busy (87 of its 88 cores) in which some task waited for a CPU
    # `waited` microseconds of the 5 s, and a queued job that names `cpu` millicores.
    live(engine, "a", "held", 1_000, no_class(), aged(60_000))
    var since_boot = UInt64(7_000_000_000)
    var first = reading(1, 0)
    first.cpu_pressure_some_total_usec = since_boot
    var last = reading(2, 87_000)
    last.cpu_pressure_some_total_usec = since_boot + waited
    heard(engine, host("a"), Optional[NodeLoad](first^), at(NOW_MS - 5_000))
    heard(engine, host("a"), Optional[NodeLoad](last^), at(NOW_MS))
    return named(tables, "named", cpu)


# Behaviour: a curve host at 87 of 88 cores busy with a long run queue (some task waiting 950 thousandths of the window) is full: it
# demanded 87 000 m busy and 82 650 m waiting, 169 650 m, so 168 650 m above its job of 1000 m; the sum is 169 650 m now and 129 174 m at
# 2 s, and a job of 2000 m is refused as `cpu-curve` with 169 650 m counted; the same host where nothing waited has 86 000 m above its
# job, counts 87 000 m and places a job of 1000 m (88 000 m) and refuses one of 1001 m. Catches a reading taken from busy cores, which
# cannot exceed the host's cores, so that only the booked sum could fill a saturated host.
def test_a_curve_host_at_87_of_88_busy_with_a_long_run_queue_is_full() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    var job = _saturated(4_750_000, 2_000, tables, engine)
    var table = sum_of(engine, "a")
    assert_texts(totals(table, ms_list(0, 2_000)), figures(169_650, 129_174))
    var done = walk(engine, jobs_of(job), names_of("a"), NOW_MS)
    assert_equal(len(done.placed), 0)
    assert_said(said(engine, "a"), Optional[Said](Said("named", 169_650, 2_000, LIMIT, 0, 168_650)))

    _unsaturated(1_000, True)
    _unsaturated(1_001, False)


def _unsaturated(cpu: UInt64, fits: Bool) raises:
    var label = String(cpu) + " m"
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    var job = _saturated(0, cpu, tables, engine)
    var table = sum_of(engine, "a")
    assert_equal(table.total_at(0), UInt64(87_000))
    var done = walk(engine, jobs_of(job), names_of("a"), NOW_MS)
    assert_equal(len(done.placed), 1 if fits else 0, label)
    var figures_said = said(engine, "a")
    if fits:
        assert_false(Bool(figures_said), label)
    else:
        assert_said(figures_said, Optional[Said](Said("named", 87_000, cpu, LIMIT, 0, 86_000)), label)


def _farm(curves: Curves) raises -> Walk:
    # The same walk in each mode: the hosts named by `engine`'s `curves` place the jobs of a queue over three hosts (running jobs,
    # readings above their bookings, a class that has kept runs, jobs that name their CPU), and the jobs that wait.
    var tables = Tables()
    var engine = engine_in(mode(curves), CurveSettings(), names_of("a", "b", "c"))
    teach(engine.sizes, tables, "young", 10, burst_at(20, 352, 140))
    live(engine, "a", "a-0", 20_000, no_class(), aged(60_000))
    live(engine, "a", "a-1", 20_000, no_class(), aged(60_000))
    live(engine, "b", "b-0", 10_000, no_class(), aged(60_000))
    live(engine, "c", "c-0", 40_000, no_class(), aged(60_000))
    live(engine, "c", "c-1", 40_000, no_class(), aged(60_000))
    heard(engine, host("a"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000 * 2))
    heard(engine, host("a"), Optional[NodeLoad](reading(2, 50_000)), at(NOW_MS - 5_000))
    heard(engine, host("c"), Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 5_000 * 2))
    heard(engine, host("c"), Optional[NodeLoad](reading(2, 85_000)), at(NOW_MS - 5_000))
    var queued = List[JobRecord]()
    queued.append(named(tables, "n0", 30_000))
    queued.append(named(tables, "n1", 40_000))
    queued.append(queued_of(tables, "n2", "young"))
    queued.append(named(tables, "n4", 50_000))
    queued.append(named(tables, "n6", 60_000))
    return walk(engine, queued, names_of("a", "b", "c"), NOW_MS)


# Behaviour: what `on` does with a queue against `shadow` and `off`: five jobs over three hosts of 88 cores (`a` holding 40 000 m of
# jobs under a reading of 50 000 m, `b` 10 000 m with no reading, `c` 80 000 m under a reading of 85 000 m) are placed alike, job for
# job, by `shadow` and `off`, the scheduler's pack limit choosing the host. Under `on` every host is a curve host and each job goes to
# the one where the fullest point of its sum with it is the lowest (the readings' excess is in the sum, 10 000 m on `a` and 5000 m on
# `c`): `n0` (30 000 m for 62 s) to `b` (40 000 m, against 80 000 m on `a`; `c` is over at 115 000 m), `n1` (40 000 m) to `b` again
# (80 000 m; `a` would be 90 000 m, over the 88 000 m of its cores), and `n2`, a job of a class that has kept runs (a quarter core and a
# burst of 22 000 m from 20 s), to `a` (63 500 m at the burst, 50 000 m and the 10 000 m of its excess faded to 150 thousandths and the
# burst), where on `b` the burst meets 80 000 m; `n4` (50 000 m) and `n6` (60 000 m) fit no host and wait. Catches a curve rule that
# moves a job of `shadow` or `off`, an `on` that leaves the choice among the curve hosts to the pack limit, a reading left out of the
# fullest point, a table that does not follow the walk's own placements, and a limit of the cores times the slack.
def test_shadow_places_as_off_does_and_on_places_each_job_where_its_fullest_point_is_lowest() raises:
    var off = _farm(Curves.Off)
    assert_equal(len(off.placed) + len(off.waiting), 5)
    assert_true(len(off.placed) > 0 and len(off.waiting) > 0, "some placed, some wait")
    var shadow = _farm(Curves.Shadow)
    assert_texts(shadow.placed_text(), off.placed_text(), "shadow places as off")
    assert_texts(shadow.waiting_text(), off.waiting_text(), "shadow waits as off")

    var on = _farm(Curves.On)
    assert_texts(on.placed_text(), names_of("n0@b", "n1@b", "n2@a"))
    assert_texts(on.waiting_text(), names_of("n4:true", "n6:true"))


def _unevenly_held(curves: Curves, fuller: String, lighter: String, mut tables: Tables) raises -> Engine:
    # Hosts `a` and `b` under `curves`, `early` and `late` taught, `fuller` holding a job of no class that books 18 000 m (for 62 s) and
    # `lighter` one that books 2000 m.
    var engine = engine_in(mode(curves), CurveSettings(), names_of("a", "b"))
    teach_bursts(engine, tables)
    live(engine, fuller, "fuller-fill", 18_000, no_class(), unstarted())
    live(engine, lighter, "lighter-fill", 2_000, no_class(), unstarted())
    return engine^


# Behaviour: a job its curve fits on two curve hosts is offered first the one where the fullest point of its sum is the lowest, though
# the pack limit would have packed the fuller one: of hosts `a` and `b`, one holding 18 000 m and the other 2000 m of a job with no class,
# a job of `early` (a burst of 22 000 m from 20 s, a quarter core elsewhere) fits both; its fullest point is 40 000 m on the fuller and
# 24 000 m on the lighter, so it goes to the lighter whichever of the two is first in the walk, and the hosts' peaks after it are 18 000 m
# and 24 000 m. In `shadow` and `off` the pack limit (both hosts within half their cores) takes the fuller host by the flat numbers
# (19 000 m against 3000 m) and places the job there. Catches a walk that offers every curve host the job fits and leaves the choice to
# the pack limit, which packs the host where the burst lands on the 18 000 m, and a choice made by the walk's order.
def test_a_job_goes_to_the_curve_host_where_its_fullest_point_is_lowest_though_the_pack_limit_packs_the_fuller() raises:
    _lowest("a", "b")
    _lowest("b", "a")


def _lowest(fuller: String, lighter: String) raises:
    var label = fuller + " fuller"
    var tables = Tables()
    var engine = _unevenly_held(Curves.On, fuller, lighter, tables)
    var early = queued_of(tables, "new-early", "early")
    var done = walk(engine, jobs_of(early), names_of("a", "b"), NOW_MS)
    assert_texts(done.placed_text(), names_of("new-early@" + lighter), label)
    assert_equal(len(done.waiting), 0, label)
    var peaks = curve_view(engine).value().host_peaks.copy()
    assert_equal(len(peaks), 2, label)
    assert_equal(peaks.get(host(fuller)).value(), UInt64(18_000), label)
    assert_equal(peaks.get(host(lighter)).value(), UInt64(24_000), label)

    for curves in [Curves.Off, Curves.Shadow]:
        var flat_tables = Tables()
        var flat = _unevenly_held(curves, fuller, lighter, flat_tables)
        var flat_early = queued_of(flat_tables, "new-early", "early")
        var flat_done = walk(flat, jobs_of(flat_early), names_of("a", "b"), NOW_MS)
        assert_texts(flat_done.placed_text(), names_of("new-early@" + fuller), String(curves) + ", " + label)


# Behaviour: a reading above a host's jobs counts in the fullest point the walk ranks the curve hosts by. Two hosts each hold a job with
# no class that books 18 000 m and started a minute ago: a job of `early` has a fullest point of 40 000 m on both (18 000 m and its burst
# of 22 000 m), a tie that goes to `a`, the first in the walk's order, whose peak after it is 40 000 m. When a reading of 30 000 m shows
# `a` 12 000 m above its job, its fullest point is 41 800 m (18 000 m, the 12 000 m faded to 150 thousandths at 20 s, which is 1800 m,
# and the burst) and the job goes to `b`, whose peak after it is 40 000 m while `a`'s is the 30 000 m of its reading now. Catches a
# fullest point that leaves a reading out, which would put the job on `a` on the tie, and a peak that leaves it out.
def test_a_reading_above_a_curve_hosts_jobs_counts_in_the_fullest_point_the_hosts_are_ranked_by() raises:
    _ranked(Optional[UInt64](), "a", 40_000, 18_000)
    _ranked(Optional[UInt64](30_000), "b", 30_000, 40_000)


def _ranked(used: Optional[UInt64], goes_to: String, peak_a: UInt64, peak_b: UInt64) raises:
    var label = "used " + (String(used.value()) if used else String("none"))
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a", "b"))
    teach_bursts(engine, tables)
    live(engine, "a", "a-fill", 18_000, no_class(), aged(60_000))
    live(engine, "b", "b-fill", 18_000, no_class(), aged(60_000))
    if used:
        read_host(engine, "a", used.value())
    var held = sum_of(engine, "a")
    assert_equal(held.total_at(0), used.value() if used else UInt64(18_000), label)
    var early = queued_of(tables, "new-early", "early")
    var done = walk(engine, jobs_of(early), names_of("a", "b"), NOW_MS)
    assert_texts(done.placed_text(), names_of("new-early@" + goes_to), label)
    assert_equal(len(done.waiting), 0, label)
    var peaks = curve_view(engine).value().host_peaks.copy()
    assert_equal(len(peaks), 2, label)
    assert_equal(peaks.get(host("a")).value(), peak_a, label)
    assert_equal(peaks.get(host("b")).value(), peak_b, label)


def _holding(seq: UInt64, working_set: UInt64) -> NodeLoad:
    # A reading numbered `seq` of a host whose working set is `working_set` bytes and whose CPU was idle since its agent started.
    var load = NodeLoad.default()
    load.seq = seq
    load.mono_usec = seq * 5_000_000
    load.memory_working_set_bytes = working_set
    return load^


# Behaviour: when the scheduler refuses the curve host a job is offered first for something else than its CPU, the job goes to the next
# curve host it fits in the same walk: of `b`, the lighter host (24 000 m at the job's fullest point, against 40 000 m on `a`), whose
# readings show 256 GiB of memory in use, the scheduler refuses the job of `early` as `predicted-memory` (once counted, though the walk
# asked twice) and `a` takes it, the job not waiting and no host refusing it as `cpu-curve`; with `b`'s memory free (a reading of 1 GiB)
# the job goes to `b`. `a` comes first in the walk, so a choice by order would not tell. Catches a job left waiting while a curve host it
# fits has room, which nothing would end since its curve fits, and a refusal counted for each try.
def test_a_job_the_best_fitting_curve_host_refuses_for_memory_goes_to_the_next_curve_host_it_fits() raises:
    _memory_next(256 * GIB, "a")
    _memory_next(GIB, "b")


def _memory_next(working_set: UInt64, goes_to: String) raises:
    var label = String(working_set)
    var tables = Tables()
    var engine = _unevenly_held(Curves.On, "a", "b", tables)
    for seq in range(1, 3):
        var at_ms = NOW_MS - 5_000 * UInt64(3 - seq)
        heard(engine, host("b"), Optional[NodeLoad](_holding(UInt64(seq), working_set)), at(at_ms))
    var early = queued_of(tables, "new-early", "early")
    var done = walk(engine, jobs_of(early), names_of("a", "b"), NOW_MS)
    assert_texts(done.placed_text(), names_of("new-early@" + goes_to), label)
    assert_equal(len(done.waiting), 0, label)
    var refused = take_refused(engine)
    var by_memory = refused.count(host("b"), RefusalKind.PredictedMemory)
    assert_equal(by_memory, UInt64(1 if goes_to == "a" else 0), label)
    assert_equal(refused.count(host("a"), RefusalKind.CpuCurve), UInt64(0), label + " on a")
    assert_equal(refused.count(host("b"), RefusalKind.CpuCurve), UInt64(0), label + " on b")


def main() raises:
    test_a_waiting_jobs_start_is_where_its_curve_fits_never_or_not_told_on_a_plain_host()
    test_what_the_scheduler_books_beyond_the_jobs_is_carried_and_a_reading_fades()
    test_a_curve_host_at_87_of_88_busy_with_a_long_run_queue_is_full()
    test_shadow_places_as_off_does_and_on_places_each_job_where_its_fullest_point_is_lowest()
    test_a_job_goes_to_the_curve_host_where_its_fullest_point_is_lowest_though_the_pack_limit_packs_the_fuller()
    test_a_reading_above_a_curve_hosts_jobs_counts_in_the_fullest_point_the_hosts_are_ranked_by()
    test_a_job_the_best_fitting_curve_host_refuses_for_memory_goes_to_the_next_curve_host_it_fits()
    print("test_curve_room_sum_more: PASS")
