//! The unread bound through the placer's walk: a host of 88 cores that reads low takes at most a
//! quarter of its cores (22 000 m) of jobs placed since its readings last covered its work, in
//! one walk and until a reading covers them, whether it books by curve or flat.

use js_jobs::{JobRecord, Needs};
use js_sched::RefusalKind;
use js_types::Resources;

use super::{MIB, NOW_MS, engine_in, mode, reading, refusal, walk};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;

/// The most unread CPU a host of the tests takes, in millicores.
const BOUND: u64 = 22_000;

/// A host `a` in mode `curves`, read twice: idle, then 2 000 m busy over the window up to
/// [`NOW_MS`], so it is charged by measurement and reads low.
fn reads_low(curves: Curves) -> Engine {
    let mut engine = engine_in(mode(curves), CurveSettings::default(), &["a"]);
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 2_000)), at(NOW_MS));
    engine
}

/// `count` queued jobs `<prefix>-<n>` that name 2 000 m.
fn named(tables: &Tables, prefix: &str, count: usize) -> Vec<JobRecord> {
    let needs = Needs::Shape(Resources::new(2_000, MIB, 0, None).unwrap());
    let id = |n| format!("{prefix}-{n:02}");
    (0..count)
        .map(|n| tables.submit_with(&id(n), needs.clone(), 600))
        .collect()
}

/// Asserts that one walk of 40 jobs of 2 000 m onto a host that reads 2 000 m, which its CPU
/// cap alone would take all of (80 000 m with the reading, of 96 800 m), is cut to 11 (22 000 m)
/// whether the host books by curve or flat, the 12th refused as `unread-cpu` with 22 000 m
/// counted, 2 000 m new and the bound as its limit, and the 28 behind it waiting with a host
/// they can run on; and that the host takes 11 more only once two readings after the walk have
/// held them (the first reading after them covers nothing it did not hold at the reading
/// before). Catches a host filled from one low reading by either rule, and a bound that a
/// reading which does not cover the walk's jobs lifts.
#[test]
fn one_walk_onto_a_host_that_reads_low_is_cut_to_a_quarter_of_its_cores() {
    for curves in [Curves::On, Curves::Off] {
        let tables = Tables::new();
        let mut engine = reads_low(curves);
        let queued = named(&tables, "new", 40);
        let (placed, waiting) = walk(&mut engine, &queued, (&["a"], NOW_MS));
        assert_eq!((placed.len(), waiting.len()), (11, 29), "{curves:?}");
        assert!(waiting.iter().all(|(_, capable)| *capable), "{curves:?}");
        let figures = refusal(&mut engine, "a", RefusalKind::UnreadCpu);
        let figures = figures.map(|(_, counted, new, limit)| (counted, new, limit));
        assert_eq!(figures, Some((BOUND, 2_000, BOUND)), "{curves:?}");

        let left: Vec<JobRecord> = queued
            .into_iter()
            .filter(|job| !placed.contains_key(&job.id))
            .collect();
        engine.heard(&host("a"), Some(&reading(3, 4_000)), at(NOW_MS + 5_000));
        let (placed, _) = walk(&mut engine, &left, (&["a"], NOW_MS + 5_000));
        assert_eq!(placed.len(), 0, "{curves:?}: no reading covers them yet");
        engine.heard(&host("a"), Some(&reading(4, 6_000)), at(NOW_MS + 10_000));
        let (placed, _) = walk(&mut engine, &left, (&["a"], NOW_MS + 10_000));
        assert_eq!(placed.len(), 11, "{curves:?}");
    }
}

/// Asserts that a host with nothing unread takes any one job, however large, and nothing beside
/// it until a reading covers it: on the host that reads low a job of 30 000 m is placed, and a job
/// of 1000 m walked behind it is refused as `unread-cpu` with 30 000 m counted. Catches a bound
/// that keeps a job above it off every host for good.
#[test]
fn a_host_with_nothing_unread_takes_one_job_above_the_bound() {
    let tables = Tables::new();
    let mut engine = reads_low(Curves::On);
    let big = Needs::Shape(Resources::new(30_000, MIB, 0, None).unwrap());
    let small = Needs::Shape(Resources::new(1_000, MIB, 0, None).unwrap());
    let queued = [
        tables.submit_with("big", big, 600),
        tables.submit_with("small", small, 600),
    ];
    let (placed, waiting) = walk(&mut engine, &queued, (&["a"], NOW_MS));
    assert_eq!(
        placed.keys().map(|job| job.as_str()).collect::<Vec<_>>(),
        ["big"]
    );
    assert_eq!(waiting.len(), 1);
    let figures = refusal(&mut engine, "a", RefusalKind::UnreadCpu);
    assert_eq!(figures, Some(("small".to_owned(), 30_000, 1_000, BOUND)));
}

/// Asserts that a host with no fresh reading is not bounded: a host never read, charged by the
/// jobs' numbers alone, takes all 40 jobs of 2000 m in one walk (80 000 m of its 96 800 m) and
/// refuses none as `unread-cpu`, as no reading would come to cover them. Catches a bound that
/// holds a host whose readings stopped at a quarter of its cores for good.
#[test]
fn a_host_with_no_fresh_reading_is_not_bounded() {
    for curves in [Curves::On, Curves::Off] {
        let tables = Tables::new();
        let mut engine = engine_in(mode(curves), CurveSettings::default(), &["a"]);
        let queued = named(&tables, "new", 40);
        let (placed, _) = walk(&mut engine, &queued, (&["a"], NOW_MS));
        assert_eq!(placed.len(), 40, "{curves:?}");
        let refused = refusal(&mut engine, "a", RefusalKind::UnreadCpu);
        assert_eq!(refused, None, "{curves:?}");
    }
}
