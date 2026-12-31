//! A running job whose class, target class and kind have kept no memory run, under
//! `--placement-curves on` (`docs/design/memory-host-charge.md`, section 1): it is its flat figure
//! for as long as it runs, or its own fresh report for as long as it runs when that is larger (the
//! larger of the two at every offset, for its life), so a report only raises it and never lowers
//! it; a queued job is tested by the term it is charged once placed; and a class with no run is
//! never charged a cold figure or a margin.
//!
//! The scene is the memory sum's own (`memory_room_tests`), with one more class, `nohist`,
//! taught four runs that each peaked at 2 GiB and recorded no memory series: its flat figure is
//! 2 GiB and it has kept no memory run. A queued job of it is tested by its 2 GiB for its life.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId, JobRecord};
use js_sizing::faded;

use super::super::Engine;
use super::tests::{
    charge, hear, memory_refusal, memory_refusal_at, naming, open_of, placed_on, running, walk,
    world,
};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run, peak_run, queued_of, run_booking};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// The flat figure of `nohist`: the mean of its peaks.
const FLAT: u64 = 2 * GIB;

/// A job `keeper` live on `a` that books and holds no memory, has no class and started 600 s before
/// [`NOW_MS`], before every reading here: a reading no job ran in is the host's own use and never
/// raises the sum (`docs/design/memory-host-charge.md`), so a test that needs a reading of 1 GiB
/// to count in full holds the keeper, which adds nothing of its own to the sum.
fn keep_a(engine: &mut Engine) {
    running(engine, ("a", "keeper"), (None, 0), Some(600_000));
}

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

/// `correction` faded to `ms` ahead, as the sum fades it, in bytes.
fn faded_to(correction: i64, ms: u64) -> u64 {
    u64::try_from(faded(correction, ms)).unwrap()
}

/// `big-1`'s term in `held` at each of `offsets_ms` ahead.
fn big_at(held: &crate::engine::memory_room::HostCharge, offsets_ms: &[u64]) -> Vec<u64> {
    let job = JobId::parse("big-1").unwrap();
    offsets_ms
        .iter()
        .map(|ms| held.job_at(&job, *ms).unwrap())
        .collect()
}

/// Asserts the rig: `nohist` has kept no memory run, and a queued job of it is tested by its flat
/// figure, 2 GiB, for its life: at 0, just before and at 62 s, and an hour on. Catches a rig in
/// which `nohist` has a curve, so the tests here would not reach the branch of a class with no kept
/// run, and a flat figure that is charged for 62 s only, so that a job that outlives it counts 0
/// while it still holds its memory.
#[test]
fn nohist_has_no_kept_run_and_a_flat_figure_of_2_gib_for_its_life() {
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
    let held = charge(&engine, "a").unwrap();
    let job = JobId::parse("probe").unwrap();
    let at = [0, 61_999, 62_000, 3_600_000];
    let terms = at.map(|ms| held.job_at(&job, ms).unwrap());
    assert_eq!(terms, [FLAT; 4]);
}

/// Asserts a running job of a class with no kept run, and no target class, that reports holding 20
/// GiB by a fresh report while its flat figure is 2 GiB, is charged its 20 GiB report at every
/// offset, now, 20 s, 61,999 ms, 62 s and an hour on, as the larger of its flat 2 GiB and the
/// report; and that the walk then refuses a queued job of 2 GiB on a host that books 22 GiB,
/// counting 21 GiB (the 20 GiB and the 1 GiB the reading showed before the job started, which
/// counts in full because a `keeper` job of nothing, started before the reading, is on the host).
/// Catches the job charged its flat 2 GiB while it holds 20 GiB, which counted 3 GiB and placed the
/// queued job beside it, and a report faded away to the flat figure after 62 s.
#[test]
fn a_job_of_a_class_with_no_kept_run_is_charged_its_report_for_its_life() {
    let (mut engine, tables) = scene();
    hear(&mut engine, "a", (1, GIB), NOW_MS - 10_000);
    keep_a(&mut engine);
    let booked = big_on_a(&mut engine, &tables, 5_000, Some(REPORT));
    let queued = [queued_of(&tables, "q-1", "nohist")];
    let open = open_of(&[("a", Some(22 * GIB))]);
    let decided = walk(&mut engine, &queued, &open, &[("a", booked)], NOW_MS);
    assert!(placed_on(&decided).is_empty());
    let held = charge(&engine, "a").unwrap();
    let at = [0, 20_000, 61_999, 62_000, 3_600_000];
    assert_eq!(big_at(&held, &at), [REPORT; 5]);
    let refused = memory_refusal(&mut engine, "a");
    let expected = ("q-1".to_owned(), REPORT + GIB, FLAT, 22 * GIB);
    assert_eq!(refused, Some(expected));
}

