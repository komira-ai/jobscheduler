# =============================================================================
# test_host_sum.mojo: a host's total over the offsets ahead (`HostSum`): the
# exact sum of its jobs' step functions, the scheduler's other leases and the
# host's own faded term.
#
# The ported tests of crates/js-sizing/src/tests/host_sum.rs:
# the_fade_is_the_measured_table_and_is_gone_at_62_seconds,
# a_correction_fades_rounded_up_for_both_signs_and_is_gone_by_62_seconds,
# a_reported_job_is_held_at_its_report_while_its_curve_runs_and_never_lowered,
# jobs_of_different_periods_sum_where_both_change,
# jobs_of_different_ages_are_summed_at_their_own_ages,
# the_host_term_is_signed_fades_and_the_total_is_never_below_0,
# corrections_add_up_and_fade_and_a_job_added_is_in_the_total and
# a_sum_built_a_term_at_a_time_is_the_defined_total_at_every_offset.
#
# Tests with no Rust counterpart, for what Rust gets from its derives:
# sums_and_terms_are_equal_only_when_every_part_is, and for the largest figures:
# a_total_past_the_largest_figure_is_held_at_it.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import (
    FADE_STEP_MS,
    HostSum,
    JobCurve,
    JobTerm,
    fade_permille,
    fade_table,
    faded,
)


