# =============================================================================
# test_curve_room.mojo: what the engine decides under `--placement-curves on`
# (`by_curve` and the tables under it) on hosts of 88 cores (88 000 m, the limit
# of a curve host) whose live jobs are summed by the classes' curves at their own
# ages, walked at a farm time the test sets. A class `early` bursts to 22 cores
# (a quarter of the host) from its 20th second for 4 s, `late` from its 60th, and
# idles at a quarter core otherwise, over runs of 140 s read at 2 s a point; each
# is taught 24 runs, which is what it takes to pass the checks.
#
# The port of crates/js-sched-placer/src/curve_room_tests.rs: the tests
# a_host_refuses_a_second_job_whose_burst_would_meet_the_first_and_takes_one_whose_burst_is_later,
# only_the_hosts_the_settings_name_are_judged_by_curve,
# a_job_whose_curve_fits_every_point_is_placed_past_the_flat_sum_on_a_curve_host,
# a_class_with_11_usable_series_books_its_curve_as_with_12,
# the_limit_of_a_curve_host_is_its_cores_whatever_the_cpu_slack_says,
# the_table_of_a_host_the_scheduler_does_not_know_is_empty,
# a_job_whose_curve_fits_no_host_is_tested_by_its_curve_however_long_it_waits and
# a_curve_above_a_hosts_cores_books_the_hosts_cores_there. The other tests of the
# file are in test_curve_room_more.mojo (and the two that name when a job leaves
# its CPU or memory at 0 in test_curve_room_book.mojo).
#
# Differences from the Rust tests: a placement is the text `job@host`, a waiting
# job the text `job:capable`; a loop over modes or settings is a helper that
# takes them as arguments.
# =============================================================================

from js_jobs import JobId
from js_placer.curves import CurveSettings
from js_placer.engine import Engine, Settings
from js_placer.engine_curve import limit_of, table_of
from js_placer.engine_hosts import curve_view, host_up
from js_placer.engine_jobs import job_failed
from js_placer.engine_predict import take_refused
from js_placer.map import worker
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    GIB,
    LIMIT,
    NOW_MS,
    aged,
    assert_texts,
    bursts,
    capped_shape,
    engine_in,
    jobs_of,
    live,
    mode,
    names_of,
    naming,
    no_class,
    of,
    old_steady,
    peak_of,
    steady,
    table_of_host,
    teach_bursts,
    unstarted,
    walk,
)
from js_placer.testing_curves import queued_of, run_booking, without_series
from js_sched import LoadConfig
from js_sched.refusal import RefusalKind
from js_types import PREDICTION_SLOTS
from std.testing import assert_equal, assert_false, assert_true


# Behaviour: the packing rule on a host with 60 000 m of jobs and a job of `early` a second old (whose burst of 22 cores comes at
# 20 s): a second job of `early` is refused as `cpu-curve` (its burst would meet the other's at 20 s: 82 000 m counted, 22 000 m
# new, over the 88 000 m limit, the offset of the refusal 20 000 ms) and takes no host, while a job of `late` (whose burst comes
# at 60 s) is placed; and the flat numbers would take both (the same host under off and shadow places the job of `early`). The
# first point over is the one the figures name, with the offset at which the sum is largest over it. Catches a packing that sums
# flat numbers, a refusal at the wrong point or with another kind, and bursts of one class that are not kept apart.
def test_a_host_refuses_a_second_job_whose_burst_would_meet_the_first_and_takes_one_whose_burst_is_later() raises:
    var tables = Tables()
    var engine = bursts(tables, mode(Curves.On), CurveSettings(), names_of("a"))
    var early = queued_of(tables, "new-early", "early")
    var first = walk(engine, jobs_of(early), names_of("a"), NOW_MS)
    assert_equal(len(first.placed), 0)
    assert_texts(first.waiting_text(), names_of("new-early:true"))
    var refused = take_refused(engine)
    var latest = refused.latest(host("a"), RefusalKind.CpuCurve)
    assert_true(Bool(latest))
    assert_equal(latest.value().refusal.counted, UInt64(82_000))
    assert_equal(latest.value().refusal.new, UInt64(22_000))
    assert_equal(latest.value().refusal.limit, LIMIT)
    assert_true(Bool(latest.value().refusal.terms))
    assert_equal(latest.value().refusal.terms.value().offset_ms, UInt64(20_000))
    assert_equal(latest.value().refusal.terms.value().correction, Int128(0))
    assert_equal(peak_of(engine, "a"), UInt64(82_000))

    var late = queued_of(tables, "new-late", "late")
    var second = walk(engine, jobs_of(late), names_of("a"), NOW_MS)
    assert_texts(second.placed_text(), names_of("new-late@a"))
    assert_equal(len(second.waiting), 0)
    assert_equal(take_refused(engine).count(host("a"), RefusalKind.CpuCurve), UInt64(0))
    assert_equal(peak_of(engine, "a"), UInt64(82_250))

    _flat_places_the_early_job(Curves.Off)
    _flat_places_the_early_job(Curves.Shadow)


