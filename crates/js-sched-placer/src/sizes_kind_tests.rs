//! The kind's curve ([`JobSizes::ahead_of`], [`JobSizes::kind_curve_of`]): runs of the job tables on the in-memory fake,
//! each of a thin class of its own that names the kind `early` as its fallback, with the series
//! its host recorded; every clock is the test's. The host has 88 cores.

use js_types::sched::FarmTime;
use js_types::sched::Resources as Capacity;

use js_sizing::JobCurve;

use super::KindCurves;
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{
    burst_at, failed_of, memory_run_at, memory_run_of, queued_falling_back, series_run_of,
    spec_falling_back, teach, without_series_of,
};
use crate::sizes::tests::{GIB, booked};
use crate::sizes::{Ahead, CurveCache, Curves, JobSizes, Resource, bounds_of};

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
/// No target has more than one run: each has a one-run curve of its own, which a job of that
/// target would book; a job of a class with no run books its kind's.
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

/// The curves a job of a class that falls back to a kind is read by.
#[derive(Debug, PartialEq)]
struct Read {
    /// The curve it is booked by, when it has one.
    booked: Option<JobCurve>,
    /// The curve of its kind recorded beside its flat booking, when its class has none of its own
    /// and its kind has one.
    kind: Option<JobCurve>,
}

/// The curves of the queued job of `class` that falls back to `kind`.
fn curves_of(sizes: &JobSizes, tables: &Tables, (class, kind): (&str, &str)) -> Read {
    let job = queued_falling_back(tables, &format!("next-{class}-{kind}"), (class, kind));
    let keys = JobSizes::mean_keys_of(&job);
    let mut cache = CurveCache::default();
    let ahead = sizes.ahead_of(&keys, Resource::Cpu, (0, now()), &mut cache);
    Read {
        booked: ahead.and_then(|ahead| ahead.curve),
        kind: sizes.kind_curve_of(&keys, now(), &mut cache),
    }
}

/// The curve of the class `class` of a job that names no fallback, read by its own key.
fn own_curve(sizes: &JobSizes, tables: &Tables, class: &str) -> Option<JobCurve> {
    let job = crate::sizes::curve_rig::queued_of(tables, &format!("probe-{class}"), class);
    let keys = JobSizes::mean_keys_of(&job);
    let ahead = sizes.ahead_of(&keys, Resource::Cpu, (0, now()), &mut CurveCache::default());
    ahead.and_then(|ahead| ahead.curve)
}

/// The curve of the class `class`, which it has.
fn class_curve(sizes: &JobSizes, tables: &Tables, class: &str) -> JobCurve {
    own_curve(sizes, tables, class).expect("the class has a curve")
}

/// Asserts that under `--placement-kind-curves on` the 24 runs of 24 different targets of the
/// kind `early` teach the kind a curve, and that a job of a class with no run of its own books
/// that curve: 22 cores at the points of the burst (seconds 20 to 23), a quarter core elsewhere.
/// Catches a run taught to its class alone (the kind never learns), and a thin class that books
/// flat though its kind has a curve.
#[test]
fn a_thin_class_with_a_kind_that_has_a_curve_books_the_kinds_curve() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach_kind(&mut sizes, &tables, ("early", 24), &bursting(20));
    let kind = class_curve(&sizes, &tables, "early");
    let got = curves_of(&sizes, &tables, ("cold", "early"));
    assert_eq!(got.booked.as_ref(), Some(&kind));
    assert_eq!(got.kind.as_ref(), Some(&kind));
    let points = [19_999, 20_000, 23_999, 24_000].map(|at| kind.value_at(at));
    assert_eq!(points, [250, 22_000, 22_000, 250]);
    assert_eq!(
        own_curve(&sizes, &tables, "cold"),
        None,
        "no curve of its own"
    );
}

