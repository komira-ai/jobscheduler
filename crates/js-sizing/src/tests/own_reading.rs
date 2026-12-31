//! A running job's memory term when the job reports what it holds ([`JobTerm::reported`]): at
//! every offset up to the end of its curve it is the larger of its curve there and the report,
//! and past that end it is nothing. A report only raises the charge, never lowers it, and is
//! never added on top of the curve.

use super::*;

/// The curve of a job 0 s into points of 100 s: 10 for 200 s, then 40 for 100 s, then nothing.
fn rising() -> JobCurve {
    JobCurve::new(100_000, 0, vec![10, 10, 40])
}

/// Asserts a job that reports more than its curve is charged its report at every offset up to
/// where its curve rises above the report: a curve of 10 for 200 s reported at 27 is 27 now, at
/// 62 s, at 150 s and at 199.999 s. Catches the report's excess faded away (10 from 62 s on), so
/// that a placement 62 s or more ahead is admitted onto memory the job really holds.
#[test]
fn a_report_above_the_curve_is_charged_at_every_offset_until_the_curve_passes_it() {
    let term = JobTerm::reported(rising(), 27);
    let at = [0, 2_000, 61_999, 62_000, 150_000, 199_999];
    assert_eq!(at.map(|ms| term.at(ms)), [27; 6]);
}

/// Asserts the report is not added to the curve's later rise: the same job is 40 from 200 s to
/// 300 s, where its curve is 40, not 27 + 30 (its report plus the curve's rise) or 27 + 40.
/// Catches a term that adds the report's excess to the curve.
#[test]
fn a_report_is_not_added_to_a_later_rise_of_the_curve() {
    let term = JobTerm::reported(rising(), 27);
    assert_eq!([200_000, 299_999].map(|ms| term.at(ms)), [40, 40]);
}

/// Asserts a job is charged nothing past its curve's end, whatever it reports: the job reported
/// at 27, and one reported at 4, are 0 from 300 s on; a job whose curve is already over (it is as
/// old as its class's longest run) is 0 at every offset. Catches a report carried past the job's
/// predicted end.
#[test]
fn a_report_is_charged_nothing_past_the_curve_s_end() {
    for report in [27, 4] {
        let term = JobTerm::reported(rising(), report);
        assert_eq!([300_000, u64::MAX].map(|ms| term.at(ms)), [0, 0]);
    }
    let over = JobTerm::reported(JobCurve::default(), 27);
    assert_eq!([0, 1_000].map(|ms| over.at(ms)), [0, 0]);
}

/// Asserts a report below the curve leaves the job charged its curve: reported at 4, the job is
/// 10 now and at 62 s, and 40 from 200 s. Catches a report that lowers the term (4 now, then
/// fading back to the curve).
#[test]
fn a_report_below_the_curve_leaves_the_curve() {
    let term = JobTerm::reported(rising(), 4);
    let at = [0, 2_000, 62_000, 199_999, 200_000];
    assert_eq!(at.map(|ms| term.at(ms)), [10, 10, 10, 10, 40]);
}

/// Asserts a job charged a flat figure for its life (it outlived every run of its class) is the
/// larger of the figure and its report for its life: a flat 2 reported at 27 is 27 now, at 62 s and
/// a day ahead, and one reported at 1 is 2. Catches the overdue job's report faded to its flat
/// figure, and a report that lowers it.
#[test]
fn a_job_charged_a_flat_figure_for_life_is_the_larger_of_it_and_its_report_for_life() {
    let life = 1 << 62;
    let over = JobTerm::reported(JobCurve::held(2, life), 27);
    let at = [0, 62_000, 86_400_000, life - 1];
    assert_eq!(at.map(|ms| over.at(ms)), [27; 4]);
    assert_eq!(over.at(life), 0);
    let under = JobTerm::reported(JobCurve::held(2, life), 1);
    assert_eq!([0, 62_000].map(|ms| under.at(ms)), [2, 2]);
}

/// Asserts a host's total holds a reporting job's report for as long as its curve runs and its
/// host term (the reading less the report, so the job's bytes are counted once) fades: a job of
/// the rising curve that reports 27, on a host whose term is 3, totals 30 now (the reading), 27 at
/// 62 s and 150 s, 40 from 200 s and nothing from 300 s; the readings add the job's 17 above its
/// curve and the 3 now, and the 17 alone at 150 s. Catches a sum that drops the job's report after
/// the fade.
#[test]
fn a_host_s_total_holds_a_job_s_report_until_its_curve_passes_it() {
    let sum = HostSum::new(vec![JobTerm::reported(rising(), 27)], 0, 3);
    let at = [0, 62_000, 150_000, 200_000, 300_000];
    assert_eq!(at.map(|ms| sum.total_at(ms)), [30, 27, 27, 40, 0]);
    assert_eq!(sum.correction_at(0), 20);
    assert_eq!(sum.correction_at(150_000), 17);
    assert_eq!(sum.correction_at(200_000), 0);
}

/// Asserts a job that does not fit beside a reporting job is refused where the job's report, not
/// its curve, fills the host: under a limit of 40, a job of 20 starting 100 s ahead does not fit
/// beside the job of the rising curve reported at 27 (27 + 20), and its binding names the 27 and the
/// 17 the report adds there; the same job fits beside it reported at 4 (10 + 20). Catches a fit
/// tested against the curve alone once the report's fade is over.
#[test]
fn a_new_job_is_tested_against_the_report_for_as_long_as_the_curve_runs() {
    let new = JobCurve::held(20, 50_000);
    let held = HostSum::new(vec![JobTerm::reported(rising(), 27)], 0, 0);
    let binding = held.fit(&new, 100_000, 40).unwrap_err();
    let figures = (binding.at_ms, binding.total, binding.new_term);
    assert_eq!(figures, (100_000, 27, 20));
    assert_eq!(binding.correction, 17);
    let low = HostSum::new(vec![JobTerm::reported(rising(), 4)], 0, 0);
    assert_eq!(low.fit(&new, 100_000, 40), Ok(()));
}
