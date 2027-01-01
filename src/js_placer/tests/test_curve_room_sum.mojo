# =============================================================================
# test_curve_room_sum.mojo: what a curve host's sum is built of and how the walk
# judges a job by it: each live job a term at its own age, a term that ends where
# its class's runs end, the reading's correction, signed and faded out over 62 s,
# and the figures a refusal names. The hosts have 88 cores (88 000 m, the limit of
# a curve host).
#
# The port of the first twelve tests of
# crates/js-sched-placer/src/curve_room_sum_tests.rs, from
# running_jobs_of_different_ages_are_summed_each_at_its_own_age to
# a_refusal_names_the_host_the_sum_the_new_figure_the_offset_and_the_correction.
# The others are in test_curve_room_sum_more.mojo.
#
# Differences from the Rust tests: a placement is the text `job@host`; a table's
# totals are compared as lines of text; a loop over cases is a helper.
# =============================================================================

from js_placer.curves import CurveSettings
from js_placer.engine_hosts import heard
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curve_room import (
    LIMIT,
    NOW_MS,
    Said,
    aged,
    assert_said,
    assert_texts,
    engine_in,
    figures,
    jobs_of,
    live,
    mode,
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
    teach_at,
    teach_bursts,
    totals,
    unstarted,
    walk,
    ms_list,
    busy_until,
)
from js_placer.testing_curves import queued_of, teach
from js_sched import LoadConfig
from js_sched.refusal import RefusalKind
from js_types.sched.usage import NodeLoad
from std.testing import assert_equal, assert_false


# Behaviour: running jobs are summed each at its own age: three jobs of `early` (a burst of 22 000 m from its 20th to its 24th
# second, a quarter core elsewhere, over runs of 140 s) 1 s, 10 s and 18 s old are at their quarter core now (750 m), and their bursts
# come 19 s, 10 s and 2 s ahead and last 4 s each: the sum is 22 500 m from 2 s to 6 s, from 10 s to 14 s and from 19 s to 23 s and
# 750 m between; it peaks at 22 500 m first at 2000 ms. The terms end where the class's runs end for each of them, 139 s, 130 s and
# 122 s ahead: 500 m from 122 s, 250 m from 130 s and nothing from 139 s. Catches jobs charged at the same age, one age's curve for
# all of them, and a term that goes on past the end of its class's runs.
def test_running_jobs_of_different_ages_are_summed_each_at_its_own_age() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    teach_bursts(engine, tables)
    var early = queued_of(tables, "model", "early")
    live(engine, "a", "young", 1_000, of(early), aged(1_000))
    live(engine, "a", "middle", 1_000, of(early), aged(10_000))
    live(engine, "a", "old", 1_000, of(early), aged(18_000))
    var table = sum_of(engine, "a")
    var at_ms = ms_list(0, 1_999, 2_000, 5_999, 6_000, 9_999, 10_000, 13_999, 14_000, 18_999, 19_000, 22_999, 23_000)
    assert_texts(
        totals(table, at_ms),
        figures(750, 750, 22_500, 22_500, 750, 750, 22_500, 22_500, 750, 750, 22_500, 22_500, 750),
    )
    var peak = table.peak()
    assert_equal(peak.total, UInt64(22_500))
    assert_equal(peak.at_ms, UInt64(2_000))
    var ends = ms_list(121_999, 122_000, 129_999, 130_000, 138_999, 139_000)
    assert_texts(totals(table, ends), figures(750, 500, 500, 250, 250, 0))


