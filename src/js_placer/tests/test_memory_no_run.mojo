# =============================================================================
# test_memory_no_run.mojo: a running job whose class, target class and kind have
# kept no memory run, under `--placement-curves on`: it is its flat figure for as
# long as it runs, or its own fresh report for as long as it runs when that is larger (the
# larger of the two at every offset, for its life), so a report only raises it and never
# lowers it; a queued job is tested by the term it is charged once placed; and a class with
# no run is never charged a cold figure or a margin.
#
# The port of crates/js-sched-placer/src/memory_no_run_tests.rs: the tests
# nohist_has_no_kept_run_and_a_flat_figure_of_2_gib_for_its_life,
# a_job_of_a_class_with_no_kept_run_is_charged_its_report_for_its_life,
# a_job_of_a_class_with_no_kept_run_the_reading_saw_is_netted_by_its_report,
# a_job_of_a_class_with_no_kept_run_is_its_flat_figure_unless_a_fresh_report_above_it_raises_it,
# a_job_admitted_by_the_walk_never_puts_its_host_over_the_limit_once_charged and
# a_memory_curve_refusal_counts_what_the_jobs_that_named_their_memory_hold.
#
# The scene is the memory sum's own (`testing_memory.mojo`), with one more class,
# `nohist`, taught four runs that each peaked at 2 GiB and recorded no memory
# series: its flat figure is 2 GiB and it has kept no memory run.
#
# Differences from Rust:
#
#   - The rig is `testing_memory.mojo`'s; a tuple argument is separate arguments.
#   - `Engine::jobs_memory_heard` is `jobs_memory_heard(engine, host, reports, now)`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, JobId, JobRecord
from js_placer.engine import Engine
from js_placer.engine_memory import jobs_memory_heard
from js_placer.memory_charge import HostCharge
from js_placer.sizes_base import key_of
from js_placer.sizes_class import Curves
from js_placer.sizes_observe_on import observe
from js_placer.sizes_profile_on import memory_charge_of
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import memory_run, peak_run, queued_of, run_booking
from js_placer.testing_memory import (
    BIG,
    MemoryRefusal,
    assert_list,
    assert_refusal,
    bytes_list,
    charge,
    hear,
    memory_refusal,
    memory_refusal_at,
    ms_list,
    naming,
    names_of,
    offer_a,
    open_of,
    placed_on,
    running,
    walk,
    world,
)
from js_sched.ordered import OrderedMap
from js_sizing import GIB, faded

# The farm time of the walks, in milliseconds.
comptime NOW_MS: UInt64 = 5_000_000
# The flat figure of `nohist`: the mean of its peaks.
comptime FLAT: UInt64 = 2 * GIB
# What the running job of `nohist` reports holding in the tests that give it a report.
comptime REPORT: UInt64 = 20 * GIB


def _keep_a(mut engine: Engine) raises:
    # A job `keeper` live on `a` that books and holds no memory, has no class and started 600 s before `NOW_MS`, before every reading here: a reading no job ran in is the host's own use and never raises the sum, so a test that needs a reading of 1 GiB to count in full holds the keeper, which adds nothing of its own to the sum.
    _ = running(engine, "a", "keeper", Optional[JobRecord](), 0, Optional[UInt64](600_000))


struct _Scene(Movable):
    var engine: Engine
    var tables: Tables

    def __init__(out self) raises:
        # An engine over host `a`, its memory judged by curve, taught the memory charge's four classes and four runs of `nohist` that each peaked at `FLAT` and kept no memory series.
        var w = world(Curves.On, naming(names_of("a")), names_of("a"), BIG)
        for n in range(4):
            var run = peak_run(w.tables, "nohist-" + String(n), "nohist", FLAT)
            assert_true(observe(w.engine.sizes, run, run_booking()))
        self.tables = Tables()
        self.engine = w^.split(self.tables)


def _reports_of(report: Optional[UInt64]) -> OrderedMap[String, UInt64]:
    var reports = OrderedMap[String, UInt64]()
    if report:
        reports.insert(String("big-1"), report.value())
    return reports^


def _big_on_a(mut scene: _Scene, age_ms: UInt64, report: Optional[UInt64]) raises -> Booked:
    # The job `big-1` of `nohist`, `age_ms` old and booking `FLAT`, live on `a`; its agent's beat at `NOW_MS - 1_000` reports it holding `report` (none: names nothing of it).
    var model = queued_of(scene.tables, "model", "nohist")
    var booked = running(scene.engine, "a", "big-1", Optional[JobRecord](model^), FLAT, Optional[UInt64](age_ms))
    jobs_memory_heard(scene.engine, host("a"), _reports_of(report), at(NOW_MS - 1_000))
    return booked^