def _flat_places_the_early_job(curves: Curves) raises:
    var tables = Tables()
    var flat = bursts(tables, mode(curves), CurveSettings(), names_of("a"))
    var early = queued_of(tables, "flat-early", "early")
    var done = walk(flat, jobs_of(early), names_of("a"), NOW_MS)
    assert_texts(done.placed_text(), names_of("flat-early@a"), String(curves))


# Behaviour: the canary: with the curve hosts naming `a` alone, `a` refuses a job of `early` by its curve (`cpu-curve`, 82 000 m
# counted) and `b`, identical to it, judges the job as today (its flat 1000 m beside 63 000 m of jobs) and takes it, with no
# `cpu-curve` refusal of its own. Catches a curve rule applied to a host the settings do not name.
def test_only_the_hosts_the_settings_name_are_judged_by_curve() raises:
    var tables = Tables()
    var engine = bursts(tables, mode(Curves.On), naming(names_of("a")), names_of("a", "b"))
    var early = queued_of(tables, "new-early", "early")
    var done = walk(engine, jobs_of(early), names_of("a", "b"), NOW_MS)
    assert_texts(done.placed_text(), names_of("new-early@b"))
    assert_equal(len(done.waiting), 0)
    var refused = take_refused(engine)
    var latest = refused.latest(host("a"), RefusalKind.CpuCurve)
    assert_true(Bool(latest))
    assert_equal(String(latest.value().job.as_str()), "new-early")
    assert_equal(latest.value().refusal.counted, UInt64(82_000))
    assert_equal(latest.value().refusal.new, UInt64(22_000))
    assert_equal(latest.value().refusal.limit, LIMIT)
    assert_equal(refused.count(host("b"), RefusalKind.CpuCurve), UInt64(0))
    var peaks = curve_view(engine).value().host_peaks.copy()
    assert_equal(len(peaks), 1)
    assert_true(peaks.key_at(0) == host("a"))


# Behaviour: the curve uses what a past burst frees: a host holding 32 jobs of `steady` of 3000 m (96 000 m flat) that are past
# their first 100 s (a quarter core each from their age 110 s to the end of their class's runs at 140 s) takes another of 3000 m,
# whose curve (4000 m for 100 s) fits at every point beside 8000 m, although the flat numbers with it are 99 000 m, over the
# 96 800 m limit; in shadow the same host refuses it by the scheduler's own `cpu` test, and a host the curve hosts do not name
# refuses it the same way though the curve would fit. Catches a rule that keeps the flat sum beside the curve, and one that
# judges by curve a host the settings leave out.
def test_a_job_whose_curve_fits_every_point_is_placed_past_the_flat_sum_on_a_curve_host() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    var model = steady(engine, tables)
    old_steady(engine, names_of("a"), model)
    var next = queued_of(tables, "next", "steady")
    var done = walk(engine, jobs_of(next), names_of("a"), NOW_MS)
    assert_texts(done.placed_text(), names_of("next@a"))
    assert_equal(peak_of(engine, "a"), UInt64(8_000 + 4_000))

    _the_scheduler_refuses_it_by_cpu(Curves.Shadow, CurveSettings())
    _the_scheduler_refuses_it_by_cpu(Curves.On, naming(names_of("z")))


def _the_scheduler_refuses_it_by_cpu(curves: Curves, var curve: CurveSettings) raises:
    var tables = Tables()
    var engine = engine_in(mode(curves), curve^, names_of("a"))
    var model = steady(engine, tables)
    old_steady(engine, names_of("a"), model)
    var next = queued_of(tables, "next", "steady")
    var done = walk(engine, jobs_of(next), names_of("a"), NOW_MS)
    assert_equal(len(done.placed), 0, String(curves))
    assert_texts(done.waiting_text(), names_of("next:true"), String(curves))
    var refused = take_refused(engine)
    assert_equal(refused.count(host("a"), RefusalKind.Cpu), UInt64(1), String(curves))
    assert_equal(refused.count(host("a"), RefusalKind.CpuCurve), UInt64(0), String(curves))


