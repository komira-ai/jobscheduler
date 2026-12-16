//! A running job whose class, and target class, has kept no memory run, under
//! `--placement-curves on` (`docs/design/memory-host-charge.md`, section 1): it is charged the
//! larger of its flat figure and its own fresh report at every slot, so it is never charged below
//! what it reports holding; a queued job is tested by the row it is charged once placed; and a
//! `memory-curve` refusal names the jobs charged the furthest below what they hold.
//!
//! The scene is the memory charge's own (`memory_room_tests`), with one more class, `nohist`,
//! taught four runs that each peaked at 2 GiB and recorded no memory series: its flat figure is
//! 2 GiB and it has kept no memory run. A queued job of it is tested by its 2 GiB at every slot.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobRecord};
use js_sizing::MEMORY_SLOTS;

use super::super::Engine;
use super::tests::{
    charge, hear, memory_refusal, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run, peak_run, queued_of, run_booking};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// The flat figure of `nohist`: the mean of its peaks.
const FLAT: u64 = 2 * GIB;

/// What the running job of `nohist` reports holding in the tests that give it a report.
const REPORT: u64 = 20 * GIB;

/// An engine over host `a`, its memory judged by curve, taught the memory charge's four classes
/// and four runs of `nohist` that each peaked at [`FLAT`] and kept no memory series.
fn scene() -> (Engine, Tables) {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    for n in 0..4 {
        let run = peak_run(&tables, (&format!("nohist-{n}"), "nohist"), FLAT);
        assert!(engine.sizes().observe(&run, run_booking()));
    }
    (engine, tables)
}

/// The job `big-1` of `nohist`, `age_ms` old and booking [`FLAT`], live on `a`; its agent's beat
/// at `NOW_MS - 1_000` reports it holding `report` (`None`: names nothing of it).
fn big_on_a(engine: &mut Engine, tables: &Tables, age_ms: u64, report: Option<u64>) -> Booked {
    let model = queued_of(tables, "model", "nohist");
    let booked = running(engine, ("a", "big-1"), (Some(&model), FLAT), Some(age_ms));
    let reports: BTreeMap<String, u64> = report
        .map(|bytes| ("big-1".to_owned(), bytes))
        .into_iter()
        .collect();
    engine.jobs_memory_heard(&host("a"), &reports, at(NOW_MS - 1_000));
    booked
}

/// Asserts the rig: `nohist` has kept no memory run, and a queued job of it is tested by its flat
/// figure, 2 GiB, at every slot. Catches a rig in which `nohist` has a row, so the tests here
/// would not reach the branch of a class with no kept run.
#[test]
fn nohist_has_no_kept_run_and_a_flat_figure_of_2_gib() {
    let (mut engine, tables) = scene();
    let probe = queued_of(&tables, "probe", "nohist");
    let key = crate::sizes::JobSizes::key_of(&probe);
    assert!(
        engine
            .sizes()
            .memory_charge_of(&key, FLAT, at(NOW_MS))
            .is_none()
    );
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(20 * GIB))]);
    let no_jobs: [(&str, Booked); 0] = [];
    walk(&mut engine, &[probe], &open, &no_jobs, NOW_MS);
    assert_eq!(charge(&engine, "a").unwrap().jobs, vec![FLAT; MEMORY_SLOTS]);
}

/// Asserts a running job of a class with no kept run, and no target class, that reports holding
/// 20 GiB by a fresh report while its flat figure is 2 GiB, is charged 20 GiB at slot 0 and at
/// every later slot; and that the walk then refuses a queued job of 2 GiB on a host that books
/// 22 GiB, counting 21 GiB (the 20 GiB and the 1 GiB the reading showed before the job started).
/// Catches the job charged its flat 2 GiB at every slot while it holds 20 GiB, which counted 3 GiB
/// and placed the queued job beside it.
#[test]
fn a_job_of_a_class_with_no_kept_run_is_charged_its_report_at_every_slot() {
    let (mut engine, tables) = scene();
    hear(&mut engine, "a", (1, GIB), NOW_MS - 10_000);
    let booked = big_on_a(&mut engine, &tables, 5_000, Some(REPORT));
    let queued = [queued_of(&tables, "q-1", "nohist")];
    let open = open_of(&[("a", Some(22 * GIB))]);
    let decided = walk(&mut engine, &queued, &open, &[("a", booked)], NOW_MS);
    assert!(placed_on(&decided).is_empty());
    assert_eq!(
        charge(&engine, "a").unwrap().jobs,
        vec![REPORT; MEMORY_SLOTS]
    );
    let refused = memory_refusal(&mut engine, "a");
    let expected = ("q-1".to_owned(), REPORT + GIB, FLAT, 22 * GIB);
    assert_eq!(refused, Some(expected));
}