def _v(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _terms(*terms: JobTerm) -> List[JobTerm]:
    var out = List[JobTerm]()
    for i in range(len(terms)):
        out.append(terms[i].copy())
    return out^


def test_the_fade_is_the_measured_table_and_is_gone_at_62_seconds() raises:
    var want = _v(
        1000, 760, 590, 480, 390, 340, 290, 245, 200, 175, 150, 140, 130, 120, 110, 100, 100,
        100, 100, 100, 100, 92, 84, 76, 68, 60, 52, 44, 36, 28, 20,
    )
    var table = fade_table()
    assert_equal(len(table), 31)
    for i in range(31):
        assert_equal(table[i], want[i])
        assert_equal(fade_permille(UInt64(i) * 2000), want[i])
    assert_equal(FADE_STEP_MS, 2000)
    assert_equal(fade_permille(0), 1000)
    assert_equal(fade_permille(1999), 1000)
    assert_equal(fade_permille(2000), 760)
    assert_equal(fade_permille(60000), 20)
    assert_equal(fade_permille(61999), 20)
    assert_equal(fade_permille(62000), 0)
    assert_equal(fade_permille(18446744073709551615), 0)


def test_a_correction_fades_rounded_up_for_both_signs_and_is_gone_by_62_seconds() raises:
    assert_equal(faded(1001, 0), 1001)
    assert_equal(faded(-1001, 0), -1001)
    assert_equal(faded(1001, 2000), 761)
    assert_equal(faded(-1001, 2000), -760)
    assert_equal(faded(300, 2000), 228)
    assert_equal(faded(-300, 2000), -228)
    assert_equal(faded(1, 4000), 1)
    assert_equal(faded(-1, 4000), 0)
    assert_equal(faded(5, 62000), 0)
    assert_equal(faded(-5, 62000), 0)
    assert_equal(faded(Int64.MAX, 0), Int64.MAX)
    assert_equal(faded(Int64.MIN, 0), Int64.MIN)


def test_a_reported_job_is_held_at_its_report_while_its_curve_runs_and_never_lowered() raises:
    var curve = JobCurve.held(500, 100000)
    var up = JobTerm.reported(curve.copy(), 801)
    assert_equal(up.correction(), 0)
    assert_true(up.curve() == curve)
    assert_equal(up.at(0), 801)
    assert_equal(up.at(2000), 801)
    assert_equal(up.at(61999), 801)
    assert_equal(up.at(62000), 801)
    assert_equal(up.at(99999), 801)
    assert_equal(up.at(100000), 0)
    var down = JobTerm.reported(curve.copy(), 199)
    assert_equal(down.correction(), 0)
    assert_equal(down.at(0), 500)
    assert_equal(down.at(2000), 500)
    assert_equal(down.at(62000), 500)
    assert_equal(down.at(100000), 0)
    var low = JobTerm.corrected(JobCurve.held(100, 10000), -300)
    assert_equal(low.at(0), 0)
    var silent = JobTerm.reported(JobCurve.held(100, 10000), 0)
    assert_equal(silent.at(0), 100)
    assert_equal(silent.at(2000), 100)
    assert_equal(silent.at(10000), 0)
    assert_equal(JobTerm(curve.copy()).correction(), 0)
    assert_equal(JobTerm(curve.copy()).at(0), 500)
    var huge = JobTerm.reported(JobCurve.held(1, 1000), 18446744073709551615)
    assert_equal(huge.at(999), 18446744073709551615)
    assert_equal(huge.at(1000), 0)


def test_jobs_of_different_periods_sum_where_both_change() raises:
    var fine_points = List[UInt64]()
    for n in range(1, 21):
        fine_points.append(UInt64(n) * 100)
    var fine = JobCurve(1000, 0, fine_points^)
    var coarse = JobCurve(16000, 0, _v(1000, 2000))
    var sum = HostSum(_terms(JobTerm(fine^), JobTerm(coarse^)), 0, 0)
    assert_equal(sum.total_at(0), 1100)
    assert_equal(sum.total_at(999), 1100)
    assert_equal(sum.total_at(1000), 1200)
    assert_equal(sum.total_at(15999), 1000 + 1600)
    assert_equal(sum.total_at(16000), 2000 + 1700)
    assert_equal(sum.total_at(19999), 2000 + 2000)
    assert_equal(sum.total_at(20000), 2000)
    assert_equal(sum.total_at(31999), 2000)
    assert_equal(sum.total_at(32000), 0)
    assert_equal(sum.total_at(18446744073709551615), 0)
    assert_equal(sum.horizon_ms(), 32000)
    assert_equal(len(sum.terms()), 2)


def test_jobs_of_different_ages_are_summed_at_their_own_ages() raises:
    var running = JobCurve(16000, 5000, _v(10, 20))
    var new = JobCurve(16000, 0, _v(10, 20))
    var sum = HostSum(_terms(JobTerm(running^), JobTerm(new^)), 0, 0)
    assert_equal(sum.total_at(0), 20)
    assert_equal(sum.total_at(10999), 20)
    assert_equal(sum.total_at(11000), 30)
    assert_equal(sum.total_at(15999), 30)
    assert_equal(sum.total_at(16000), 40)
    assert_equal(sum.total_at(26999), 40)
    assert_equal(sum.total_at(27000), 20)
    assert_equal(sum.total_at(31999), 20)
    assert_equal(sum.total_at(32000), 0)


def test_the_host_term_is_signed_fades_and_the_total_is_never_below_0() raises:
    var below = HostSum(List[JobTerm](), 100, -300)
    assert_equal(below.total_at(0), 0)
    assert_equal(below.total_at(2000), 0)
    assert_equal(below.total_at(10000), 0)
    assert_equal(below.total_at(12000), 13)
    assert_equal(below.total_at(62000), 100)
    assert_equal(below.horizon_ms(), 62000)
    var above = HostSum(List[JobTerm](), 100, 300)
    assert_equal(above.total_at(0), 400)
    assert_equal(above.total_at(2000), 328)
    assert_equal(above.total_at(62000), 100)
    assert_equal(above.total_at(18446744073709551615), 100)
    var idle = HostSum(List[JobTerm](), 0, 0)
    assert_equal(idle.total_at(0), 0)
    assert_equal(idle.horizon_ms(), 0)
    var only_leases = HostSum(List[JobTerm](), 7, 0)
    assert_equal(only_leases.total_at(123456), 7)
    assert_equal(only_leases.horizon_ms(), 0)


def test_corrections_add_up_and_fade_and_a_job_added_is_in_the_total() raises:
    var a = JobCurve.held(1000, 100000)
    var b = JobCurve.held(2000, 100000)
    var sum = HostSum(_terms(JobTerm.corrected(a^, 300), JobTerm.corrected(b^, -100)), 0, 50)
    assert_equal(sum.correction_at(0), 250)
    assert_equal(sum.correction_at(2000), 190)
    assert_equal(sum.correction_at(62000), 0)
    assert_equal(sum.total_at(0), 3000 + 250)
    assert_equal(sum.total_at(2000), 3000 + 190)
    assert_equal(sum.total_at(62000), 3000)
    assert_equal(sum.total_at(100000), 0)
    sum.add(JobTerm(JobCurve.held(400, 10000)))
    assert_equal(sum.total_at(0), 3000 + 250 + 400)
    assert_equal(sum.total_at(10000), 3000 + 102 - 34 + 17)
    assert_equal(len(sum.terms()), 3)
    var wide = HostSum(_terms(JobTerm.corrected(JobCurve.held(1, 1), Int64.MAX)), 0, Int64.MAX)
    assert_equal(wide.correction_at(0), Int64.MAX)
    var narrow = HostSum(_terms(JobTerm.corrected(JobCurve.held(1, 1), Int64.MIN)), 0, Int64.MIN)
    assert_equal(narrow.correction_at(0), Int64.MIN)


def test_a_sum_built_a_term_at_a_time_is_the_defined_total_at_every_offset() raises:
    var up = JobTerm.reported(JobCurve(1000, 0, _v(300, 0, 900, 100)), 700)
    var down = JobTerm.corrected(JobCurve(16000, 4000, _v(50, 400)), -200)
    var plain = JobTerm(JobCurve.held(250, 70000))
    var terms = _terms(up, down, plain)
    var hosts = List[Int64]()
    hosts.append(-1000)
    hosts.append(0)
    hosts.append(800)
    for h in range(3):
        var host = hosts[h]
        var whole = HostSum(terms.copy(), 100, host)
        var first = List[JobTerm]()
        first.append(terms[0].copy())
        var grown = HostSum(first^, 100, host)
        grown.add(terms[1].copy())
        grown.add(terms[2].copy())
        assert_true(grown == whole)
        for s_ms in range(0, 90001, 250):
            var at = UInt64(s_ms)
            var jobs = Int128(0)
            for t in range(len(terms)):
                jobs += Int128(terms[t].at(at))
            var want = jobs + 100 + Int128(faded(host, at))
            if want < 0:
                want = 0
            assert_equal(Int128(grown.total_at(at)), want)


def test_sums_and_terms_are_equal_only_when_every_part_is() raises:
    var curve = JobCurve.held(100, 5000)
    var base = JobTerm.corrected(curve.copy(), 7)
    assert_true(base == JobTerm.corrected(curve.copy(), 7))
    assert_false(base != JobTerm.corrected(curve.copy(), 7))
    assert_true(base != JobTerm.corrected(curve.copy(), 8))
    assert_true(base != JobTerm.corrected(JobCurve.held(101, 5000), 7))
    assert_true(JobTerm(curve.copy()) != JobTerm.starting(curve.copy(), 10))
    assert_true(JobTerm.reported(curve.copy(), 7) == JobTerm.reported(curve.copy(), 7))
    assert_true(JobTerm.reported(curve.copy(), 7) != JobTerm.reported(curve.copy(), 8))
    assert_true(JobTerm.reported(curve.copy(), 7) != JobTerm(curve.copy()))
    var one = HostSum(_terms(JobTerm(curve.copy())), 5, 3)
    assert_true(one == HostSum(_terms(JobTerm(curve.copy())), 5, 3))
    assert_false(one != HostSum(_terms(JobTerm(curve.copy())), 5, 3))
    assert_true(one != HostSum(_terms(JobTerm(curve.copy())), 6, 3))
    assert_true(one != HostSum(_terms(JobTerm(curve.copy())), 5, 4))
    assert_true(one != HostSum(List[JobTerm](), 5, 3))
    assert_true(one != HostSum(_terms(JobTerm(JobCurve.held(100, 6000))), 5, 3))
    assert_true(one != HostSum(_terms(JobTerm(JobCurve.held(101, 5000))), 5, 3))


def test_a_total_past_the_largest_figure_is_held_at_it() raises:
    var huge = JobCurve.held(18446744073709551615, 1000)
    var sum = HostSum(_terms(JobTerm(huge.copy()), JobTerm(huge.copy())), 10, 0)
    assert_equal(sum.total_at(0), 18446744073709551615)
    assert_equal(sum.total_at(1000), 10)
    assert_equal(JobTerm.corrected(huge.copy(), 5).at(0), 18446744073709551615)


def main() raises:
    test_the_fade_is_the_measured_table_and_is_gone_at_62_seconds()
    test_a_correction_fades_rounded_up_for_both_signs_and_is_gone_by_62_seconds()
    test_a_reported_job_is_held_at_its_report_while_its_curve_runs_and_never_lowered()
    test_jobs_of_different_periods_sum_where_both_change()
    test_jobs_of_different_ages_are_summed_at_their_own_ages()
    test_the_host_term_is_signed_fades_and_the_total_is_never_below_0()
    test_corrections_add_up_and_fade_and_a_job_added_is_in_the_total()
    test_a_sum_built_a_term_at_a_time_is_the_defined_total_at_every_offset()
    test_sums_and_terms_are_equal_only_when_every_part_is()
    test_a_total_past_the_largest_figure_is_held_at_it()
    print("test_host_sum: PASS")