/// Asserts that a thin class books its kind's curve whatever the kind's checks say, and flat only
/// when its kind has no curve: a kind of one run (none scored), a kind of 23 (15 scored, short of
/// 16) and a kind whose curve predicts no better than its flat level (runs flat at one core or
/// two, by turns) each give the kind curve, booked and recorded; a kind with no profile, and one
/// whose runs recorded no series, give none. A thin class has no run of its own, so it is read by
/// the 90th percentile of the kind's runs at each point, not by their mean: the runs of `single`
/// and `short` are alike, so that is the kind's own curve; the 24 runs of `level` are 12 at one
/// core and 12 at two, whose mean is 1500 m but whose 22nd smallest (`ceil(0.9 x 24)`) is 2000 m,
/// so the thin class books two cores at each of the ten points, booked and recorded, where the
/// kind's own class books 1500 m. Catches a kind curve the checks still gate, one read for a kind
/// that has kept no run, and a thin class read by the kind's mean where it should be read by the
/// 90th percentile.
#[test]
fn a_thin_class_books_its_kinds_curve_whatever_the_kinds_checks() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach_kind(&mut sizes, &tables, ("single", 1), &bursting(20));
    teach_kind(&mut sizes, &tables, ("short", 23), &bursting(20));
    let level = [16_u16, 32].map(|level| (vec![level; 10], 1));
    teach_kind_by(&mut sizes, &tables, ("level", 0..24), &level);
    for kind in ["single", "short", "level"] {
        let got = curves_of(&sizes, &tables, ("cold", kind));
        let curve = class_curve(&sizes, &tables, kind);
        let curve = if kind == "level" {
            assert_eq!(
                curve.values(),
                [1500; 10],
                "the kind's own class books the mean"
            );
            JobCurve::new(1_000, 0, vec![2_000; 10])
        } else {
            curve
        };
        assert_eq!(got.booked.as_ref(), Some(&curve), "{kind}");
        assert_eq!(got.kind, Some(curve), "{kind}");
    }
    let spec = spec_falling_back("bare-target", "bare");
    let bare = without_series_of(&tables, "bare-run", spec);
    assert!(sizes.observe(&bare, booked(2000, 4 * GIB)));
    let flat = Read {
        booked: None,
        kind: None,
    };
    for kind in ["bare", "unknown"] {
        assert_eq!(curves_of(&sizes, &tables, ("cold", kind)), flat, "{kind}");
    }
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
        let taught = own_curve(&sizes, &tables, "early").is_some();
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
/// no usable series, and that the kind keeps its curve: once 5 of its last 16 runs failed (11 of
/// 16 usable, under the 12 of check 4) the kind no longer counts as usable on `/metrics`, and a
/// thin class still books the kind's curve, unchanged. Catches a failed run left out of its
/// kind's window, and a kind curve check 4 still turns flat.
#[test]
fn a_failed_run_counts_in_its_kinds_window_and_the_kind_keeps_its_curve() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach_kind(&mut sizes, &tables, ("early", 24), &bursting(20));
    let before = curves_of(&sizes, &tables, ("cold", "early"));
    assert!(before.booked.is_some());
    assert_eq!(sizes.curve_counts().2.usable, 1, "the kind alone");
    for n in 0..5 {
        let spec = spec_falling_back(&format!("failing-{n}"), "early");
        let job = failed_of(&tables, &format!("failed-{n}"), spec);
        let _ = sizes.observe(&job, booked(2000, 4 * GIB));
    }
    assert_eq!(sizes.curve_counts().2.usable, 0, "5 failed runs");
    let after = curves_of(&sizes, &tables, ("cold", "early"));
    assert_eq!(after.booked, before.booked);
}

/// Asserts the words of the kind mode: `off`, `shadow` and `on` read as the mode they name and
/// spell it back; an upper-case, padded or empty word is none; and the mode is `on` unless set,
/// so a job whose class has no curve books its kind's. Catches a parse that ignores case or trims,
/// and a default that books flat where the kind has a curve.
#[test]
fn the_kind_modes_are_read_by_their_words_and_on_is_the_default() {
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
    assert_eq!(KindCurves::default(), KindCurves::On);
    assert_eq!(JobSizes::new().kind_curves(), KindCurves::On);
}

/// Asserts that a history that knows no host reads no kind curve and no term of any class: a
/// class and a kind taught 24 runs, read before any host's bounds are set, answer none of
/// [`JobSizes::ahead_of`] and [`JobSizes::kind_curve_of`]; with the bounds set the kind answers its
/// curve. Catches a curve read with no host to hold it to.
#[test]
fn a_history_that_knows_no_host_reads_no_curve_of_a_class_or_its_kind() {
    let tables = Tables::new();
    let mut sizes = sizes_in(KindCurves::On);
    teach_kind(&mut sizes, &tables, ("early", 24), &bursting(20));
    let mut unbounded = JobSizes::new()
        .with_curves(Curves::On)
        .with_kind_curves(KindCurves::On);
    teach_kind(&mut unbounded, &tables, ("late", 24), &bursting(20));
    let job = queued_falling_back(&tables, "next-cold-late", ("cold", "late"));
    let keys = JobSizes::mean_keys_of(&job);
    let mut cache = CurveCache::default();
    assert_eq!(unbounded.kind_curve_of(&keys, now(), &mut cache), None);
    let ahead = unbounded.ahead_of(&keys, Resource::Cpu, (0, now()), &mut cache);
    assert_eq!(ahead, None);
    let job = queued_falling_back(&tables, "next-cold-early", ("cold", "early"));
    let keys = JobSizes::mean_keys_of(&job);
    assert!(sizes.kind_curve_of(&keys, now(), &mut cache).is_some());
}

