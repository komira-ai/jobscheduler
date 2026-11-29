//! The kind's curve ([`JobSizes::job_curve`]): runs of the job tables on the in-memory fake,
//! each of a thin class of its own that names the kind `early` as its fallback, with the series
//! its host recorded; every clock is the test's. The host has 88 cores, so a curve is held to
//! 22 of them.

use js_types::sched::FarmTime;
use js_types::sched::Resources as Capacity;

use super::{JobCurve, KindCurves};
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{
    burst_at, failed_of, queued_falling_back, series_run_of, spec_falling_back, teach,
};
use crate::sizes::tests::{GIB, booked};
use crate::sizes::{Curves, JobSizes, bounds_of};

/// The farm time every curve is read at.
fn now() -> FarmTime {
    FarmTime::from_millis(5_000_000)
}

/// A history with profiles under `on`, in the kind mode `kinds`, over one host of 88 cores.
fn sizes_in(kinds: KindCurves) -> JobSizes {
    let mut sizes = JobSizes::new()
        .with_curves(Curves::On)
        .with_kind_curves(kinds);
    sizes.set_bounds(bounds_of([Capacity::new(88_000, 256 * GIB)]));
    sizes
}

/// A run of 140 s bursting to 22 cores in the four seconds from second `start`.
fn bursting(start: usize) -> Vec<u16> {
    burst_at(start, 352, 140)
}

/// Teaches `sizes` `runs` runs of `kind` through targets of their own: run `n` is of the class
/// `thin-n` and names `kind` as its fallback, with the CPU series `points` (a point every 2 s).
/// No target has more than one run, so none passes its checks.
fn teach_kind(sizes: &mut JobSizes, tables: &Tables, (kind, runs): (&str, usize), points: &[u16]) {
    let series = [(points.to_vec(), 2)];
    teach_kind_by(sizes, tables, (kind, 0..runs), &series);
}

/// [`teach_kind`] of the runs numbered `runs`, run `n` recording the `n`-th of `series` in turn,
/// each a series and the seconds of each of its points.
fn teach_kind_by(
    sizes: &mut JobSizes,
    tables: &Tables,
    (kind, runs): (&str, std::ops::Range<usize>),
    series: &[(Vec<u16>, u32)],
) {
    for n in runs {
        let (id, class) = (format!("{kind}-run-{n:02}"), format!("thin-{n:02}"));
        let spec = spec_falling_back(&class, kind);
        let (points, granularity) = &series[n % series.len()];
        let job = series_run_of(tables, (&id, spec), (points, *granularity));
        assert!(sizes.observe(&job, booked(2000, 4 * GIB)), "{id}");
    }
}

/// The curves of the queued job of `class` that falls back to `kind`, booking 750 m flat.
fn curves_of(sizes: &JobSizes, tables: &Tables, (class, kind): (&str, &str)) -> JobCurve {
    let job = queued_falling_back(tables, &format!("next-{class}-{kind}"), (class, kind));
    let key = JobSizes::key_of(&job);
    let fallback = JobSizes::fallback_key_of(&job);
    sizes.job_curve(&key, fallback.as_ref(), 750, now())
}

/// The curve the class `class` passes with, read by its own key, booking 750 m flat.
fn class_curve(sizes: &JobSizes, tables: &Tables, class: &str) -> js_sizing::Curve {
    let job = crate::sizes::curve_rig::queued_of(tables, &format!("probe-{class}"), class);
    let curve = sizes.curve_of(&JobSizes::key_of(&job), 750, now());
    curve.expect("the class passes its checks")
}

/// Asserts that under `--placement-kind-curves on` the 24 runs of 24 different targets of the
/// kind `early` teach the kind a curve that passes its checks, and that a job of a class with no
/// run of its own books that curve: 22 cores at the slots of the burst (seconds 20 to 23), a
/// quarter core elsewhere. Catches a run taught to its class alone (the kind never passes), and
/// a thin class that books flat though its kind passes.
#[test]
fn a_thin_class_with_a_passing_kind_books_the_kinds_curve() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach_kind(&mut sizes, &tables, ("early", 24), &bursting(20));
    let kind = class_curve(&sizes, &tables, "early");
    let got = curves_of(&sizes, &tables, ("cold", "early"));
    assert_eq!(got.booked.as_ref(), Some(&kind));
    assert_eq!(got.kind.as_ref(), Some(&kind));
    let slots: Vec<u64> = [9, 10, 11, 12].map(|slot| kind.booking(slot)).to_vec();
    assert_eq!(slots, [250, 22_000, 22_000, 250]);
    let thin = JobSizes::key_of(&queued_falling_back(&tables, "own", ("cold", "early")));
    assert_eq!(
        sizes.curve_of(&thin, 750, now()),
        None,
        "no curve of its own"
    );
}

