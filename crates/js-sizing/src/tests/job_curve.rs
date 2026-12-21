//! A job's expected use as a step function of the offset from now ([`JobCurve`]).

use super::*;

/// Asserts a curve is its points held from the offset where each begins to where the next does,
/// the job's age into the first point shortening it: a job 3 s into 16 s points holds its first
/// point for 13 s, the next for 16 s, and nothing after the last. Catches a curve that restarts a
/// point at the job's age instead of ending it where its class's point ends.
#[test]
fn a_job_curve_holds_each_point_to_where_the_next_begins() {
    let curve = JobCurve::new(16_000, 3_000, vec![10, 20, 30]);
    assert_eq!(curve.period_ms(), 16_000);
    assert_eq!(curve.into_first_ms(), 3_000);
    assert_eq!(curve.values(), &[10, 20, 30]);
    assert_eq!(curve.value_at(0), 10);
    assert_eq!(curve.value_at(12_999), 10);
    assert_eq!(curve.value_at(13_000), 20);
    assert_eq!(curve.value_at(28_999), 20);
    assert_eq!(curve.value_at(29_000), 30);
    assert_eq!(curve.value_at(44_999), 30);
    assert_eq!(curve.value_at(45_000), 0, "nothing after the last point");
    assert_eq!(curve.value_at(u64::MAX), 0);
    assert_eq!(curve.end_ms(), 45_000);
    let steps: Vec<_> = curve.steps().collect();
    assert_eq!(
        steps,
        vec![(0, 13_000, 10), (13_000, 29_000, 20), (29_000, 45_000, 30)]
    );
}

/// Asserts trailing zero points are not kept (a curve ends where its last non-zero point does), a
/// zero in the middle is, an age is reduced to within one period, and a period of 0 reads as 1 ms.
/// Catches a curve whose end, and so a job's reservation, is past what the job uses.
#[test]
fn a_job_curve_ends_at_its_last_non_zero_point() {
    let curve = JobCurve::new(1_000, 2_500, vec![0, 7, 0, 9, 0, 0]);
    assert_eq!(curve.values(), &[0, 7, 0, 9]);
    assert_eq!(curve.into_first_ms(), 500, "2500 ms into 1000 ms points");
    assert_eq!(curve.end_ms(), 4_000 - 500);
    assert!(!curve.is_empty());
    let none = JobCurve::new(1_000, 0, vec![0, 0]);
    assert!(none.is_empty());
    assert_eq!(none.end_ms(), 0);
    assert_eq!(none.value_at(0), 0);
    assert_eq!(none, JobCurve::new(1_000, 0, vec![]));
    assert_eq!(JobCurve::new(0, 5, vec![4]).period_ms(), 1);
    let default = JobCurve::default();
    assert!(default.is_empty());
    assert_eq!(default.value_at(123), 0);
}

/// Asserts a held curve is one figure from now for a time, then nothing, and a held 0 uses nothing.
/// Catches a flat figure that is still charged after the time it is held for.
#[test]
fn a_held_curve_is_one_figure_for_a_time() {
    let curve = JobCurve::held(700, 62_000);
    assert_eq!(curve.value_at(0), 700);
    assert_eq!(curve.value_at(61_999), 700);
    assert_eq!(curve.value_at(62_000), 0);
    assert_eq!(curve.end_ms(), 62_000);
    assert!(JobCurve::held(0, 62_000).is_empty());
}

/// Asserts capping holds no point above the limit and leaves the rest, and a curve capped to 0 is
/// empty. Catches a CPU curve that books more than the host's cores.
#[test]
fn a_capped_curve_holds_no_point_above_the_limit() {
    let curve = JobCurve::new(2_000, 500, vec![100, 900, 300, 50]);
    let capped = curve.capped(300);
    assert_eq!(capped.values(), &[100, 300, 300, 50]);
    assert_eq!(capped.period_ms(), 2_000);
    assert_eq!(capped.into_first_ms(), 500);
    assert!(curve.capped(0).is_empty());
}
