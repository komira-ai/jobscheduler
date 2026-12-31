# =============================================================================
# test_host_sum_reading.mojo: a running job's memory term when the job reports
# what it holds (`JobTerm.reported`): at every offset up to the end of its curve
# it is the larger of its curve there and the report, and past that end it is
# nothing. A report only raises the charge and is never added to the curve.
#
# The ported tests of crates/js-sizing/src/tests/own_reading.rs:
# a_report_above_the_curve_is_charged_at_every_offset_until_the_curve_passes_it,
# a_report_is_not_added_to_a_later_rise_of_the_curve,
# a_report_is_charged_nothing_past_the_curve_s_end,
# a_report_below_the_curve_leaves_the_curve,
# a_job_charged_a_flat_figure_for_life_is_the_larger_of_it_and_its_report_for_life,
# a_host_s_total_holds_a_job_s_report_until_its_curve_passes_it and
# a_new_job_is_tested_against_the_report_for_as_long_as_the_curve_runs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_sizing import Binding, HostSum, JobCurve, JobTerm


def _v(*values: UInt64) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(values)):
        out.append(values[i])
    return out^


def _rising() -> JobCurve:
    """A job 0 s into points of 100 s: 10 for 200 s, then 40 for 100 s."""
    return JobCurve(100000, 0, _v(10, 10, 40))


def _alone(var term: JobTerm, host: Int64) -> HostSum:
    var terms = List[JobTerm]()
    terms.append(term^)
    return HostSum(terms^, 0, host)


def _fit(host: HostSum, new: JobCurve, start_ms: UInt64, limit: UInt64) -> Optional[Binding]:
    """The binding `fit` raised, None when the job fits."""
    try:
        host.fit(new, start_ms, limit)
    except refused:
        return Optional[Binding](refused)
    return None


# A curve of 10 for 200 s reported at 27 is 27 now, at 62 s, at 150 s and at
# 199.999 s. Catches the report's excess faded away (10 from 62 s on).
def test_a_report_above_the_curve_is_charged_at_every_offset_until_the_curve_passes_it() raises:
    var term = JobTerm.reported(_rising(), 27)
    var at = _v(0, 2000, 61999, 62000, 150000, 199999)
    for i in range(len(at)):
        assert_equal(term.at(at[i]), 27)


# The job is 40 from 200 s to 300 s, not 27 + 30 or 27 + 40. Catches a term
# that adds the report's excess to the curve.
def test_a_report_is_not_added_to_a_later_rise_of_the_curve() raises:
    var term = JobTerm.reported(_rising(), 27)
    assert_equal(term.at(200000), 40)
    assert_equal(term.at(299999), 40)


# Reported at 27 or at 4, the job is 0 from 300 s on; a job whose curve is over
# is 0 at every offset. Catches a report carried past the predicted end.
def test_a_report_is_charged_nothing_past_the_curve_s_end() raises:
    var reports = _v(27, 4)
    for i in range(len(reports)):
        var term = JobTerm.reported(_rising(), reports[i])
        assert_equal(term.at(300000), 0)
        assert_equal(term.at(18446744073709551615), 0)
    var over = JobTerm.reported(JobCurve(), 27)
    assert_equal(over.at(0), 0)
    assert_equal(over.at(1000), 0)


# Reported at 4, the job is 10 now and at 62 s, and 40 from 200 s. Catches a
# report that lowers the term.
def test_a_report_below_the_curve_leaves_the_curve() raises:
    var term = JobTerm.reported(_rising(), 4)
    assert_equal(term.at(0), 10)
    assert_equal(term.at(2000), 10)
    assert_equal(term.at(62000), 10)
    assert_equal(term.at(199999), 10)
    assert_equal(term.at(200000), 40)


# A flat 2 for life reported at 27 is 27 now, at 62 s and a day ahead; reported
# at 1 it is 2. Catches the overdue job's report faded to its flat figure.
def test_a_job_charged_a_flat_figure_for_life_is_the_larger_of_it_and_its_report_for_life() raises:
    var life = UInt64(1) << 62
    var over = JobTerm.reported(JobCurve.held(2, life), 27)
    var at = _v(0, 62000, 86400000, life - 1)
    for i in range(len(at)):
        assert_equal(over.at(at[i]), 27)
    assert_equal(over.at(life), 0)
    var under = JobTerm.reported(JobCurve.held(2, life), 1)
    assert_equal(under.at(0), 2)
    assert_equal(under.at(62000), 2)


# A job of the rising curve reporting 27 on a host term of 3 totals 30 now, 27
# at 62 s and 150 s, 40 from 200 s and nothing from 300 s; the readings add 20
# now, 17 at 150 s and nothing at 200 s. Catches a sum that drops the report.
def test_a_host_s_total_holds_a_job_s_report_until_its_curve_passes_it() raises:
    var sum = _alone(JobTerm.reported(_rising(), 27), 3)
    assert_equal(sum.total_at(0), 30)
    assert_equal(sum.total_at(62000), 27)
    assert_equal(sum.total_at(150000), 27)
    assert_equal(sum.total_at(200000), 40)
    assert_equal(sum.total_at(300000), 0)
    assert_equal(sum.correction_at(0), 20)
    assert_equal(sum.correction_at(150000), 17)
    assert_equal(sum.correction_at(200000), 0)


# Under a limit of 40, a job of 20 starting 100 s ahead does not fit beside the
# job reported at 27 (binding 27 at 100 s, correction 17), and fits beside it
# reported at 4. Catches a fit against the curve alone after the fade.
def test_a_new_job_is_tested_against_the_report_for_as_long_as_the_curve_runs() raises:
    var new = JobCurve.held(20, 50000)
    var held = _alone(JobTerm.reported(_rising(), 27), 0)
    var refused = _fit(held, new, 100000, 40)
    assert_true(Bool(refused))
    assert_equal(refused.value().at_ms, 100000)
    assert_equal(refused.value().total, 27)
    assert_equal(refused.value().new_term, 20)
    assert_equal(refused.value().correction, 17)
    var low = _alone(JobTerm.reported(_rising(), 4), 0)
    assert_false(Bool(_fit(low, new, 100000, 40)))


def main() raises:
    test_a_report_above_the_curve_is_charged_at_every_offset_until_the_curve_passes_it()
    test_a_report_is_not_added_to_a_later_rise_of_the_curve()
    test_a_report_is_charged_nothing_past_the_curve_s_end()
    test_a_report_below_the_curve_leaves_the_curve()
    test_a_job_charged_a_flat_figure_for_life_is_the_larger_of_it_and_its_report_for_life()
    test_a_host_s_total_holds_a_job_s_report_until_its_curve_passes_it()
    test_a_new_job_is_tested_against_the_report_for_as_long_as_the_curve_runs()
    print("test_host_sum_reading: PASS")