/// Asserts a job of a class with no kept run that the reading saw is netted from it by its report:
/// 300 s old and reporting 20 GiB on a host whose reading shows 21 GiB, it is charged 20 GiB now and
/// the host term is the 1 GiB beyond it, so the sum is the reading at offset 0 and the readings'
/// correction in it is the job's 18 GiB above its flat figure and the 1 GiB. Catches the reading
/// netted by the flat 2 GiB, which leaves the job's 18 GiB beyond it in the host term as well as in
/// the job's, and a job whose report is not held for its life. The job is charged 20 GiB an hour
/// on too.
#[test]
fn a_job_of_a_class_with_no_kept_run_the_reading_saw_is_netted_by_its_report() {
    let (mut engine, tables) = scene();
    hear(&mut engine, "a", (1, REPORT + GIB), NOW_MS - 1_000);
    let booked = big_on_a(&mut engine, &tables, 300_000, Some(REPORT));
    let open = open_of(&[("a", Some(40 * GIB))]);
    walk(&mut engine, &[], &open, &[("a", booked)], NOW_MS);
    let held = charge(&engine, "a").unwrap();
    assert_eq!(big_at(&held, &[0, 3_600_000]), [REPORT; 2]);
    assert_eq!(held.total_at(0), REPORT + GIB);
    let beyond = i64::try_from(REPORT - FLAT + GIB).unwrap();
    assert_eq!(held.correction_at(0), beyond);
}

/// What `big-1`, 300 s old, is charged now when its beat reports `report`, heard `report_age_ms`
/// before the walk, on a host whose reading shows 1 GiB.
fn charged_with(report: Option<u64>, report_age_ms: u64) -> u64 {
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
    big_at(&charge(&engine, "a").unwrap(), &[0])[0]
}

/// Asserts a job of a class with no kept run is its flat figure, 2 GiB, now when it has no fresh
/// report: none at all, or one 16 s old (past the 15 s a report stays fresh); and that a fresh
/// report above it (20 GiB) is charged, while one equal to it (2 GiB) or below it (1 GiB) leaves the
/// flat figure. Catches a stale report taken for a fresh one, and a report below the flat figure
/// that lowers the term.
#[test]
fn a_job_of_a_class_with_no_kept_run_is_its_flat_figure_unless_a_fresh_report_above_it_raises_it() {
    assert_eq!(charged_with(None, 1_000), FLAT);
    assert_eq!(charged_with(Some(REPORT), 16_000), FLAT);
    assert_eq!(charged_with(Some(REPORT), 15_000), REPORT);
    assert_eq!(charged_with(Some(GIB), 1_000), FLAT);
    assert_eq!(charged_with(Some(FLAT), 1_000), FLAT);
}

/// Teaches `mixed` 24 runs: twelve hold 2 GiB for 20 s and end; twelve hold 2 GiB for 20 s and
/// then 10 GiB to their 60th second. From its 20th second a job of it is charged 10 GiB, the mean
/// of the runs still running then (the twelve that ended are left out).
fn teach_mixed(engine: &mut Engine, tables: &Tables) {
    let short = vec![2_048; 20];
    let long = [vec![2_048; 20], vec![10_240; 40]].concat();
    for n in 0..24 {
        let points = if n % 2 == 0 { &short } else { &long };
        let run = memory_run(tables, (&format!("mixed-{n:02}"), "mixed"), points);
        assert!(engine.sizes().observe(&run, run_booking()));
    }
}