# Behaviour: a term ends where its class's runs end and a job past them is carried by the reading: four jobs of `brief` (20 000 m for
# the 40 s its runs lasted) 30 s old are 80 000 m for 10 s and nothing after; a job of the class 50 s old has outlived every run and is
# its flat 19 999 m (the median of its runs' means as sampled, a millicore under the 20 000 m they used) for 62 s, and nothing from
# 62 s; under a reading of 50 000 m of that one job its host term is 30 001 m, so the sum is 50 000 m now (the reading), 42 800 m at
# 2 s (19 999 m and 30 001 m at 760 thousandths, rounded up), 37 700 m at 4 s, 20 600 m at 60 s and 0 from 62 s on. Catches a term
# that outlasts the runs it is read from, an outlived job charged nothing, and a reading of such a job that is dropped.
def test_a_term_ends_where_the_runs_end_and_an_outlived_jobs_reading_is_carried_by_the_host_term() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a", "b"))
    teach(engine.sizes, tables, "brief", 24, busy_until(40, 320, 40))
    var brief = queued_of(tables, "model", "brief")
    for n in range(4):
        live(engine, "a", "running-" + String(n), 20_000, of(brief), aged(30_000))
    var a = sum_of(engine, "a")
    assert_texts(totals(a, ms_list(0, 9_999, 10_000, 100_000)), figures(80_000, 80_000, 0, 0))

    live(engine, "b", "gone", 20_000, of(brief), aged(50_000))
    var unread = sum_of(engine, "b")
    assert_texts(totals(unread, ms_list(0, 61_999, 62_000)), figures(19_999, 19_999, 0))

    read_host(engine, "b", 50_000)
    var read = sum_of(engine, "b")
    var offsets = ms_list(0, 2_000, 4_000, 60_000, 61_999, 62_000)
    assert_texts(totals(read, offsets), figures(50_000, 42_800, 37_700, 20_600, 20_600, 0))
    assert_equal(read.correction_at(0), Int64(30_001))
    assert_equal(read.correction_at(2_000), Int64(22_801))
    assert_equal(read.correction_at(62_000), Int64(0))


# Behaviour: a burst a long way ahead is in the sum where it comes and nowhere else, and a job is refused where it meets it: runs of 20
# minutes (read 16 s a point, 75 points, so the class has a curve of period 16 s) of a quarter core with a burst of 22 000 m in the point
# of the 15th minute (896 s to 912 s). Four jobs of that class placed and not started make the sum 1000 m until 896 000 ms, 88 000 m
# for 16 s and 1000 m after; a new job of it is refused as `cpu-curve` with 88 000 m counted and 22 000 m new at offset 896 000 ms, and
# not before (its earlier points fit beside 1000 m), and a job that names 87 000 m, charged for its life, is refused at the same burst
# (88 000 m counted, 87 000 m new). Catches a curve cut off at 128 s, and one that smears its burst over the points before it.
def test_a_burst_in_the_fifteenth_minute_of_a_twenty_minute_class_refuses_at_the_fifteenth_minute_only() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    var points = List[UInt16]()
    for _ in range(75):
        points.append(4)
    points[56] = 352
    teach_at(engine, tables, "long", 24, points, 16)
    var long = queued_of(tables, "model", "long")
    for n in range(4):
        live(engine, "a", "running-" + String(n), 1_000, of(long), unstarted())
    var host_table = sum_of(engine, "a")
    var offsets = ms_list(0, 895_999, 896_000, 911_999, 912_000, 1_199_999, 1_200_000)
    assert_texts(totals(host_table, offsets), figures(1_000, 1_000, 88_000, 88_000, 1_000, 1_000, 0))

    var next = queued_of(tables, "new-long", "long")
    var first = walk(engine, jobs_of(next), names_of("a"), NOW_MS)
    assert_equal(len(first.placed), 0)
    assert_said(said(engine, "a"), Optional[Said](Said("new-long", 88_000, 22_000, LIMIT, 896_000, 0)))

    var beside = named(tables, "named", 87_000)
    var second = walk(engine, jobs_of(beside), names_of("a"), NOW_MS)
    assert_equal(len(second.placed), 0)
    assert_said(said(engine, "a"), Optional[Said](Said("named", 88_000, 87_000, LIMIT, 896_000, 0)))


# Behaviour: a class of runs of 3 s is read at 1 s a point and not smeared into slots of 2 s: the class `first` bursts to 60 000 m in
# its first second and `second` in its second, a quarter core elsewhere. A host holding a running job of `first` at its start takes a
# job of `second` (60 250 m, then 60 250 m, then 500 m: the bursts do not meet), where slots of 2 s would put both bursts at 120 000 m
# in the first slot and refuse it; it refuses a second job of `first` as `cpu-curve` with 60 000 m counted and 60 000 m new at offset
# 0. Catches a class read at a coarser period than its runs have.
def test_two_jobs_whose_one_second_bursts_do_not_meet_fit_a_host_that_two_second_slots_refused() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    var first_points = List[UInt16]()
    first_points.append(960)
    first_points.append(4)
    first_points.append(4)
    var second_points = List[UInt16]()
    second_points.append(4)
    second_points.append(960)
    second_points.append(4)
    teach_at(engine, tables, "first", 24, first_points, 1)
    teach_at(engine, tables, "second", 24, second_points, 1)
    var first = queued_of(tables, "model-first", "first")
    live(engine, "a", "running", 1_000, of(first), unstarted())
    var one = sum_of(engine, "a")
    assert_texts(totals(one, ms_list(0, 999, 1_000, 2_999, 3_000)), figures(60_000, 60_000, 250, 250, 0))

    var again = queued_of(tables, "again", "first")
    var refused = walk(engine, jobs_of(again), names_of("a"), NOW_MS)
    assert_equal(len(refused.placed), 0)
    assert_said(said(engine, "a"), Optional[Said](Said("again", 60_000, 60_000, LIMIT, 0, 0)))

    var next = queued_of(tables, "next", "second")
    var placed = walk(engine, jobs_of(next), names_of("a"), NOW_MS)
    assert_texts(placed.placed_text(), names_of("next@a"))
    var both = engine.book.tables.get(host("a")).value().copy()
    assert_texts(totals(both, ms_list(0, 1_000, 2_000, 3_000)), figures(60_250, 60_250, 500, 0))