def _faded_to(correction: Int64, ms: UInt64) -> UInt64:
    # `correction` faded to `ms` ahead, as the sum fades it, in bytes.
    return UInt64(faded(correction, ms))


def _big_at(held: HostCharge, offsets_ms: List[UInt64]) raises -> List[UInt64]:
    # `big-1`'s term in `held` at each of `offsets_ms` ahead.
    var job = JobId.parse("big-1")
    var out = List[UInt64]()
    for ms in offsets_ms:
        out.append(held.job_at(job, ms).value())
    return out^


def _on_a(var booked: Booked) -> List[Tuple[String, Booked]]:
    var out = List[Tuple[String, Booked]]()
    out.append(Tuple[String, Booked](String("a"), booked^))
    return out^


def _no_booked() -> List[Tuple[String, Booked]]:
    return List[Tuple[String, Booked]]()


def _one(var job: JobRecord) -> List[JobRecord]:
    var out = List[JobRecord]()
    out.append(job^)
    return out^


# Asserts the rig: `nohist` has kept no memory run, and a queued job of it is tested by its flat
# figure, 2 GiB, for its life: at 0, just before and at 62 s, and an hour on. Catches a rig in
# which `nohist` has a curve, so the tests here would not reach the branch of a class with no kept
# run, and a flat figure that is charged for 62 s only, so that a job that outlives it counts 0
# while it still holds its memory.
def test_nohist_has_no_kept_run_and_a_flat_figure_of_2_gib_for_its_life() raises:
    var scene = _Scene()
    var probe = queued_of(scene.tables, "probe", "nohist")
    var key = key_of(probe)
    assert_false(Bool(memory_charge_of(scene.engine.sizes, key, FLAT, at(NOW_MS))))
    hear(scene.engine, "a", 1, GIB, NOW_MS - 1_000)
    var open = open_of(offer_a(Optional[UInt64](20 * GIB)))
    _ = walk(scene.engine, _one(probe^), open, _no_booked(), NOW_MS)
    var held = charge(scene.engine, "a").value().copy()
    var job = JobId.parse("probe")
    var offsets = ms_list(0, 61_999, 62_000, 3_600_000)
    for ms in offsets:
        assert_equal(held.job_at(job, ms).value(), FLAT)


# Asserts a running job of a class with no kept run, and no target class, that reports holding 20
# GiB by a fresh report while its flat figure is 2 GiB, is charged its 20 GiB report at every
# offset, now, 20 s, 61,999 ms, 62 s and an hour on, as the larger of its flat 2 GiB and the
# report; and that the walk then refuses a queued job of 2 GiB on a host that books 22 GiB,
# counting 21 GiB (the 20 GiB and the 1 GiB the reading showed before the job started, which
# counts in full because a `keeper` job of nothing, started before the reading, is on the host).
# Catches the job charged its flat 2 GiB while it holds 20 GiB, which counted 3 GiB and placed the
# queued job beside it, and a report faded away to the flat figure after 62 s.
def test_a_job_of_a_class_with_no_kept_run_is_charged_its_report_for_its_life() raises:
    var scene = _Scene()
    hear(scene.engine, "a", 1, GIB, NOW_MS - 10_000)
    _keep_a(scene.engine)
    var booked = _big_on_a(scene, 5_000, Optional[UInt64](REPORT))
    var queued = _one(queued_of(scene.tables, "q-1", "nohist"))
    var open = open_of(offer_a(Optional[UInt64](22 * GIB)))
    var decided = walk(scene.engine, queued, open, _on_a(booked^), NOW_MS)
    assert_equal(len(placed_on(decided)), 0)
    var held = charge(scene.engine, "a").value().copy()
    var offsets = ms_list(0, 20_000, 61_999, 62_000, 3_600_000)
    assert_list(_big_at(held, offsets), bytes_list(REPORT, REPORT, REPORT, REPORT, REPORT))
    var refused = memory_refusal(scene.engine, "a")
    assert_refusal(
        refused, Optional[MemoryRefusal](MemoryRefusal(String("q-1"), REPORT + GIB, FLAT, 22 * GIB, 0, 0))
    )


