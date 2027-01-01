# =============================================================================
# test_memory_own_reading.mojo: a running job's own reading in its host's memory
# sum: a job with a fresh report of its own is charged, at every offset up to its
# predicted end, the larger of its class's curve there and the report, and nothing
# past that end; a job that has outlived every run of its class is charged the
# larger of its flat figure and its report for its life. A report only raises the
# charge, and the host term nets the report, so the job's bytes are counted once.
#
# The port of crates/js-sched-placer/src/memory_own_reading_tests.rs: the tests
# a_job_holding_more_than_its_curve_is_charged_its_report_until_its_predicted_end,
# a_job_s_report_is_not_added_to_its_curve_s_later_rise,
# a_job_reporting_less_than_its_curve_is_charged_its_curve,
# a_job_whose_next_report_falls_is_charged_its_curve_again,
# an_overdue_job_is_charged_the_larger_of_its_flat_figure_and_its_report_for_life,
# the_host_term_nets_the_job_s_report_so_its_bytes_are_counted_once and
# a_queued_job_whose_peak_comes_576_s_ahead_meets_the_running_job_s_report_there.
#
# The classes' runs are 8 s a point of memory in MiB (a series' granularity is a
# power of two), and every step of their curves falls on a whole multiple of 32 s
# from a run's start; each job here is 96 s old at the walk, so a step stays where
# it is if the curve keeps a coarser period.
#
# Differences from Rust:
#
#   - The rig is js_placer.testing_memory_sum; a tuple argument is separate
#     arguments, and `running` is `_running`, answering a `World`.
#   - The figures of the latest `memory-curve` refusal of host `a` are read into a
#     `_Walked` with the placements.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobRecord
from js_placer.engine_predict import take_refused
from js_placer.sizes_class import Curves
from js_placer.testing import host
from js_placer.testing_curves import queued_of
from js_placer.testing_memory import World, assert_list, ms_list
from js_placer.testing_memory_sum import (
    NOW_MS,
    hear_used,
    live_on,
    place_on_a,
    report_held,
    reports_of,
    sum_of,
    sum_world,
    teach_run,
    term_of,
)
from js_sched import RefusalKind
from js_sizing import GIB

comptime AGE_MS: UInt64 = 96_000
"""The age of each running job at the walk, in milliseconds."""
comptime LEFT_MS: UInt64 = 800_000
"""What a job of `steady` or `grows` 96 s old has left of its class's runs, in milliseconds: the runs are 896 s long."""
comptime RISES_MS: UInt64 = 416_000
"""Where the curve of a job of `grows` 96 s old rises from 10 GiB to 40 GiB, in milliseconds ahead: its runs rise 512 s after their start."""
comptime LATE_PEAK_MS: UInt64 = 576_000
"""Where the curve of a queued job of `late` peaks, in milliseconds after its start."""


def _eights(points: Int, mib: UInt32) -> List[UInt32]:
    # `points` points of `mib` MiB, eight seconds a point.
    var out = List[UInt32]()
    for _ in range(points):
        out.append(mib)
    return out^


def _joined(a: List[UInt32], b: List[UInt32]) -> List[UInt32]:
    var out = a.copy()
    for v in b:
        out.append(v)
    return out^


def _teach_four(mut w: World, class_: String, points: List[UInt32]) raises:
    # Teaches `class_` four runs of `points`, eight seconds a point, the last ending a second before the walk: alike, so the class's curve is the series itself.
    for n in range(4):
        var id = class_ + "-" + String(n)
        teach_run(w.engine, w.tables, id, class_, 8, points, NOW_MS - UInt64(4 - n) * 1_000)


def _running(curves: Curves, job: String, class_: String) raises -> World:
    # An engine in mode `curves` taught `steady` (10 GiB for 896 s), `grows` (10 GiB for 512 s, then 40 GiB for 384 s), `short` (2 GiB for 64 s) and `late` (1 MiB for 576 s, then 20 GiB for 64 s), with the job `job` of `class_`, booked 2 GiB, 96 s old on host `a`.
    var w = sum_world(curves)
    _teach_four(w, "steady", _eights(112, 10 * 1024))
    _teach_four(w, "grows", _joined(_eights(64, 10 * 1024), _eights(48, 40 * 1024)))
    _teach_four(w, "short", _eights(8, 2 * 1024))
    _teach_four(w, "late", _joined(_eights(72, 1), _eights(8, 20 * 1024)))
    var model = queued_of(w.tables, class_ + "-model", class_)
    _ = live_on(w.engine, "a", job, Optional[JobRecord](model^), 2 * GIB, AGE_MS)
    return w^