# Behaviour: no least figure, percentile or step is put on a class's curve and a figure is rounded to the nearest millicore: a class
# whose runs used a sixteenth of a core (62.5 m) is 63 m, not a quarter core, and one of 3 sixteenths (187.5 m) is 188 m; two jobs of
# the first are 126 m. Catches a floor of 250 m, a figure rounded up to a step, and one rounded down.
def test_a_class_curve_has_no_floor_and_rounds_to_the_nearest_millicore() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a", "b"))
    var ones = List[UInt16]()
    var threes = List[UInt16]()
    for _ in range(70):
        ones.append(1)
        threes.append(3)
    teach(engine.sizes, tables, "faint", 24, ones^)
    teach(engine.sizes, tables, "quiet", 24, threes^)
    var faint = queued_of(tables, "model-faint", "faint")
    var quiet = queued_of(tables, "model-quiet", "quiet")
    live(engine, "a", "one", 1_000, of(faint), aged(10_000))
    live(engine, "a", "two", 1_000, of(faint), aged(10_000))
    live(engine, "b", "quiet", 1_000, of(quiet), aged(10_000))
    var faint_sum = sum_of(engine, "a")
    assert_texts(totals(faint_sum, ms_list(0, 100_000, 129_999, 130_000)), figures(126, 126, 126, 0))
    var quiet_sum = sum_of(engine, "b")
    assert_texts(totals(quiet_sum, ms_list(0, 100_000)), figures(188, 188))


# Behaviour: a reading raises the sum and fades out by 62 s: one job of 10 000 m, charged for its life, under a reading of 25 000 m has
# 15 000 m the jobs do not account for, so the sum is 25 000 m now, 21 400 m at 2 s (10 000 m and 15 000 m at 760 thousandths), 18 850 m
# at 4 s, 10 300 m at 60 s (the correction at 20 thousandths, 300 m), and 10 000 m from 62 s, where the correction is gone and the job
# is still charged. The correction is 15 000 m now and 300 m up to 62 s. Catches a correction that is not applied, one that is never
# faded out, and one that lasts past 62 s.
def test_a_reading_above_the_jobs_raises_the_sum_and_fades_out_by_62_seconds() raises:
    var engine = one_job_read_at(10_000, 25_000)
    var table = sum_of(engine, "a")
    var offsets = ms_list(0, 2_000, 4_000, 60_000, 61_999, 62_000)
    assert_texts(totals(table, offsets), figures(25_000, 21_400, 18_850, 10_300, 10_300, 10_000))
    var corrections = List[String]()
    for offset in offsets:
        corrections.append(String(table.correction_at(offset)))
    assert_texts(corrections, figures(15_000, 11_400, 8_850, 300, 300, 0))


# Behaviour: a reading lowers the sum as it raises it, and nothing keeps the sum at what is booked: the same job of 10 000 m under a
# reading of 4000 m has 6000 m less than it is predicted to use, so the sum is 4000 m now, 5440 m at 2 s (10 000 m less 6000 m at 760
# thousandths), 6460 m at 4 s, 9880 m at 60 s and 10 000 m from 62 s, where the correction is gone. Catches a reading below the jobs that
# is kept at the booking, and a correction rounded away from the reading.
def test_a_reading_below_the_jobs_lowers_the_sum_and_fades_out_by_62_seconds() raises:
    var engine = one_job_read_at(10_000, 4_000)
    var table = sum_of(engine, "a")
    var offsets = ms_list(0, 2_000, 4_000, 60_000, 62_000)
    assert_texts(totals(table, offsets), figures(4_000, 5_440, 6_460, 9_880, 10_000))
    assert_equal(table.correction_at(0), Int64(-6_000))