/// Asserts that a thin class books flat when its kind does not pass: a kind of 23 runs (15
/// scored, short of 16), a kind whose curve predicts no better than its flat level (runs flat at
/// one core or two, by turns), and a kind with no profile at all; in every case no kind curve is recorded
/// either. Catches a kind read before it passes its checks.
#[test]
fn a_thin_class_whose_kind_fails_its_checks_books_flat() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach_kind(&mut sizes, &tables, ("short", 23), &bursting(20));
    let level = [16_u16, 32].map(|level| (vec![level; 10], 1));
    teach_kind_by(&mut sizes, &tables, ("level", 0..24), &level);
    let flat = JobCurve {
        booked: None,
        kind: None,
    };
    for kind in ["short", "level", "unknown"] {
        assert_eq!(curves_of(&sizes, &tables, ("cold", kind)), flat, "{kind}");
    }
    let series = [(bursting(20), 2)];
    teach_kind_by(&mut sizes, &tables, ("short", 23..24), &series);
    let passes = curves_of(&sizes, &tables, ("cold", "short"));
    assert!(passes.booked.is_some(), "the 24th run of the kind");
}

/// Asserts that a class that passes its own checks books its own curve, never its kind's, and
/// records no kind curve: the class bursts at second 20 and its kind at second 60. Catches a
/// kind read in place of a class that passes.
#[test]
fn a_passing_class_books_its_own_curve_and_not_its_kinds() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach(&mut sizes, &tables, ("own", 24), &bursting(20));
    teach_kind(&mut sizes, &tables, ("late", 24), &bursting(60));
    let own = class_curve(&sizes, &tables, "own");
    assert_ne!(own, class_curve(&sizes, &tables, "late"));
    let got = curves_of(&sizes, &tables, ("own", "late"));
    assert_eq!(got.booked, Some(own));
    assert_eq!(got.kind, None);
}

/// Asserts the three kind modes for a thin class whose kind passes: `on` books the kind's curve
/// and records it; `shadow` records it and books flat; `off` neither, and teaches the kind
/// nothing, so the kind has no profile though 24 of its runs were observed. Catches a shadow
/// that books, and an off that still teaches or reads the kind.
#[test]
fn shadow_records_the_kinds_curve_and_off_neither_teaches_nor_reads_it() {
    for (kinds, booked, recorded) in [
        (KindCurves::On, true, true),
        (KindCurves::Shadow, false, true),
        (KindCurves::Off, false, false),
    ] {
        let tables = Tables::new();
        let mut sizes = sizes_in(kinds);
        teach_kind(&mut sizes, &tables, ("early", 24), &bursting(20));
        let got = curves_of(&sizes, &tables, ("cold", "early"));
        assert_eq!(
            (got.booked.is_some(), got.kind.is_some()),
            (booked, recorded),
            "{kinds:?}"
        );
        let probe = crate::sizes::curve_rig::queued_of(&tables, "probe", "early");
        let taught = sizes
            .curve_of(&JobSizes::key_of(&probe), 750, now())
            .is_some();
        assert_eq!(taught, recorded, "{kinds:?}: the kind's profile");
    }
}

/// Asserts that `off` reads no kind curve even when the kind's key holds a passing profile of
/// its own (a class named as the kind is, taught directly): the mode, not the profile, decides.
/// Catches a fallback read whatever the mode.
#[test]
fn off_reads_no_kind_curve_though_the_kinds_profile_passes() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::Off);
    teach(&mut sizes, &tables, ("early", 24), &bursting(20));
    let got = curves_of(&sizes, &tables, ("cold", "early"));
    assert_eq!((got.booked, got.kind), (None, None));
}

/// Asserts that a run of a target that is no success counts in its kind's check 4 as a run with
/// no usable series: a kind that passes stops passing once 5 of its last 16 runs failed (11 of
/// 16 usable, under the 12 it needs). Catches a failed run left out of its kind's window.
#[test]
fn a_failed_run_counts_in_its_kinds_window_as_no_usable_series() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach_kind(&mut sizes, &tables, ("early", 24), &bursting(20));
    for n in 0..5 {
        let got = curves_of(&sizes, &tables, ("cold", "early"));
        assert!(got.booked.is_some(), "{n} failed runs");
        let spec = spec_falling_back(&format!("failing-{n}"), "early");
        let job = failed_of(&tables, &format!("failed-{n}"), spec);
        let _ = sizes.observe(&job, booked(2000, 4 * GIB));
    }
    let got = curves_of(&sizes, &tables, ("cold", "early"));
    assert_eq!(got.booked, None, "5 failed runs");
}

/// Asserts the words of the kind mode: `off`, `shadow` and `on` read as the mode they name and
/// spell it back; an upper-case, padded or empty word is none; and the mode is `shadow` unless
/// set. Catches a parse that ignores case or trims, and a default that books by kind.
#[test]
fn the_kind_modes_are_read_by_their_words_and_shadow_is_the_default() {
    for kinds in [KindCurves::Off, KindCurves::Shadow, KindCurves::On] {
        assert_eq!(KindCurves::parse(kinds.as_str()), Some(kinds));
    }
    assert_eq!(
        [KindCurves::Off, KindCurves::Shadow, KindCurves::On].map(KindCurves::as_str),
        ["off", "shadow", "on"]
    );
    for word in ["On", " on", ""] {
        assert_eq!(KindCurves::parse(word), None, "{word:?}");
    }
    assert_eq!(KindCurves::default(), KindCurves::Shadow);
    assert_eq!(JobSizes::new().kind_curves(), KindCurves::Shadow);
}