def _charged(job: String, class_: String, reported: Optional[UInt64], used: UInt64, offsets_ms: List[UInt64]) raises -> List[UInt64]:
    # What the job `job` of `class_`, reporting `reported` (none: no report), is charged at each of `offsets_ms` ahead on a host read at `used`.
    var w = _running(Curves.Shadow, job, class_)
    if reported:
        report_held(w.engine, "a", reports_of(job, reported.value()))
    hear_used(w.engine, "a", used, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    return term_of(sum_of(w.engine, "a"), job, offsets_ms)


def _gibs(*counts: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for c in counts:
        out.append(c * GIB)
    return out^


# Asserts a job that holds more than its curve is charged what it holds at every offset up to its
# predicted end: a job of `steady` (10 GiB to 800 s ahead) that reports 27 GiB is 27 GiB now, at
# 62 s, at 600 s and at the last millisecond of its curve, and nothing from 800 s. Catches the
# report's excess faded out over 62 s, which charges the job 10 GiB from then on while it holds 27.
def test_a_job_holding_more_than_its_curve_is_charged_its_report_until_its_predicted_end() raises:
    var at = ms_list(0, 2_000, 62_000, 600_000, Int(LEFT_MS) - 1, Int(LEFT_MS))
    var terms = _charged("holder", "steady", Optional[UInt64](27 * GIB), 27 * GIB, at)
    assert_list(terms, _gibs(27, 27, 27, 27, 27, 0))


# Asserts the report is not added to the curve's later rise: a job of `grows` that reports 27 GiB
# is 27 GiB until its curve rises to 40 GiB 416 s ahead and 40 GiB from there to its end, not
# 27 GiB plus the curve's rise (57 GiB) or plus the curve (67 GiB). Catches a term that is the
# curve plus the report's excess.
def test_a_job_s_report_is_not_added_to_its_curve_s_later_rise() raises:
    var at = ms_list(0, 62_000, Int(RISES_MS) - 1, Int(RISES_MS), Int(LEFT_MS) - 1, Int(LEFT_MS))
    var terms = _charged("grower", "grows", Optional[UInt64](27 * GIB), 27 * GIB, at)
    assert_list(terms, _gibs(27, 27, 27, 40, 40, 0))


# Asserts a report below the curve leaves the job charged its curve: a job of `grows` that reports
# 4 GiB is 10 GiB now and at 62 s and 40 GiB from 416 s, as a job with no report is. Catches a
# report that lowers the term (4 GiB now, fading back to the curve).
def test_a_job_reporting_less_than_its_curve_is_charged_its_curve() raises:
    var at = ms_list(0, 2_000, 62_000, Int(RISES_MS))
    var gib = _gibs(10, 10, 10, 40)
    var reported = _charged("lower", "grows", Optional[UInt64](4 * GIB), 4 * GIB, at)
    assert_list(reported, gib, "reported")
    var silent = _charged("lower", "grows", Optional[UInt64](), 4 * GIB, at)
    assert_list(silent, gib, "silent")


# Asserts the charge follows the job's next fresh report down: a job of `steady` that reported
# 27 GiB is 27 GiB 600 s ahead; once its host's next beat reports it at 10 GiB it is its curve,
# 10 GiB, now and 600 s ahead, and at 3 GiB still its curve. Catches a report kept as a high-water
# mark after the job let its memory go.
def test_a_job_whose_next_report_falls_is_charged_its_curve_again() raises:
    var w = _running(Curves.Shadow, "holder", "steady")
    report_held(w.engine, "a", reports_of("holder", 27 * GIB))
    hear_used(w.engine, "a", 27 * GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var at = ms_list(0, 600_000)
    assert_list(term_of(sum_of(w.engine, "a"), "holder", at), _gibs(27, 27))
    var fallen = _gibs(10, 3)
    for n in range(2):
        report_held(w.engine, "a", reports_of("holder", fallen[n]))
        var charge = sum_of(w.engine, "a")
        assert_list(term_of(charge, "holder", at), _gibs(10, 10), String(fallen[n]))


# Asserts a job that has outlived every run of its class is charged the larger of its flat figure
# and its report for as long as it runs: a job of `short` (runs of 64 s at 2 GiB) 96 s old that
# reports 27 GiB is 27 GiB now, 600 s ahead and a day ahead; one that reports 1 GiB, or none, is
# its flat figure, 2 GiB, at each. Catches the overdue job's report faded to its flat figure after
# 62 s, and a report that lowers it.
def test_an_overdue_job_is_charged_the_larger_of_its_flat_figure_and_its_report_for_life() raises:
    var at = ms_list(0, 62_000, 600_000, 86_400_000)
    var over = _charged("overdue", "short", Optional[UInt64](27 * GIB), 27 * GIB, at)
    assert_list(over, _gibs(27, 27, 27, 27), "over")
    var under = _charged("overdue", "short", Optional[UInt64](GIB), GIB, at)
    assert_list(under, _gibs(2, 2, 2, 2), "under")
    var silent = _charged("overdue", "short", Optional[UInt64](), GIB, at)
    assert_list(silent, _gibs(2, 2, 2, 2), "silent")


def _totals(reported: UInt64) raises -> List[UInt64]:
    # The host's total now and 600 s ahead, when the job reports `reported` on a host read at 30 GiB.
    var w = _running(Curves.Shadow, "holder", "steady")
    report_held(w.engine, "a", reports_of("holder", reported))
    hear_used(w.engine, "a", 30 * GIB, NOW_MS - 1_000)
    hear_used(w.engine, "b", GIB, NOW_MS - 1_000)
    var charge = sum_of(w.engine, "a")
    var out = List[UInt64]()
    out.append(charge.total_at(0))
    out.append(charge.total_at(600_000))
    return out^


# Asserts the host term nets a job's report, so the bytes the job holds are counted once: a job of
# `steady` that reports 27 GiB on a host read at 30 GiB (the job started before the reading) makes
# a total of 30 GiB now (the job's 27 GiB and the 3 GiB the reading shows beyond it), and 27 GiB
# 600 s ahead, once the host term has faded. The same job reporting 4 GiB on a host read at 30 GiB
# is charged its curve, 10 GiB, beside the 26 GiB the reading shows beyond its report: 36 GiB now.
# Catches the host term taken against the raised term (a total of 30 GiB now whatever the job
# reports, the job's own 23 GiB beyond its report hidden in it) and a report counted in the job's
# term and again in the host term (57 GiB).
def test_the_host_term_nets_the_job_s_report_so_its_bytes_are_counted_once() raises:
    assert_list(_totals(27 * GIB), _gibs(30, 27), "27 GiB")
    assert_list(_totals(4 * GIB), _gibs(36, 10), "4 GiB")


struct _Walked(Movable):
    var placed: List[String]
    var counted: Optional[UInt64]
    var new: UInt64
    var limit: UInt64
    var offset_ms: Optional[UInt64]
    var refused: Bool

    def __init__(out self):
        self.placed = List[String]()
        self.counted = Optional[UInt64]()
        self.new = 0
        self.limit = 0
        self.offset_ms = Optional[UInt64]()
        self.refused = False


def _walk(reported: UInt64) raises -> _Walked:
    # A walk of a queued job of `late` over host `a` held to 40 GiB, beside the running job `holder` of `steady` that reports `reported` (and a reading of as much): the placements and the `memory-curve` refusal of `a`.
    var w = _running(Curves.On, "holder", "steady")
    report_held(w.engine, "a", reports_of("holder", reported))
    hear_used(w.engine, "a", reported, NOW_MS - 1_000)
    var queued = List[JobRecord]()
    queued.append(queued_of(w.tables, "q-1", "late"))
    var out = _Walked()
    out.placed = place_on_a(w.engine, queued, 40 * GIB)
    var refused = take_refused(w.engine)
    var latest = refused.latest(host("a"), RefusalKind.MemoryCurve)
    if latest:
        var found = latest.value().copy()
        out.refused = True
        out.counted = Optional[UInt64](found.refusal.counted)
        out.new = found.refusal.new
        out.limit = found.refusal.limit
        if found.refusal.terms:
            out.offset_ms = Optional[UInt64](found.refusal.terms.value().offset_ms)
    return out^


# Asserts a queued job whose peak comes 576 s after its start meets the running job's report
# there: on host `a` held to 40 GiB, a job of `steady` 96 s old reports 27 GiB (the host's reading),
# and a queued job of `late` (1 MiB for 576 s, then 20 GiB for 64 s) is refused as `memory-curve`
# at 576 s ahead, with 27 GiB counted and its 20 GiB new; when the running job reports 10 GiB the
# queued job is placed. Catches a fit that tests a job's later points against the running job's
# curve alone (10 GiB + 20 GiB fits) while the running job holds 27 GiB.
def test_a_queued_job_whose_peak_comes_576_s_ahead_meets_the_running_job_s_report_there() raises:
    var refusing = _walk(27 * GIB)
    assert_equal(len(refusing.placed), 0)
    assert_true(refusing.refused)
    assert_equal(refusing.counted.value(), 27 * GIB)
    assert_equal(refusing.new, 20 * GIB)
    assert_equal(refusing.limit, 40 * GIB)
    assert_true(Bool(refusing.offset_ms))
    assert_equal(refusing.offset_ms.value(), LATE_PEAK_MS)
    var placing = _walk(10 * GIB)
    assert_equal(len(placing.placed), 1)
    assert_equal(placing.placed[0], "q-1@a")
    assert_false(placing.refused)


def main() raises:
    test_a_job_holding_more_than_its_curve_is_charged_its_report_until_its_predicted_end()
    test_a_job_s_report_is_not_added_to_its_curve_s_later_rise()
    test_a_job_reporting_less_than_its_curve_is_charged_its_curve()
    test_a_job_whose_next_report_falls_is_charged_its_curve_again()
    test_an_overdue_job_is_charged_the_larger_of_its_flat_figure_and_its_report_for_life()
    test_the_host_term_nets_the_job_s_report_so_its_bytes_are_counted_once()
    test_a_queued_job_whose_peak_comes_576_s_ahead_meets_the_running_job_s_report_there()
    print("test_memory_own_reading: PASS")