# Asserts a job of a class with no kept run that the reading saw is netted from it by its report:
# 300 s old and reporting 20 GiB on a host whose reading shows 21 GiB, it is charged 20 GiB now and
# the host term is the 1 GiB beyond it, so the sum is the reading at offset 0 and the readings'
# correction in it is the job's 18 GiB above its flat figure and the 1 GiB. Catches the reading
# netted by the flat 2 GiB, which leaves the job's 18 GiB beyond it in the host term as well as in
# the job's, and a job whose report is not held for its life. The job is charged 20 GiB an hour
# on too.
def test_a_job_of_a_class_with_no_kept_run_the_reading_saw_is_netted_by_its_report() raises:
    var scene = _Scene()
    hear(scene.engine, "a", 1, REPORT + GIB, NOW_MS - 1_000)
    var booked = _big_on_a(scene, 300_000, Optional[UInt64](REPORT))
    var open = open_of(offer_a(Optional[UInt64](40 * GIB)))
    _ = walk(scene.engine, List[JobRecord](), open, _on_a(booked^), NOW_MS)
    var held = charge(scene.engine, "a").value().copy()
    assert_list(_big_at(held, ms_list(0, 3_600_000)), bytes_list(REPORT, REPORT))
    assert_equal(held.total_at(0), REPORT + GIB)
    var beyond = Int64(REPORT - FLAT + GIB)
    assert_equal(held.correction_at(0), beyond)


def _charged_with(report: Optional[UInt64], report_age_ms: UInt64) raises -> UInt64:
    # What `big-1`, 300 s old, is charged now when its beat reports `report`, heard `report_age_ms` before the walk, on a host whose reading shows 1 GiB.
    var scene = _Scene()
    hear(scene.engine, "a", 1, GIB, NOW_MS - 1_000)
    var model = queued_of(scene.tables, "model", "nohist")
    var booked = running(
        scene.engine, "a", "big-1", Optional[JobRecord](model^), FLAT, Optional[UInt64](300_000)
    )
    jobs_memory_heard(scene.engine, host("a"), _reports_of(report), at(NOW_MS - report_age_ms))
    var open = open_of(offer_a(Optional[UInt64](40 * GIB)))
    _ = walk(scene.engine, List[JobRecord](), open, _on_a(booked^), NOW_MS)
    return _big_at(charge(scene.engine, "a").value().copy(), ms_list(0))[0]


# Asserts a job of a class with no kept run is its flat figure, 2 GiB, now when it has no fresh
# report: none at all, or one 16 s old (past the 15 s a report stays fresh); and that a fresh
# report above it (20 GiB) is charged, while one equal to it (2 GiB) or below it (1 GiB) leaves the
# flat figure. Catches a stale report taken for a fresh one, and a report below the flat figure
# that lowers the term.
def test_a_job_of_a_class_with_no_kept_run_is_its_flat_figure_unless_a_fresh_report_above_it_raises_it() raises:
    assert_equal(_charged_with(Optional[UInt64](), 1_000), FLAT)
    assert_equal(_charged_with(Optional[UInt64](REPORT), 16_000), FLAT)
    assert_equal(_charged_with(Optional[UInt64](REPORT), 15_000), REPORT)
    assert_equal(_charged_with(Optional[UInt64](GIB), 1_000), FLAT)
    assert_equal(_charged_with(Optional[UInt64](FLAT), 1_000), FLAT)


def _teach_mixed(mut engine: Engine, mut tables: Tables) raises:
    # Teaches `mixed` 24 runs: twelve hold 2 GiB for 20 s and end; twelve hold 2 GiB for 20 s and then 10 GiB to their 60th second. From its 20th second a job of it is charged 10 GiB, the mean of the runs still running then (the twelve that ended are left out).
    var short = List[UInt32]()
    for _ in range(20):
        short.append(2_048)
    var long = short.copy()
    for _ in range(40):
        long.append(10_240)
    for n in range(24):
        var id = "mixed-" + (String("0") if n < 10 else String("")) + String(n)
        var points = short.copy() if n % 2 == 0 else long.copy()
        var run = memory_run(tables, id, "mixed", points)
        assert_true(observe(engine.sizes, run, run_booking()))