/// Asserts a job of a class with no kept run that the reading saw is netted from it by its report:
/// 300 s old and reporting 20 GiB on a host whose reading shows 21 GiB, it is charged 20 GiB at
/// every slot and the residual is the 1 GiB beyond it. Catches the reading netted by the flat
/// 2 GiB, which leaves the job's 18 GiB beyond it in the residual and its row at 2 GiB.
#[test]
fn a_job_of_a_class_with_no_kept_run_the_reading_saw_is_netted_by_its_report() {
    let (mut engine, tables) = scene();
    hear(&mut engine, "a", (1, REPORT + GIB), NOW_MS - 1_000);
    let booked = big_on_a(&mut engine, &tables, 300_000, Some(REPORT));
    let open = open_of(&[("a", Some(40 * GIB))]);
    walk(&mut engine, &[], &open, &[("a", booked)], NOW_MS);
    let charged = charge(&engine, "a").unwrap();
    assert_eq!(charged.jobs, vec![REPORT; MEMORY_SLOTS]);
    assert_eq!(charged.residual, GIB);
}

/// What `big-1`, 300 s old, is charged at each slot when its beat reports `report`, heard
/// `report_age_ms` before the walk, on a host whose reading shows 1 GiB.
fn charged_with(report: Option<u64>, report_age_ms: u64) -> Vec<u64> {
    let (mut engine, tables) = scene();
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let model = queued_of(&tables, "model", "nohist");
    let booked = running(
        &mut engine,
        ("a", "big-1"),
        (Some(&model), FLAT),
        Some(300_000),
    );
    let reports: BTreeMap<String, u64> = report
        .map(|bytes| ("big-1".to_owned(), bytes))
        .into_iter()
        .collect();
    engine.jobs_memory_heard(&host("a"), &reports, at(NOW_MS - report_age_ms));
    let open = open_of(&[("a", Some(40 * GIB))]);
    walk(&mut engine, &[], &open, &[("a", booked)], NOW_MS);
    charge(&engine, "a").unwrap().jobs
}

/// Asserts a job of a class with no kept run is charged its flat figure, 2 GiB, at every slot when
/// it has no fresh report: none at all, or one 16 s old (past the 15 s a report stays fresh); and
/// when its report, 1 GiB, is below its flat figure. Catches a stale report taken for a fresh one,
/// and a report below the flat figure lowering the charge under the class's peaks.
#[test]
fn a_job_of_a_class_with_no_kept_run_and_no_report_above_its_flat_figure_is_charged_it() {
    assert_eq!(charged_with(None, 1_000), vec![FLAT; MEMORY_SLOTS]);
    assert_eq!(charged_with(Some(REPORT), 16_000), vec![FLAT; MEMORY_SLOTS]);
    assert_eq!(charged_with(Some(GIB), 1_000), vec![FLAT; MEMORY_SLOTS]);
    assert_eq!(charged_with(Some(FLAT), 1_000), vec![FLAT; MEMORY_SLOTS]);
}

/// Teaches `mixed` 24 runs: twelve hold 2 GiB for 20 s and end; twelve hold 2 GiB for 20 s and
/// then 10 GiB to their 60th second. From its 20th second a job of it is charged 10 GiB (what the
/// runs still running hold there), where its mean row is about 5 GiB (half the runs had ended).
fn teach_mixed(engine: &mut Engine, tables: &Tables) {
    let short = vec![2_048; 20];
    let long = [vec![2_048; 20], vec![10_240; 40]].concat();
    for n in 0..24 {
        let points = if n % 2 == 0 { &short } else { &long };
        let run = memory_run(tables, (&format!("mixed-{n:02}"), "mixed"), points);
        assert!(engine.sizes().observe(&run, run_booking()));
    }
}