/// Asserts the walk charges a job it places by the curve it tested it by, so no offset of its
/// host's sum is over the limit once the jobs are added: on a host that books 21 GiB and shows
/// 1 GiB, of three queued jobs of `mixed` (2 GiB for 20 s, then 10 GiB to 60 s) the first two are
/// placed (20 GiB for the last 40 s, and the reading's faded 154 MiB beside it) and the third is
/// refused at offset 20 000 ms with that counted, 10 GiB new and 21 GiB the limit; after the walk
/// the sum's peak, 20 GiB and the reading's 154 MiB, is within the limit. The host holds a `keeper`
/// job of nothing that started before the reading, so the reading counts in full. Catches a job
/// charged the mean with the ended runs counted 0 (5 GiB: the third would be placed and the jobs
/// would later count 30 GiB) and a job charged its first seconds (2 GiB) for its life.
#[test]
fn a_job_admitted_by_the_walk_never_puts_its_host_over_the_limit_once_charged() {
    let (mut engine, tables) = scene();
    teach_mixed(&mut engine, &tables);
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    keep_a(&mut engine);
    let queued: Vec<JobRecord> = ["q-1", "q-2", "q-3"]
        .iter()
        .map(|id| queued_of(&tables, id, "mixed"))
        .collect();
    let limit = 21 * GIB;
    let open = open_of(&[("a", Some(limit))]);
    let no_jobs: [(&str, Booked); 0] = [];
    let decided = walk(&mut engine, &queued, &open, &no_jobs, NOW_MS);
    assert_eq!(placed_on(&decided), ["q-1@a", "q-2@a"]);
    let after = charge(&engine, "a").unwrap();
    let reading = faded_to(i64::try_from(GIB).unwrap(), 20_000);
    assert_eq!(after.peak().total, 20 * GIB + reading);
    assert!(after.peak().total <= limit);
    assert_eq!(after.total_at(0), 5 * GIB);
    let (figures, found) = memory_refusal_at(&mut engine, "a").unwrap();
    assert_eq!(
        figures,
        ("q-3".to_owned(), 20 * GIB + reading, 10 * GIB, limit)
    );
    assert_eq!(found, (20_000, i128::from(reading)));
}

/// Asserts a refusal counts what jobs that named their memory report holding: on a host that books
/// 20 GiB, `named-1` named 2 GiB and holds 6 GiB, `named-2` named 1 GiB and holds 2 GiB, and `run-1`
/// of `compile`, 30 s old, reports nothing, with a reading of 12 GiB. The named jobs are their
/// reports for their lives (6 GiB and 2 GiB, each above its name, at 0 and an hour on), so the sum
/// is 12 GiB at offset 0 and a queued job of `compile` (10 GiB now) is refused there with 12 GiB
/// counted and 8 GiB of correction (4 GiB and 1 GiB above the two names, and the 3 GiB of the
/// reading beyond what the three are predicted to hold). Catches a named job charged what it named
/// while it holds more, which counted 4 GiB less, and a report faded away after 62 s.
#[test]
fn a_memory_curve_refusal_counts_what_the_jobs_that_named_their_memory_hold() {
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
    let held = charge(&engine, "a").unwrap();
    let term = |id: &str, ms: u64| held.job_at(&JobId::parse(id).unwrap(), ms).unwrap();
    assert_eq!(term("named-1", 3_600_000), 6 * GIB);
    assert_eq!(term("named-2", 3_600_000), 2 * GIB);
    let refused = memory_refusal_at(&mut engine, "a");
    let figures = ("c-1".to_owned(), 12 * GIB, 10 * GIB, 20 * GIB);
    assert_eq!(refused, Some((figures, (0, i128::from(8 * GIB)))));
}
