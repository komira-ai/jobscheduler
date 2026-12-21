//! A host's total over the offsets ahead ([`HostSum`]): the exact sum of its jobs' step functions,
//! the scheduler's other leases and the host's own faded term.

use super::*;
use crate::host_sum::{FADE_STEP_MS, fade_permille};

/// Asserts the fade is the measured table, unchanged, in steps of 2 s that end at 62 s: 1000
/// thousandths for the first 2 s, 760 for the next, 20 for 60 s to 62 s, and nothing from 62 s.
/// Catches a table or a step edited from the one the placer's corrections were measured with.
#[test]
fn the_fade_is_the_measured_table_and_is_gone_at_62_seconds() {
    assert_eq!(
        FADE_PERMILLE,
        [
            1000, 760, 590, 480, 390, 340, 290, 245, 200, 175, 150, 140, 130, 120, 110, 100, 100,
            100, 100, 100, 100, 92, 84, 76, 68, 60, 52, 44, 36, 28, 20,
        ]
    );
    assert_eq!(FADE_STEP_MS, 2_000);
    assert_eq!(fade_permille(0), 1_000);
    assert_eq!(fade_permille(1_999), 1_000);
    assert_eq!(fade_permille(2_000), 760);
    assert_eq!(fade_permille(60_000), 20);
    assert_eq!(fade_permille(61_999), 20);
    assert_eq!(fade_permille(62_000), 0);
    assert_eq!(fade_permille(u64::MAX), 0);
}

/// Asserts a correction fades rounded up for both signs, toward the larger figure: 1001 at 2 s is 761
/// (760.76 up), -1001 is -760 (-760.76 up), a correction of 1 is still 1 at 4 s and -1 is 0, one is
/// whole at 0 and none is left at 62 s. Catches rounding that makes a negative correction larger than
/// its positive twin.
#[test]
fn a_correction_fades_rounded_up_for_both_signs_and_is_gone_by_62_seconds() {
    assert_eq!(faded(1_001, 0), 1_001);
    assert_eq!(faded(-1_001, 0), -1_001);
    assert_eq!(faded(1_001, 2_000), 761);
    assert_eq!(faded(-1_001, 2_000), -760);
    assert_eq!(faded(300, 2_000), 228);
    assert_eq!(faded(-300, 2_000), -228);
    assert_eq!(faded(1, 4_000), 1);
    assert_eq!(faded(-1, 4_000), 0);
    assert_eq!(faded(5, 62_000), 0);
    assert_eq!(faded(-5, 62_000), 0);
    assert_eq!(faded(i64::MAX, 0), i64::MAX);
    assert_eq!(faded(i64::MIN, 0), i64::MIN);
}

/// Asserts a job that reports more than its curve says (800 against 500) has its term lifted by the
/// difference and fading (729 at 2 s, 507 at 61.999 s, 500 from 62 s); one that reports less (199
/// against 500) is lowered the same way (272 at 2 s); a term is never below 0 (a curve of 100
/// lowered by 300 reads 0, and one that reports 0 reads 24 at 2 s); and a report is the term now.
/// Catches a correction that is not signed, that does not fade, or a term below 0.
#[test]
fn a_reported_job_is_corrected_up_or_down_and_fades_to_its_curve() {
    let curve = JobCurve::held(500, 100_000);
    let up = JobTerm::reported(curve.clone(), 801);
    assert_eq!(up.correction(), 301);
    assert_eq!(up.curve(), &curve);
    assert_eq!(up.at(0), 801);
    assert_eq!(up.at(2_000), 729, "500 + 228.76 up");
    assert_eq!(up.at(61_999), 507, "500 + 6.02 up");
    assert_eq!(up.at(62_000), 500);
    let down = JobTerm::reported(curve.clone(), 199);
    assert_eq!(down.correction(), -301);
    assert_eq!(down.at(0), 199);
    assert_eq!(down.at(2_000), 272, "500 - 228");
    assert_eq!(down.at(62_000), 500);
    assert_eq!(down.at(100_000), 0, "after the curve");
    let low = JobTerm::corrected(JobCurve::held(100, 10_000), -300);
    assert_eq!(low.at(0), 0);
    let silent = JobTerm::reported(JobCurve::held(100, 10_000), 0);
    assert_eq!(
        (silent.at(0), silent.at(2_000), silent.at(62_000)),
        (0, 24, 0)
    );
    assert_eq!(JobTerm::new(curve.clone()).correction(), 0);
    assert_eq!(JobTerm::new(curve).at(0), 500);
    let huge = JobTerm::reported(JobCurve::default(), u64::MAX);
    assert_eq!(huge.correction(), i64::MAX);
    let tiny = JobTerm::reported(JobCurve::held(u64::MAX, 1_000), 0);
    assert_eq!(tiny.correction(), i64::MIN);
}

