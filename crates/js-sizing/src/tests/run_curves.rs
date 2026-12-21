//! A class's kept runs' series ([`RunCurves`]), learned beside the profile with the same end times
//! and the same eviction.

use super::*;

/// A series of `points` of `every` seconds whose run lasts `run_usec`.
fn series(points: &[u32], every: u32, run_usec: u64) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: every,
        points,
        run_usec,
    }
}

/// Asserts a series a class cannot keep is refused and leaves the kept series alone: no point, 129
/// points, a granularity that is not a power of two (3 s) or is past 2^15 s (2^16 s); and a series
/// it can keep is: 128 points, a granularity of 0 (which reads as 1 s), and 2^15 s. Catches a
/// series learned that no stored record could hold, or one whose points cannot be combined in pairs
/// to a period.
#[test]
fn a_series_a_class_cannot_keep_is_not_learned() {
    let mut curves = RunCurves::default();
    assert!(curves.is_empty());
    assert!(!curves.learn(series(&[], 1, 1_000_000), 1), "no point");
    assert!(
        !curves.learn(series(&[1; 129], 1, 129_000_000), 2),
        "129 points"
    );
    assert!(
        !curves.learn(series(&[1; 4], 3, 12_000_000), 3),
        "3 s points"
    );
    assert!(
        !curves.learn(series(&[1; 4], 1 << 16, 1_000_000), 4),
        "points past 2^15 s"
    );
    assert!(curves.is_empty());
    assert_eq!(curves.period_secs(), 1);
    assert!(curves.learn(series(&[1; 128], 1, 128_000_000), 5));
    assert!(
        curves.learn(series(&[1; 4], 0, 4_000_000), 6),
        "0 reads as 1 s"
    );
    assert!(curves.learn(series(&[1], 1 << 15, 1_000_000), 7));
    assert_eq!(curves.len(), 3);
    assert_eq!(curves.period_secs(), 1 << 15);
}

/// Asserts a run is as long as its wall time to the millisecond (rounded up), kept within its last
/// point's span: of three points of 2 s, a wall time of 5 s is a run of 5000 ms (a job of that age
/// has not outlived it, a job a millisecond older has), a wall time under the 4 s the first two
/// points cover is read as 4001 ms, and one past the 6 s the points cover as 6000 ms. Catches a
/// length outside the points that carry the run, which would give an age no curve or one past the
/// points.
#[test]
fn a_run_is_as_long_as_its_wall_time_within_its_last_point() {
    let last_age_with_a_curve = |run_usec: u64| {
        let mut curves = RunCurves::default();
        let run = series(&[5, 5, 5], 2, run_usec);
        assert!(curves.learn(run, 1));
        let mut profile = Profile::new(MEMORY_UNIT);
        assert!(profile.check_and_learn(run, 1, true).learned);
        let class = ClassCurve::of(&profile, &curves, &TailSpans::default(), 1).expect("a curve");
        (3_000..7_000).rev().find(|age| class.at(*age).is_some())
    };
    assert_eq!(last_age_with_a_curve(5_000_000), Some(5_000));
    assert_eq!(last_age_with_a_curve(4_999_001), Some(5_000), "rounded up");
    assert_eq!(last_age_with_a_curve(1_000_000), Some(4_001));
    assert_eq!(last_age_with_a_curve(9_000_000), Some(6_000));
}

/// Asserts the series are kept like the profile's runs: the oldest leaves when a 65th is learned,
/// so a long first run no longer sets the period, and the bytes held stay within 64 runs of 128
/// points. Catches series kept past the profile's runs, which a server would store without bound.
#[test]
fn the_oldest_series_leaves_with_the_oldest_run() {
    let mut curves = RunCurves::default();
    assert_eq!(curves.heap_bytes(), 0);
    assert!(curves.learn(series(&[1; 100], 16, 1_600_000_000), 0));
    assert_eq!(curves.period_secs(), 16);
    for n in 1..64 {
        assert!(curves.learn(series(&[1, 2], 1, 2_000_000), n));
    }
    assert_eq!(curves.len(), 64);
    assert_eq!(curves.period_secs(), 16, "the first run is kept");
    assert!(curves.learn(series(&[1, 2], 1, 2_000_000), 64));
    assert_eq!(curves.len(), 64);
    assert_eq!(curves.period_secs(), 1, "the first run left");
    assert!(curves.heap_bytes() > 0);
    let entry = size_of::<(u64, crate::run_curves::RunPoints)>();
    assert!(curves.heap_bytes() <= 64 * (entry + 128 * 4));
}

/// Asserts completing keeps the series of a run the profile keeps and converts every other run: of
/// three runs the profile keeps (ended at 1, 2 and 3), series learned for each at another time
/// (101, 102, 103: not for a kept run) and one learned for the run ended at 2, the completed set
/// holds three runs, the one ended at 2 with the series learned for it (3 points of 1 s, 9 MiB) and
/// the other two not read from the series at 101 and 103, so it differs from what was learned.
/// Catches series kept for runs the profile does not hold, and a run's own series replaced by its
/// conversion.
#[test]
fn completing_keeps_one_series_for_each_run_the_profile_keeps() {
    let mut profile = Profile::new(MEMORY_UNIT);
    let mut curves = RunCurves::default();
    for ended in [1u64, 2, 3] {
        let run = series(&[8, 8], 1, 2_000_000);
        assert!(profile.check_and_learn(run, ended, true).learned);
        assert!(curves.learn(run, ended + 100), "ended at another time");
    }
    let own = series(&[9, 9, 9], 1, 3_000_000);
    assert!(curves.learn(own, 2));
    assert_eq!(curves.len(), 4);
    let completed = curves.completed(&profile, &TailSpans::default());
    assert_eq!(completed.len(), 3);
    assert_ne!(completed, curves, "the series at 101 and 103 were not kept");
    let kept = completed
        .take(2, &mut [false; 3])
        .expect("the run ended at 2");
    assert_eq!(
        (kept.granularity_secs, kept.points.clone()),
        (1, vec![9, 9, 9])
    );
    assert!(
        completed.take(101, &mut [false; 3]).is_none(),
        "no series for a run the profile does not keep"
    );
}