/// Teaches `sizes` `runs` memory runs of `kind` through targets of their own: run `n` is of the
/// class `thin-mem-n` and names `kind` as its fallback, holding `mib` MiB for `secs` seconds (a
/// point a second).
fn teach_kind_memory(
    sizes: &mut JobSizes,
    tables: &Tables,
    (kind, runs): (&str, usize),
    (secs, mib): (usize, u32),
) {
    for n in 0..runs {
        let (id, class) = (format!("{kind}-mem-{n:02}"), format!("thin-mem-{n:02}"));
        let spec = spec_falling_back(&class, kind);
        let job = memory_run_of(tables, (&id, spec), (1, &vec![mib; secs]));
        assert!(sizes.observe(&job, booked(2000, 4 * GIB)), "{id}");
    }
}

/// What the queued job of `class`, which falls back to `kind` and is `age_ms` old, is charged of
/// memory.
fn memory_ahead(
    sizes: &JobSizes,
    tables: &Tables,
    (class, kind): (&str, &str),
    age_ms: u64,
) -> Ahead {
    let job = queued_falling_back(
        tables,
        &format!("mem-{class}-{kind}-{age_ms}"),
        (class, kind),
    );
    let keys = JobSizes::mean_keys_of(&job);
    let mut cache = CurveCache::default();
    let ahead = sizes.ahead_of(&keys, Resource::Memory, (age_ms, now()), &mut cache);
    ahead.expect("bounds are known")
}

/// Asserts that a job whose class and target class have no memory run is charged its kind's
/// memory curve under `--placement-kind-curves on` and its flat figure otherwise: three runs of
/// 20 s at 1 GiB, taught through classes of their own that name the kind `early`, give a job of
/// the class `cold` that names `early` twenty points of 1 GiB under `on`, and no curve, and no
/// kept run, under `shadow` and `off`. Catches a memory curve read from the kind whatever the
/// mode, and a kind's memory curve never read.
#[test]
fn a_job_with_no_memory_run_of_its_own_is_charged_its_kinds_memory_curve_under_on_only() {
    for (kinds, expected) in [
        (KindCurves::On, Some(vec![GIB; 20])),
        (KindCurves::Shadow, None),
        (KindCurves::Off, None),
    ] {
        let tables = Tables::new();
        let mut sizes = sizes_in(kinds);
        teach_kind_memory(&mut sizes, &tables, ("early", 3), (20, 1_024));
        let got = memory_ahead(&sizes, &tables, ("cold", "early"), 0);
        assert_eq!(got.has_run, expected.is_some(), "{kinds:?}");
        let values = got.curve.map(|curve| curve.values().to_vec());
        assert_eq!(values, expected, "{kinds:?}");
    }
}

/// Asserts that a job that has outlived the runs of its own class has no curve, in every kind mode,
/// and is charged its class's flat figure, not its kind's memory curve: the class `own` kept runs of
/// 10 s at 1 GiB, its kind `early` runs of 30 s at 2 GiB. A job of `own` 15 s old, and one 40 s old,
/// have no curve, a kept run and a flat figure of 1 GiB; a job 5 s old is charged its class's five
/// points left of 1 GiB and nothing after them, with no kind's curve following. Catches an
/// outlived job, or one within its class's runs, charged the kind's long compiles.
#[test]
fn a_job_that_outlived_its_class_s_memory_runs_is_charged_its_flat_figure_not_its_kinds_curve() {
    for kinds in [KindCurves::On, KindCurves::Shadow, KindCurves::Off] {
        let tables = Tables::new();
        let mut sizes = sizes_in(kinds);
        for n in 0..3 {
            let own = memory_run_at(&tables, (&format!("own-{n}"), "own"), (1, &[1_024; 10]));
            assert!(sizes.observe(&own, booked(2000, 4 * GIB)), "own-{n}");
        }
        teach_kind_memory(&mut sizes, &tables, ("early", 3), (30, 2_048));
        for age_ms in [15_000, 40_000] {
            let got = memory_ahead(&sizes, &tables, ("own", "early"), age_ms);
            assert_eq!(
                (got.curve, got.has_run, got.flat),
                (None, true, GIB),
                "{kinds:?} {age_ms} ms old"
            );
        }
        let own = memory_ahead(&sizes, &tables, ("own", "early"), 5_000);
        let values = own.curve.map(|curve| curve.values().to_vec());
        assert_eq!(values, Some(vec![GIB; 5]), "{kinds:?}");
    }
}