/// Asserts two jobs of different periods sum correctly where both change: a job of 20 points of
/// 1 s (100 a point more than the one before) and one of two points of 16 s (1000, then 2000), the
/// total changes at every second until 20 s and again where the second job's point changes, at 16 s,
/// where the first job is on its 17th point; and past each job's end only the other is left, then
/// nothing. Catches a sum on a common slot grid, which smears one job's steps over the other's.
#[test]
fn jobs_of_different_periods_sum_where_both_change() {
    let fine = JobCurve::new(1_000, 0, (1..=20).map(|n| n * 100).collect());
    let coarse = JobCurve::new(16_000, 0, vec![1_000, 2_000]);
    let sum = HostSum::new(vec![JobTerm::new(fine), JobTerm::new(coarse)], 0, 0);
    assert_eq!(sum.total_at(0), 1_100);
    assert_eq!(sum.total_at(999), 1_100);
    assert_eq!(sum.total_at(1_000), 1_200);
    assert_eq!(sum.total_at(15_999), 1_000 + 1_600);
    assert_eq!(sum.total_at(16_000), 2_000 + 1_700);
    assert_eq!(sum.total_at(19_999), 2_000 + 2_000);
    assert_eq!(sum.total_at(20_000), 2_000, "the fine job ended");
    assert_eq!(sum.total_at(31_999), 2_000);
    assert_eq!(sum.total_at(32_000), 0, "the coarse job ended");
    assert_eq!(sum.total_at(u64::MAX), 0);
    assert_eq!(sum.horizon_ms(), 32_000);
    assert_eq!(sum.terms().len(), 2);
}

/// Asserts jobs of different ages are summed at their own ages: a job 5 s into 16 s points of 10 and
/// 20 and a new one of the same points at age 0 total 20 for 11 s, then 30 to 16 s, then 40 to 27 s,
/// then 20 to 32 s. Catches jobs summed from a common start.
#[test]
fn jobs_of_different_ages_are_summed_at_their_own_ages() {
    let running = JobCurve::new(16_000, 5_000, vec![10, 20]);
    let new = JobCurve::new(16_000, 0, vec![10, 20]);
    let sum = HostSum::new(vec![JobTerm::new(running), JobTerm::new(new)], 0, 0);
    assert_eq!(sum.total_at(0), 20);
    assert_eq!(sum.total_at(10_999), 20);
    assert_eq!(sum.total_at(11_000), 30);
    assert_eq!(sum.total_at(15_999), 30);
    assert_eq!(sum.total_at(16_000), 40);
    assert_eq!(sum.total_at(26_999), 40);
    assert_eq!(sum.total_at(27_000), 20);
    assert_eq!(sum.total_at(31_999), 20);
    assert_eq!(sum.total_at(32_000), 0);
}

/// Asserts the leases are in the total for good and the host's own term is signed and fades: with 100
/// of leases, a host term of -300 reads 0 while it is the larger (clamped at 0, not negative) and
/// 13 at 12 s, and 100 from 62 s; +300 reads 400, then 328 at 2 s, then 100. Catches a host
/// term that is not signed, not faded, or a total below 0.
#[test]
fn the_host_term_is_signed_fades_and_the_total_is_never_below_0() {
    let below = HostSum::new(vec![], 100, -300);
    assert_eq!(below.total_at(0), 0);
    assert_eq!(below.total_at(2_000), 0, "100 - 228");
    assert_eq!(below.total_at(10_000), 0, "100 - 102");
    assert_eq!(below.total_at(12_000), 13, "100 - 87");
    assert_eq!(below.total_at(62_000), 100);
    assert_eq!(below.horizon_ms(), 62_000);
    let above = HostSum::new(vec![], 100, 300);
    assert_eq!(above.total_at(0), 400);
    assert_eq!(above.total_at(2_000), 328);
    assert_eq!(above.total_at(62_000), 100);
    assert_eq!(above.total_at(u64::MAX), 100);
    let idle = HostSum::new(vec![], 0, 0);
    assert_eq!((idle.total_at(0), idle.horizon_ms()), (0, 0));
    let only_leases = HostSum::new(vec![], 7, 0);
    assert_eq!(
        (only_leases.total_at(123_456), only_leases.horizon_ms()),
        (7, 0)
    );
}