# Behaviour: check 4 gates nothing in the placer, on its boundary: a class whose last 16 runs held 12 usable series (the burst
# class after 4 runs with none) is booked by its curve (a second job of it is refused beside the running one: the bursts meet),
# and so is the same class at 11 (a fifth run with none), where the gate booked it flat and placed the job on 62 000 m of flat
# numbers. Catches a check 4 that still turns the class flat.
def test_a_class_with_11_usable_series_books_its_curve_as_with_12() raises:
    for runs_without in range(4, 6):
        var tables = Tables()
        var engine = bursts(tables, mode(Curves.On), CurveSettings(), names_of("a"))
        for n in range(runs_without):
            var run = without_series(tables, "early-none-" + String(n), "early")
            assert_true(observe(engine.sizes, run, run_booking()), String(n))
        var early = queued_of(tables, "new-early", "early")
        var done = walk(engine, jobs_of(early), names_of("a"), NOW_MS)
        assert_equal(len(done.placed), 0, String(runs_without) + " runs with no series")


# Behaviour: the limit of a curve host and of a host the scheduler judges: a curve host is held to its cores (88 000 m) whatever
# the CPU slack says, at the default 1.1 and at 1.0, and the limit of a host judged by the scheduler's own test (`limit_of`) is
# its cores times the slack (96 800 m and 88 000 m). Catches a curve limit that applies the slack, and a slack setting that
# stops reaching the hosts that are not judged by curve.
def test_the_limit_of_a_curve_host_is_its_cores_whatever_the_cpu_slack_says() raises:
    _limits(100, 96_800)
    _limits(0, 88_000)


def _limits(permille: UInt32, slacked: UInt64) raises:
    var settings = mode(Curves.On)
    settings.load = LoadConfig.default()
    settings.load.s_cpu_permille = permille
    var engine = engine_in(settings^, CurveSettings(), names_of("a"))
    var table = table_of(engine, host("a"), at(NOW_MS))
    assert_equal(table.limit(), UInt64(88_000), "slack " + String(permille))
    var limits = limit_of(engine, worker(host("a")))
    assert_equal(limits[0], UInt64(88_000), "slack " + String(permille))
    assert_equal(limits[1], slacked, "slack " + String(permille))


# Behaviour: the table of a host the scheduler does not know (a name no host registered under): no cores (limit 0), no leases, a
# sum of 0 at every offset and no reading to correct it, and the host's limits (0 and 0). Catches a table of an unknown host
# that borrows another host's cores or reading, or one that fails the walk instead of being empty.
def test_the_table_of_a_host_the_scheduler_does_not_know_is_empty() raises:
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    var ghost = host("ghost")
    var table = table_of(engine, ghost, at(NOW_MS))
    assert_equal(table.limit(), UInt64(0))
    assert_equal(table.leases(), UInt64(0))
    assert_equal(table.peak().total, UInt64(0))
    var projected = table.projected()
    assert_equal(len(projected), PREDICTION_SLOTS)
    for slot in projected:
        assert_equal(slot, UInt64(0))
    var limits = limit_of(engine, worker(ghost))
    assert_equal(limits[0], UInt64(0))
    assert_equal(limits[1], UInt64(0))


def _packed(mut tables: Tables) raises -> Engine:
    """A host `a` with 69 000 m of jobs placed and not started, each predicted for 62 s, and `early` taught: a job of `early` (1000 m flat) fits flat (70 000 m of 96 800) and not by curve (91 000 m at its burst, over the 88 000 m of the host's cores)."""
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    teach_bursts(engine, tables)
    for n in range(3):
        live(engine, "a", "fill-" + String(n), 23_000, no_class(), unstarted())
    return engine^