# Asserts the walk charges a job it places by the curve it tested it by, so no offset of its
# host's sum is over the limit once the jobs are added: on a host that books 21 GiB and shows
# 1 GiB, of three queued jobs of `mixed` (2 GiB for 20 s, then 10 GiB to 60 s) the first two are
# placed (20 GiB for the last 40 s, and the reading's faded 154 MiB beside it) and the third is
# refused at offset 20 000 ms with that counted, 10 GiB new and 21 GiB the limit; after the walk
# the sum's peak, 20 GiB and the reading's 154 MiB, is within the limit. The host holds a `keeper`
# job of nothing that started before the reading, so the reading counts in full. Catches a job
# charged the mean with the ended runs counted 0 (5 GiB: the third would be placed and the jobs
# would later count 30 GiB) and a job charged its first seconds (2 GiB) for its life.
def test_a_job_admitted_by_the_walk_never_puts_its_host_over_the_limit_once_charged() raises:
    var scene = _Scene()
    _teach_mixed(scene.engine, scene.tables)
    hear(scene.engine, "a", 1, GIB, NOW_MS - 1_000)
    _keep_a(scene.engine)
    var queued = List[JobRecord]()
    queued.append(queued_of(scene.tables, "q-1", "mixed"))
    queued.append(queued_of(scene.tables, "q-2", "mixed"))
    queued.append(queued_of(scene.tables, "q-3", "mixed"))
    var limit = 21 * GIB
    var open = open_of(offer_a(Optional[UInt64](limit)))
    var decided = walk(scene.engine, queued, open, _no_booked(), NOW_MS)
    var placed = placed_on(decided)
    assert_equal(len(placed), 2)
    assert_equal(placed[0], "q-1@a")
    assert_equal(placed[1], "q-2@a")
    var after = charge(scene.engine, "a").value().copy()
    var reading = _faded_to(Int64(GIB), 20_000)
    assert_equal(after.peak().total, 20 * GIB + reading)
    assert_true(after.peak().total <= limit)
    assert_equal(after.total_at(0), 5 * GIB)
    var found = memory_refusal_at(scene.engine, "a")
    assert_refusal(
        found,
        Optional[MemoryRefusal](
            MemoryRefusal(String("q-3"), 20 * GIB + reading, 10 * GIB, limit, 20_000, Int128(reading))
        ),
    )


# Asserts a refusal counts what jobs that named their memory report holding: on a host that books
# 20 GiB, `named-1` named 2 GiB and holds 6 GiB, `named-2` named 1 GiB and holds 2 GiB, and `run-1`
# of `compile`, 30 s old, reports nothing, with a reading of 12 GiB. The named jobs are their
# reports for their lives (6 GiB and 2 GiB, each above its name, at 0 and an hour on), so the sum
# is 12 GiB at offset 0 and a queued job of `compile` (10 GiB now) is refused there with 12 GiB
# counted and 8 GiB of correction (4 GiB and 1 GiB above the two names, and the 3 GiB of the
# reading beyond what the three are predicted to hold). Catches a named job charged what it named
# while it holds more, which counted 4 GiB less, and a report faded away after 62 s.
def test_a_memory_curve_refusal_counts_what_the_jobs_that_named_their_memory_hold() raises:
    var scene = _Scene()
    hear(scene.engine, "a", 1, 12 * GIB, NOW_MS - 1_000)
    var named_1 = running(
        scene.engine, "a", "named-1", Optional[JobRecord](), 2 * GIB, Optional[UInt64](60_000)
    )
    var named_2 = running(scene.engine, "a", "named-2", Optional[JobRecord](), GIB, Optional[UInt64](60_000))
    var model = queued_of(scene.tables, "model", "compile")
    var run_1 = running(
        scene.engine, "a", "run-1", Optional[JobRecord](model^), 12 * GIB, Optional[UInt64](30_000)
    )
    var reports = OrderedMap[String, UInt64]()
    reports.insert(String("named-1"), 6 * GIB)
    reports.insert(String("named-2"), 2 * GIB)
    jobs_memory_heard(scene.engine, host("a"), reports, at(NOW_MS - 1_000))
    var queued = _one(queued_of(scene.tables, "c-1", "compile"))
    var open = open_of(offer_a(Optional[UInt64](20 * GIB)))
    var booked = _on_a(named_1^)
    booked.append(Tuple[String, Booked](String("a"), named_2^))
    booked.append(Tuple[String, Booked](String("a"), run_1^))
    var decided = walk(scene.engine, queued, open, booked, NOW_MS)
    assert_equal(len(placed_on(decided)), 0)
    var held = charge(scene.engine, "a").value().copy()
    assert_equal(held.job_at(JobId.parse("named-1"), 3_600_000).value(), 6 * GIB)
    assert_equal(held.job_at(JobId.parse("named-2"), 3_600_000).value(), 2 * GIB)
    var refused = memory_refusal_at(scene.engine, "a")
    assert_refusal(
        refused,
        Optional[MemoryRefusal](MemoryRefusal(String("c-1"), 12 * GIB, 10 * GIB, 20 * GIB, 0, Int128(8 * GIB))),
    )


def main() raises:
    test_nohist_has_no_kept_run_and_a_flat_figure_of_2_gib_for_its_life()
    test_a_job_of_a_class_with_no_kept_run_is_charged_its_report_for_its_life()
    test_a_job_of_a_class_with_no_kept_run_the_reading_saw_is_netted_by_its_report()
    test_a_job_of_a_class_with_no_kept_run_is_its_flat_figure_unless_a_fresh_report_above_it_raises_it()
    test_a_job_admitted_by_the_walk_never_puts_its_host_over_the_limit_once_charged()
    test_a_memory_curve_refusal_counts_what_the_jobs_that_named_their_memory_hold()
    print("test_memory_no_run: PASS")