/// Asserts a queued job admitted by the walk does not put any slot of its host's charge over the
/// limit once it is charged after placement: on a host that books 17 GiB and shows 1 GiB, of two
/// queued jobs of `mixed` the first is placed (1 + 10 GiB at its late slots) and the second is
/// refused, as it would be charged 10 GiB there too (21 GiB); after the walk every slot of the
/// charge, which holds the placed job by the row it is charged, is within 17 GiB. Catches a job tested by its mean
/// row (about 5 GiB there), which admitted the second and left the host charged about 21 GiB at
/// its late slots.
#[test]
fn a_job_admitted_by_the_walk_never_puts_its_host_over_the_limit_once_charged() {
    let (mut engine, tables) = scene();
    teach_mixed(&mut engine, &tables);
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let queued: Vec<JobRecord> = ["q-1", "q-2"]
        .iter()
        .map(|id| queued_of(&tables, id, "mixed"))
        .collect();
    let limit = 17 * GIB;
    let open = open_of(&[("a", Some(limit))]);
    let no_jobs: [(&str, Booked); 0] = [];
    let decided = walk(&mut engine, &queued, &open, &no_jobs, NOW_MS);
    assert_eq!(placed_on(&decided), ["q-1@a"]);
    let after = charge(&engine, "a").unwrap();
    assert!(
        (0..MEMORY_SLOTS).all(|slot| after.held_at(slot) <= limit),
        "{after:?}"
    );
    assert_eq!(after.peak(), 11 * GIB);
    let refused = memory_refusal(&mut engine, "a").unwrap();
    assert_eq!((refused.0.as_str(), refused.2), ("q-2", 10 * GIB));
}

/// Asserts a `memory-curve` refusal names the jobs charged the furthest below what they report
/// holding, the furthest first, in a field of their own: on a host that books 20 GiB, `named-1`
/// named 2 GiB and holds 6 GiB, `named-2` named 1 GiB and holds 2 GiB, and `run-1` of `compile`,
/// 30 s old, reports nothing; a queued job of `compile` (10 GiB now) is refused at slot 0, and the
/// line's `undercharged=[...]` lists `named-1` (4 GiB below) then `named-2` (1 GiB below), not
/// `run-1`. Catches a refusal that names the jobs by charge alone, where a job charged far below
/// what it holds never appears.
#[test]
fn a_memory_curve_refusal_names_the_jobs_charged_furthest_below_what_they_hold() {
    let (mut engine, tables) = scene();
    hear(&mut engine, "a", (1, 12 * GIB), NOW_MS - 1_000);
    let named_1 = running(&mut engine, ("a", "named-1"), (None, 2 * GIB), Some(60_000));
    let named_2 = running(&mut engine, ("a", "named-2"), (None, GIB), Some(60_000));
    let model = queued_of(&tables, "model", "compile");
    let held = (Some(&model), 12 * GIB);
    let run_1 = running(&mut engine, ("a", "run-1"), held, Some(30_000));
    let reports = BTreeMap::from([
        ("named-1".to_owned(), 6 * GIB),
        ("named-2".to_owned(), 2 * GIB),
    ]);
    engine.jobs_memory_heard(&host("a"), &reports, at(NOW_MS - 1_000));
    let queued = [queued_of(&tables, "c-1", "compile")];
    let open = open_of(&[("a", Some(20 * GIB))]);
    let booked = [("a", named_1), ("a", named_2), ("a", run_1)];
    let decided = walk(&mut engine, &queued, &open, &booked, NOW_MS);
    assert!(placed_on(&decided).is_empty());
    let refused = engine.take_refused();
    let terms = refused.memory_terms(&host("a")).unwrap();
    assert_eq!(terms.slot, 0);
    let text = terms.to_string();
    let expected = format!(
        "undercharged=[named-1 - age=60s charge={}MiB held={}MiB by=flat; named-2 - age=60s \
         charge={}MiB held={}MiB by=flat]",
        2 * GIB / MIB,
        6 * GIB / MIB,
        GIB / MIB,
        2 * GIB / MIB,
    );
    assert!(text.ends_with(&expected), "{text}\n{expected}");
}