# Behaviour: the reading the sum is corrected by is the newest window alone: one job of 10 000 m 60 s old, a window of 30 000 m and then
# one of 4000 m (readings 5 s apart), where the larger of the last two windows is 30 000 m. The sum is 4000 m now, 5440 m at 2 s, 6460 m
# at 4 s, 9880 m at 60 s and 10 000 m from 62 s, as under a single reading of 4000 m, and the correction now is -6000 m (not +20 000 m).
# Catches a correction read from the larger of two windows, which keeps the sum at the old window's load for as long as it is the larger.
def test_a_fall_in_the_newest_window_lowers_the_sum_at_once_though_the_larger_of_two_is_higher() raises:
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    live(engine, "a", "held", 10_000, no_class(), aged(60_000))
    var on = host("a")
    heard(engine, on, Optional[NodeLoad](reading(1, 0)), at(NOW_MS - 10_000))
    heard(engine, on, Optional[NodeLoad](reading(2, 30_000)), at(NOW_MS - 5_000))
    heard(engine, on, Optional[NodeLoad](reading(3, 34_000)), at(NOW_MS))
    var table = sum_of(engine, "a")
    var offsets = ms_list(0, 2_000, 4_000, 60_000, 62_000)
    assert_texts(totals(table, offsets), figures(4_000, 5_440, 6_460, 9_880, 10_000))
    assert_equal(table.correction_at(0), Int64(-6_000))


# Behaviour: which jobs a reading holds: a job placed and not started (age 0, a lease of 8000 m) is not subtracted from it, so on top of
# a job of 10 000 m under a reading of 25 000 m (15 000 m beyond it) the sum is 10 000 m, 8000 m and 15 000 m, 33 000 m now and 29 400 m
# at 2 s; a job started 2 s ago, inside the 5 s window, is subtracted by the share of the window it ran, 2000 m of its 5000 m, so with it
# the host term is 13 000 m and the sum 28 000 m now. Catches a job started after the reading subtracted from it, which would hide 8000 m
# of the host's use, and one that started inside it subtracted whole or not at all.
def test_a_job_started_after_the_reading_is_not_subtracted_and_one_inside_it_is_by_its_share() raises:
    var engine = one_job_read_at(10_000, 25_000)
    live(engine, "a", "late", 8_000, no_class(), unstarted())
    var after = sum_of(engine, "a")
    assert_texts(totals(after, ms_list(0, 2_000)), figures(33_000, 29_400))

    var second = one_job_read_at(10_000, 25_000)
    live(second, "a", "inside", 5_000, no_class(), aged(2_000))
    var inside = sum_of(second, "a")
    assert_texts(totals(inside, ms_list(0, 2_000)), figures(28_000, 24_880))


# Behaviour: a point where the new job's term is 0 is not tested, whatever the host's sum is there: five jobs of `brief` 30 s old
# (100 000 m for the 10 s their class's runs have left, over the host's 88 000 m) refuse a job of `early` as `cpu-curve` at its first
# point (100 000 m counted, 250 m new) and place a job of `gap`, whose runs used nothing for their first 10 s and 6000 m for the next
# 10: its points of 0 are over the full host and fit, and the 6000 m come once the five have ended. Catches a point of nothing refused
# for the host's load.
def test_a_point_where_the_new_term_is_zero_does_not_refuse_though_the_host_is_over_there() raises:
    var tables = Tables()
    var engine = engine_in(mode(Curves.On), CurveSettings(), names_of("a"))
    teach_bursts(engine, tables)
    teach(engine.sizes, tables, "brief", 24, busy_until(40, 320, 40))
    var gap = List[UInt16]()
    for _ in range(5):
        gap.append(0)
    for _ in range(5):
        gap.append(96)
    teach(engine.sizes, tables, "gap", 24, gap^)
    var brief = queued_of(tables, "model", "brief")
    for n in range(5):
        live(engine, "a", "running-" + String(n), 20_000, of(brief), aged(30_000))
    var early = queued_of(tables, "new-early", "early")
    var refused = walk(engine, jobs_of(early), names_of("a"), NOW_MS)
    assert_equal(len(refused.placed), 0)
    assert_said(said(engine, "a"), Optional[Said](Said("new-early", 100_000, 250, LIMIT, 0, 0)))

    var next = queued_of(tables, "new-gap", "gap")
    var placed = walk(engine, jobs_of(next), names_of("a"), NOW_MS)
    assert_texts(placed.placed_text(), names_of("new-gap@a"))


