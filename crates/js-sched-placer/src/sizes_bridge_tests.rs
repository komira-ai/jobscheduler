//! The profiles a server judges curves by between its start and the end of its read of the ended
//! jobs ([`SchedPlacer::begin_teaching`]): the job tables on the in-memory fake, each run with the
//! series its host recorded; every clock is the test's.

use js_sizing::Key;
use js_types::sched::FarmTime;
use js_types::sched::Resources as Capacity;
use js_types::{ManualClock, Timestamp};

use super::super::tests::GIB;
use super::{BRIDGE_PAGES, Teaching};
use crate::engine::Settings;
use crate::engine::rig::Tables;
use crate::place::SchedPlacer;
use crate::sizes::curve_rig::{GRANULARITY, busy_until, queued_of, series_run};
use crate::sizes::{Curves, JobSizes, bounds_of};

/// The farm time every curve is read at.
fn now() -> FarmTime {
    FarmTime::from_millis(5_000_000)
}

/// A placer in mode `curves` that knows one host of 88 cores.
fn placer_in(curves: Curves) -> SchedPlacer {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let placer = SchedPlacer::new(
        settings,
        ManualClock::new(Timestamp::from_millis(5_000_000)),
    );
    let bounds = bounds_of([Capacity::new(88_000, 256 * GIB)]);
    placer.engine().sizes().set_bounds(bounds);
    placer
}

/// `tables` holding 24 freed runs of `steady`, each at 4 cores for its first 100 s of 140: a
/// class whose runs pass its four checks once taught (16 of them scored).
fn steady(tables: &Tables) {
    let points = busy_until(100, 64, 140);
    let granularity = u32::try_from(GRANULARITY).unwrap();
    for at in 0..24 {
        let id = format!("steady-{at:02}");
        series_run(tables, (&id, "steady"), (&points, granularity));
    }
}

/// The class key of `steady`, read off a job queued in `tables`.
fn steady_key(tables: &Tables) -> Key {
    JobSizes::key_of(&queued_of(tables, "probe", "steady"))
}

/// Whether `placer` judges the class of `key` by its curve now.
fn has_curve(placer: &SchedPlacer, key: &Key) -> bool {
    let mut engine = placer.engine();
    engine.sizes().curve_of(key, 3_000, now()).is_some()
}

/// Reads `teaching` through on `placer`.
fn read_through(teaching: &mut Teaching, placer: &SchedPlacer, tables: &Tables) {
    while teaching.read_page(placer, &tables.jobs).unwrap() {}
}

/// The profiles of `placer`, as text.
fn profiles(placer: &SchedPlacer) -> String {
    format!("{:?}", placer.engine().sizes().profiles)
}

/// Asserts that a server begun over the ended runs of a class that passes its four checks judges
/// the class by its curve from the first pass, before any page of the ended jobs is read, under
/// `shadow` and under `on`; and that once the teaching is read through and taught, its profiles
/// are those a teaching of every ended job from the start gives, the newest runs not taught twice.
/// Catches a start that keeps no profile until the whole history is read, so that every job books
/// flat for minutes after each start, and a begin whose runs are counted again by the read.
#[test]
fn a_begun_teaching_judges_a_class_by_its_curve_from_the_first_pass() {
    for curves in [Curves::Shadow, Curves::On] {
        let tables = Tables::new();
        steady(&tables);
        let key = steady_key(&tables);
        let placer = placer_in(curves);
        let mut teaching = placer.begin_teaching(&tables.jobs, BRIDGE_PAGES).unwrap();
        assert_eq!(teaching.pages(), 0, "{curves:?}");
        assert!(
            has_curve(&placer, &key),
            "{curves:?}: the newest runs' curve"
        );
        read_through(&mut teaching, &placer, &tables);
        let _ = placer.teach(teaching);
        assert!(has_curve(&placer, &key), "{curves:?}: once taught");
        let reference = placer_in(curves);
        reference.learn_ended(&tables.jobs).unwrap();
        assert_eq!(profiles(&placer), profiles(&reference), "{curves:?}");
    }
}

/// Asserts that a begin that reads none of the newest runs judges no class by its curve until
/// the teaching is taught, and that one under `off` keeps no profile at all: the newest runs are
/// all the begin teaches the profiles. Catches a begin that reads more than its pages for the
/// profiles, and profiles made under `off`.
#[test]
fn a_begin_of_no_page_or_under_off_judges_no_class_by_its_curve() {
    let tables = Tables::new();
    steady(&tables);
    let key = steady_key(&tables);
    let none = placer_in(Curves::On);
    let teaching = none.begin_teaching(&tables.jobs, 0).unwrap();
    assert_eq!(teaching.bridged(), 0);
    assert!(!has_curve(&none, &key), "no page read");
    let _ = none.teach(teaching);
    let off = placer_in(Curves::Off);
    let teaching = off.begin_teaching(&tables.jobs, BRIDGE_PAGES).unwrap();
    assert_eq!(teaching.bridged(), 24);
    assert_eq!(profiles(&off), "None");
    let _ = off.teach(teaching);
}
