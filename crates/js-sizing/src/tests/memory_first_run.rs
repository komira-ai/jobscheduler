//! The memory curve a class is charged from its first kept run (`MemoryCurve::from_first_run`),
//! beside the one of 16 scored runs (`MemoryCurve::of`) that the per-slot shadow reads.

use super::*;

/// When the runs of these tests end, and when every profile is read.
const E: u64 = 10 * HALF_LIFE_MS;

/// A series of one-second points in MiB whose run lasts exactly its points.
fn pts(points: &[u32]) -> RunSeries<'_> {
    RunSeries {
        granularity_secs: 1,
        points,
        run_usec: points.len() as u64 * 1_000_000,
    }
}

/// A memory profile that learned `n` clean runs of `points`.
fn class(points: &[u32], n: usize) -> Profile {
    let mut p = Profile::new(MEMORY_UNIT);
    for _ in 0..n {
        p.check_and_learn(pts(points), E, true);
    }
    p
}

/// A run of `secs` seconds at `low` MiB for its first `rise` seconds, then at `high`.
fn rising(secs: usize, rise: usize, (low, high): (u32, u32)) -> Vec<u32> {
    let mut points = vec![low; secs];
    points[rise..].fill(high);
    points
}

/// `mib` with the margin of the flat memory booking, in bytes: `1.2 x mib + 128 MiB`.
fn margined(mib: u64) -> u64 {
    (mib + mib.div_ceil(5) + 128) * MIB
}

/// Asserts that a profile that kept no run has no curve from its first run: a new profile and one
/// that was only shown a series with no point (which teaches nothing) give `None`, and the first
/// kept run gives one. Catches a curve charged to a class that has never run, which would book a
/// job of an unseen class at 0 or at an invented figure.
#[test]
fn a_profile_with_no_kept_run_has_no_curve_from_its_first_run() {
    let mut p = Profile::new(MEMORY_UNIT);
    assert_eq!(
        MemoryCurve::from_first_run((&p, &TailSpans::default()), 4 * GIB, E),
        None
    );
    p.check_and_learn(pts(&[]), E, true);
    assert_eq!(p.runs(), 0);
    assert_eq!(
        MemoryCurve::from_first_run((&p, &TailSpans::default()), 4 * GIB, E),
        None
    );
    p.check_and_learn(pts(&[500; 10]), E, true);
    assert_eq!(p.runs(), 1);
    assert!(MemoryCurve::from_first_run((&p, &TailSpans::default()), 4 * GIB, E).is_some());
}

/// Asserts what one kept run charges: a class whose one run held 1000 MiB for 10 s then 3000 MiB
/// until its 20th second is charged, at every age its run reached, the largest it still holds
/// with the margin (3728 MiB), and the flat booking once the job has outlived the run (22 s); a
/// flat booking of 3 GiB caps the figure at 3 GiB. Catches a one-run curve read as flat (no gain
/// from the run), one without the margin, and one above the flat booking.
#[test]
fn one_kept_run_charges_its_own_values_with_the_margin_and_never_above_flat() {
    let p = class(&rising(20, 10, (1000, 3000)), 1);
    let curve = MemoryCurve::from_first_run((&p, &TailSpans::default()), 4 * GIB, E).unwrap();
    assert_eq!(curve.remaining_max(0), margined(3000));
    assert_eq!(curve.remaining_max(4_000), margined(3000));
    assert_eq!(curve.remaining_max(12_000), margined(3000));
    assert_eq!(curve.remaining_max(22_000), 4 * GIB);
    assert_eq!(curve.present(0), margined(1000));
    assert_eq!(curve.present(12_000), margined(3000));
    let capped = MemoryCurve::from_first_run((&p, &TailSpans::default()), 3 * GIB, E).unwrap();
    assert_eq!(capped.remaining_max(0), 3 * GIB);
    assert_eq!(capped.present(0), margined(1000));
    let small = class(&[100; 10], 1);
    let curve = MemoryCurve::from_first_run((&small, &TailSpans::default()), 2 * GIB, E).unwrap();
    assert_eq!(curve.remaining_max(0), margined(100));
}

/// Asserts that two kept runs charge the larger of their values: runs of 500 MiB and 900 MiB for
/// 10 s each charge 1.2 x 900 + 128 MiB at every age. Catches a figure that averages the runs or
/// reads the first only.
#[test]
fn two_kept_runs_charge_the_larger_of_their_values() {
    let mut p = class(&[500; 10], 1);
    p.check_and_learn(pts(&[900; 10]), E, true);
    let curve = MemoryCurve::from_first_run((&p, &TailSpans::default()), 4 * GIB, E).unwrap();
    assert_eq!(curve.remaining_max(0), margined(900));
    assert_eq!(curve.remaining_max(8_000), margined(900));
}

/// Asserts that the curve from the first run is the curve of 16 scored runs once a class has
/// them: 23 runs (15 scored) give `of` nothing while the first-run curve exists, and from the
/// 24th (16 scored) the two curves are equal. Catches a first-run curve that reads a profile
/// differently from the shadow's, so that a class's charge would jump at its sixteenth score.
#[test]
fn the_first_run_curve_equals_the_scored_curve_once_sixteen_runs_are_scored() {
    let points = rising(20, 10, (1000, 3000));
    let mut p = class(&points, 23);
    assert_eq!(
        MemoryCurve::of((&p, &TailSpans::default()), 4 * GIB, E),
        None
    );
    assert!(MemoryCurve::from_first_run((&p, &TailSpans::default()), 4 * GIB, E).is_some());
    p.check_and_learn(pts(&points), E, true);
    let scored = MemoryCurve::of((&p, &TailSpans::default()), 4 * GIB, E).unwrap();
    assert_eq!(
        MemoryCurve::from_first_run((&p, &TailSpans::default()), 4 * GIB, E),
        Some(scored)
    );
}