# Behaviour: the limit of a curve host is its cores and the CPU slack does not move it: a host of 88 cores holding a job of 60 000 m (60 s
# old, predicted for 62 s) takes a job that names 28 000 m (88 000 m, the cores) and refuses one of 28 001 m as `cpu-curve` with 60 000 m
# counted, 28 001 m new and 88 000 m limit, at the default slack (1.1) and with none. Catches a limit of the cores times the slack,
# 96 800 m, which would place both.
def test_the_limit_of_the_sum_is_the_hosts_cores_not_its_cores_times_the_slack() raises:
    _limit_of_the_sum(100, 28_000, True)
    _limit_of_the_sum(100, 28_001, False)
    _limit_of_the_sum(0, 28_000, True)
    _limit_of_the_sum(0, 28_001, False)


def _limit_of_the_sum(permille: UInt32, cpu: UInt64, fits: Bool) raises:
    var label = String(cpu) + " m, slack " + String(permille)
    var settings = mode(Curves.On)
    settings.load = LoadConfig.default()
    settings.load.s_cpu_permille = permille
    var tables = Tables()
    var engine = engine_in(settings^, CurveSettings(), names_of("a"))
    live(engine, "a", "held", 60_000, no_class(), aged(60_000))
    var job = named(tables, "named", cpu)
    var done = walk(engine, jobs_of(job), names_of("a"), NOW_MS)
    assert_equal(len(done.placed), 1 if fits else 0, label)
    var refused = refusal(engine, "a", RefusalKind.CpuCurve)
    if fits:
        assert_false(Bool(refused), label)
    else:
        assert_said(refused, Optional[Said](Said("named", 60_000, cpu, 88_000, 0, 0)), label)


# Behaviour: what a refusal names of the sum: a host of one job of 70 000 m under a reading of 80 000 m has 10 000 m above its job, so the
# sum is 80 000 m now and a job that names 8001 m is refused as `cpu-curve` with 80 000 m counted, 8001 m new, 88 000 m limit, offset 0
# and the correction of +10 000 m; one of 8000 m is placed. Catches a refusal that leaves the correction out, one that counts the sum
# without it, and a limit above the cores.
def test_a_refusal_names_the_host_the_sum_the_new_figure_the_offset_and_the_correction() raises:
    _refusal_names(8_000, True)
    _refusal_names(8_001, False)


def _refusal_names(cpu: UInt64, fits: Bool) raises:
    var label = String(cpu) + " m"
    var tables = Tables()
    var engine = one_job_read_at(70_000, 80_000)
    var job = named(tables, "named", cpu)
    var done = walk(engine, jobs_of(job), names_of("a"), NOW_MS)
    assert_equal(len(done.placed), 1 if fits else 0, label)
    var figures_said = said(engine, "a")
    if fits:
        assert_false(Bool(figures_said), label)
    else:
        assert_said(figures_said, Optional[Said](Said("named", 80_000, cpu, LIMIT, 0, 10_000)), label)


def main() raises:
    test_running_jobs_of_different_ages_are_summed_each_at_its_own_age()
    test_a_term_ends_where_the_runs_end_and_an_outlived_jobs_reading_is_carried_by_the_host_term()
    test_a_burst_in_the_fifteenth_minute_of_a_twenty_minute_class_refuses_at_the_fifteenth_minute_only()
    test_two_jobs_whose_one_second_bursts_do_not_meet_fit_a_host_that_two_second_slots_refused()
    test_a_class_curve_has_no_floor_and_rounds_to_the_nearest_millicore()
    test_a_reading_above_the_jobs_raises_the_sum_and_fades_out_by_62_seconds()
    test_a_reading_below_the_jobs_lowers_the_sum_and_fades_out_by_62_seconds()
    test_a_fall_in_the_newest_window_lowers_the_sum_at_once_though_the_larger_of_two_is_higher()
    test_a_job_started_after_the_reading_is_not_subtracted_and_one_inside_it_is_by_its_share()
    test_a_point_where_the_new_term_is_zero_does_not_refuse_though_the_host_is_over_there()
    test_the_limit_of_the_sum_is_the_hosts_cores_not_its_cores_times_the_slack()
    test_a_refusal_names_the_host_the_sum_the_new_figure_the_offset_and_the_correction()
    print("test_curve_room_sum: PASS")