/// Asserts the corrections are in the total and only for the first 62 s: a job reporting 300 over
/// its curve, one 100 under and a host term of 50 add 250 now, 190 at 2 s and nothing from 62 s, and
/// a job added to the sum (a job placed in the same walk) is in the total from then on. Catches a
/// correction counted twice, or one that outlives its fade.
#[test]
fn corrections_add_up_and_fade_and_a_job_added_is_in_the_total() {
    let (a, b) = (
        JobCurve::held(1_000, 100_000),
        JobCurve::held(2_000, 100_000),
    );
    let mut sum = HostSum::new(
        vec![JobTerm::corrected(a, 300), JobTerm::corrected(b, -100)],
        0,
        50,
    );
    assert_eq!(sum.correction_at(0), 250);
    assert_eq!(sum.correction_at(2_000), 190);
    assert_eq!(sum.correction_at(62_000), 0);
    assert_eq!(sum.total_at(0), 3_000 + 250);
    assert_eq!(sum.total_at(2_000), 3_000 + 190);
    assert_eq!(sum.total_at(62_000), 3_000);
    assert_eq!(sum.total_at(100_000), 0);
    sum.add(JobTerm::new(JobCurve::held(400, 10_000)));
    assert_eq!(sum.total_at(0), 3_000 + 250 + 400);
    assert_eq!(
        sum.total_at(10_000),
        3_000 + 102 - 34 + 17,
        "the added job ended; the fade is at 340"
    );
    assert_eq!(sum.terms().len(), 3);
    let wide = HostSum::new(
        vec![JobTerm::corrected(JobCurve::held(1, 1), i64::MAX)],
        0,
        i64::MAX,
    );
    assert_eq!(wide.correction_at(0), i64::MAX, "saturates");
}

/// Asserts a sum built by adding one job's term at a time is the sum built from all of them at
/// once, and that either is, at every offset sampled every 250 ms over 90 s, the total the module
/// defines: the jobs' terms (each held at 0 on its own, one with a report above its curve, one with
/// a correction below, one with none, of periods 1 s and 16 s that start inside a point) plus the
/// leases plus the host's faded term, the whole held at 0, for a host term of -1000 (the sum is
/// below 0 and held there for a while), 0 and 800. Catches a term added to a sum that is held at 0
/// as if the hold were part of what is added, and a step of a term's fade missing from a sum it is
/// added to.
#[test]
fn a_sum_built_a_term_at_a_time_is_the_defined_total_at_every_offset() {
    let up = JobTerm::reported(JobCurve::new(1_000, 0, vec![300, 0, 900, 100]), 700);
    let down = JobTerm::corrected(JobCurve::new(16_000, 4_000, vec![50, 400]), -200);
    let plain = JobTerm::new(JobCurve::held(250, 70_000));
    let terms = [up, down, plain];
    for host in [-1_000, 0, 800] {
        let whole = HostSum::new(terms.to_vec(), 100, host);
        let mut grown = HostSum::new(terms[..1].to_vec(), 100, host);
        grown.add(terms[1].clone());
        grown.add(terms[2].clone());
        assert_eq!(grown, whole, "host term {host}");
        for s_ms in (0..=90_000).step_by(250) {
            let jobs: i128 = terms.iter().map(|term| i128::from(term.at(s_ms))).sum();
            let want = (jobs + 100 + i128::from(faded(host, s_ms))).max(0);
            assert_eq!(
                i128::from(grown.total_at(s_ms)),
                want,
                "host term {host} at {s_ms} ms"
            );
        }
    }
}