# Behaviour: a job whose curve fits no host is tested by its curve at every walk, however long it has waited: on the packed host,
# the job of `early` is placed by no walk at once, 29.999 s, 30 s, 31 s or an hour later, and each walk refuses it as `cpu-curve`
# with its burst of 22 000 m as its new figure (69 000 m counted, the limit the host's 88 000 m), never its flat 1000 m; a walk
# after the running jobs left places it. Catches a job tested with its flat number after a wait.
def test_a_job_whose_curve_fits_no_host_is_tested_by_its_curve_however_long_it_waits() raises:
    var tables = Tables()
    var engine = _packed(tables)
    var early = queued_of(tables, "new-early", "early")
    var waits = List[UInt64]()
    waits.append(0)
    waits.append(29_999)
    waits.append(30_000)
    waits.append(31_000)
    waits.append(3_600_000)
    for waited in waits:
        var label = "after " + String(waited) + " ms"
        var done = walk(engine, jobs_of(early), names_of("a"), NOW_MS + waited)
        assert_equal(len(done.placed), 0, label)
        assert_texts(done.waiting_text(), names_of("new-early:true"), label)
        var refused = take_refused(engine).latest(host("a"), RefusalKind.CpuCurve)
        assert_true(Bool(refused), label)
        assert_equal(String(refused.value().job.as_str()), "new-early", label)
        assert_equal(refused.value().refusal.counted, UInt64(69_000), label)
        assert_equal(refused.value().refusal.new, UInt64(22_000), label)
        assert_equal(refused.value().refusal.limit, LIMIT, label)
    for n in range(3):
        var fill = JobId.parse("fill-" + String(n))
        job_failed(engine, fill)
        _ = engine.book.live.remove(fill)
    var last = walk(engine, jobs_of(early), names_of("a"), NOW_MS + 3_601_000)
    assert_texts(last.placed_text(), names_of("new-early@a"))


def _with_small(held: UInt64, mut tables: Tables) raises -> Engine:
    """The packed host `a` and the host `s` of 16 cores and 64 GiB, with a job of no class booking `held` millicores on `s` (none at 0)."""
    var engine = _packed(tables)
    host_up(engine, host("s"), capped_shape(16_000, 64 * GIB), at(0))
    if held > 0:
        live(engine, "s", "s-held", held, no_class(), unstarted())
    return engine^


# Behaviour: a curve whose peak is above a host's cores books there its own peak held to the host's cores, never its flat number.
# The burst of `early` (22 000 m) is above the 16 000 m of `s`, whose limit is those 16 000 m: with `a` packed, the job is placed
# on an empty `s` (16 000 m at its burst) and refused beside a job of 1000 m as `cpu-curve` with 1000 m counted and 16 000 m new
# at 20 000 ms, and beside one of 2000 m with 2000 m counted; once placed, `s`'s sum has it at 16 000 m over its burst and a
# quarter core elsewhere. Catches a curve that fits no host for ever because its peak is above every host it can run on, and a
# held figure that is not its peak (its flat number, or nothing).
def test_a_curve_above_a_hosts_cores_books_the_hosts_cores_there() raises:
    _small_host(0, True)
    _small_host(1_000, False)
    _small_host(2_000, False)


def _small_host(held: UInt64, placed: Bool) raises:
    var label = "beside " + String(held) + " m"
    var tables = Tables()
    var engine = _with_small(held, tables)
    var early = queued_of(tables, "new-early", "early")
    var done = walk(engine, jobs_of(early), names_of("a", "s"), NOW_MS)
    if placed:
        assert_texts(done.placed_text(), names_of("new-early@s"), label)
    else:
        assert_equal(len(done.placed), 0, label)
    var on_s = take_refused(engine).latest(host("s"), RefusalKind.CpuCurve)
    if placed:
        assert_false(Bool(on_s), label)
    else:
        assert_true(Bool(on_s), label)
        assert_equal(String(on_s.value().job.as_str()), "new-early", label)
        assert_equal(on_s.value().refusal.counted, held, label)
        assert_equal(on_s.value().refusal.new, UInt64(16_000), label)
        assert_equal(on_s.value().refusal.limit, UInt64(16_000), label)
    var table = table_of_host(engine, "s")
    var at_burst = held + (UInt64(16_000) if placed else UInt64(0))
    assert_equal(table.total_at(20_000), at_burst, label)
    var before = held + (UInt64(250) if placed else UInt64(0))
    assert_equal(table.total_at(0), before, label)


def main() raises:
    test_a_host_refuses_a_second_job_whose_burst_would_meet_the_first_and_takes_one_whose_burst_is_later()
    test_only_the_hosts_the_settings_name_are_judged_by_curve()
    test_a_job_whose_curve_fits_every_point_is_placed_past_the_flat_sum_on_a_curve_host()
    test_a_class_with_11_usable_series_books_its_curve_as_with_12()
    test_the_limit_of_a_curve_host_is_its_cores_whatever_the_cpu_slack_says()
    test_the_table_of_a_host_the_scheduler_does_not_know_is_empty()
    test_a_job_whose_curve_fits_no_host_is_tested_by_its_curve_however_long_it_waits()
    test_a_curve_above_a_hosts_cores_books_the_hosts_cores_there()
    print("test_curve_room: PASS")
