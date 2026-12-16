//! A job of an action key with no history of its own, under `--placement-curves on`
//! (`docs/design/memory-host-charge.md`, section 3.4): a build farm names each action's history by
//! its target, its kind and its output path, so the first runs of every action are of a key that
//! has kept no run. Such a job is charged by the history nearest to it that has runs: its target
//! class, the class its `size-class` label names (its target and kind), whose runs are its
//! sibling actions'. The kind its `size-fallback` label names mixes every target's compiles, and
//! its mean is a small compile's.
//!
//! The rig is the farm's case: a host that books 219,119 MiB and whose reading shows 16,445 MiB
//! beyond its jobs; Mojo compiles of one target, `sdk_exec`, whose coverage test compiles hold
//! 2,048 MiB for their first 64 s and 15,360 MiB from then to their end at 600 s; and the kind's
//! last 32 runs, four of those and 28 library compiles of another target, `json`, of 1,536 MiB for
//! 64 s, so the kind's mean is 3,264 MiB. Every key of the tests' queued and running jobs is a
//! coverage test compile of `sdk_exec` that has never run.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobRecord};
use js_sizing::MEMORY_SLOTS;

use super::super::Engine;
use super::tests::{charge, hear, naming, open_of, placed_on, running, walk, world};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books: its schedulable memory, as the farm's hosts booked it.
const ROOM: u64 = 219_119 * MIB;

/// What `a`'s reading shows beyond what its jobs hold, as the farm's refusal line read it.
const RESIDUAL_MIB: u64 = 16_445;

/// The seconds of a point of the runs' memory series.
const EVERY: u32 = 8;

/// What a coverage test compile of `sdk_exec` holds from its 64th second to its end, in MiB.
const FULL_MIB: u64 = 15_360;

/// The `size-class` label of `sdk_exec`'s compiles: its target and kind.
const SDK_EXEC: &str = "sdk-exec.mojo-compile.build";

/// The `size-class` label of `json`'s compiles.
const JSON: &str = "json.mojo-compile.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The history key of `sdk_exec`'s coverage test compile of `test`.
fn test_compile(test: &str) -> String {
    format!("komira//src/sdk_exec:sdk_exec mojo_compile cov/tests/{test}/{test}")
}

/// A coverage test compile of `sdk_exec`: 2,048 MiB for 64 s, then [`FULL_MIB`] to 600 s.
fn full() -> Vec<u32> {
    [vec![2_048; 8], vec![15_360; 67]].concat()
}

/// A library compile of `json`: 1,536 MiB for 64 s.
fn small() -> Vec<u32> {
    vec![1_536; 8]
}

/// Teaches the engine's history four coverage test compiles of `sdk_exec`, each of its own
/// key, then 28 library compiles of `json`, each of its own key: the kind's last 32 runs.
fn teach(engine: &mut Engine, tables: &Tables) {
    let siblings = ["test_run_sql_cte", "test_run_sql_window", "test_run_sql_q5"];
    let siblings = siblings.iter().chain(&["test_run_sql_partition_topn"]);
    for (n, test) in siblings.enumerate() {
        let spec = spec_of_action(&test_compile(test), (SDK_EXEC, KIND));
        let job = memory_run_of(tables, (&format!("sdk-{n}"), spec), (EVERY, &full()));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
    for n in 0..28 {
        let key = format!("komira//src/json:json mojo_compile lib{n}/json.mojoc");
        let spec = spec_of_action(&key, (JSON, KIND));
        let job = memory_run_of(tables, (&format!("json-{n}"), spec), (EVERY, &small()));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
}

/// An engine over host `a`, its memory judged by curve, taught [`teach`]'s runs.
fn farm() -> (Engine, Tables) {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    teach(&mut engine, &tables);
    (engine, tables)
}

/// The queued coverage test compile `id` of `sdk_exec`'s `test`, whose key has never run.
fn queued(tables: &Tables, id: &str, test: &str) -> JobRecord {
    queued_spec(
        tables,
        id,
        spec_of_action(&test_compile(test), (SDK_EXEC, KIND)),
    )
}

/// Asserts the rig: thirteen of `sdk_exec`'s coverage test compiles with the residual hold
/// 216,125 MiB at their fullest, within the 219,119 MiB `a` books, and twenty hold 323,645 MiB,
/// past it by more than a 64 GiB swap file. Catches a rig whose numbers are not the ones the tests
/// here reason from.
#[test]
fn twenty_test_compiles_hold_more_than_the_host_books_and_its_swap() {
    let fullest = |count: u64| count * FULL_MIB + RESIDUAL_MIB;
    assert_eq!(fullest(13), 216_125);
    assert!(fullest(13) * MIB <= ROOM);
    assert_eq!(fullest(20), 323_645);
    assert!(fullest(20) * MIB > ROOM + 64 * GIB);
}

/// Asserts a running compile of a key that has never run, 310 s old and holding 15,888 MiB (the
/// farm's `test_run_sql_q6`), is charged what its sibling actions held at its age and after: its
/// report, 15,888 MiB, now, as every sibling run still runs at its age; and nothing at the last
/// slot, past their end. Catches the kind's mean of 3,264 MiB charged at every slot, which the
/// farm logged as `charge=3112MiB held=15888MiB by=flat`.
#[test]
fn a_compile_of_a_new_key_is_charged_what_its_sibling_actions_held() {
    let (mut engine, tables) = farm();
    let model = queued(&tables, "q6-model", "test_run_sql_q6");
    let held = (Some(&model), 4 * GIB);
    let booked = running(&mut engine, ("a", "q6-on-a"), held, Some(310_000));
    let report = 15_888 * MIB;
    hear(
        &mut engine,
        "a",
        (1, report + RESIDUAL_MIB * MIB),
        NOW_MS - 1_000,
    );
    let reports = BTreeMap::from([("q6-on-a".to_owned(), report)]);
    engine.jobs_memory_heard(&host("a"), &reports, at(NOW_MS - 1_000));
    let open = open_of(&[("a", Some(ROOM))]);
    walk(&mut engine, &[], &open, &[("a", booked)], NOW_MS);
    let jobs = charge(&engine, "a").unwrap().jobs;
    assert_eq!(jobs[0], report);
    assert_eq!(jobs[MEMORY_SLOTS - 1], 0);
}

/// Asserts a host is not filled by compiles of keys that have never run: twenty of `sdk_exec`'s
/// coverage test compiles, each of its own new key, queued for an empty host that shows only its
/// residual, and the walk places thirteen, which hold 216,125 MiB at their fullest with the
/// residual. Catches each tested and charged at the kind's mean, 3,264 MiB, which places all
/// twenty: they grow to 323,645 MiB, past the host and its swap.
#[test]
fn compiles_of_new_keys_do_not_fill_the_host_past_its_room() {
    let (mut engine, tables) = farm();
    hear(&mut engine, "a", (1, RESIDUAL_MIB * MIB), NOW_MS - 1_000);
    let queued: Vec<JobRecord> = (0..20)
        .map(|n| {
            queued(
                &tables,
                &format!("cov-{n:02}"),
                &format!("test_run_sql_t{n:02}"),
            )
        })
        .collect();
    let open = open_of(&[("a", Some(ROOM))]);
    let no_jobs: [(&str, Booked); 0] = [];
    let decided = walk(&mut engine, &queued, &open, &no_jobs, NOW_MS);
    let placed = placed_on(&decided);
    let first: Vec<String> = (0..13).map(|n| format!("cov-{n:02}@a")).collect();
    assert_eq!(placed, first);
}

/// Asserts a job the walk places and charges by its target class's rows is labelled `by=curve` in
/// a later `memory-curve` refusal of the walk, as a running job charged by them is: of fourteen
/// coverage test compiles of new keys queued for an empty host, thirteen are placed and the
/// fourteenth refused, and the refusal's five jobs charged the most, `cov-00` to `cov-04`, each
/// placed by the walk (`age=-`), are `by=curve`. Catches a placed job labelled by its own class
/// alone, which named the target's rows `by=flat`.
#[test]
fn a_job_placed_by_its_target_s_rows_is_labelled_by_curve() {
    let (mut engine, tables) = farm();
    hear(&mut engine, "a", (1, RESIDUAL_MIB * MIB), NOW_MS - 1_000);
    let queued: Vec<JobRecord> = (0..14)
        .map(|n| {
            queued(
                &tables,
                &format!("cov-{n:02}"),
                &format!("test_run_sql_t{n:02}"),
            )
        })
        .collect();
    let open = open_of(&[("a", Some(ROOM))]);
    let no_jobs: [(&str, Booked); 0] = [];
    let decided = walk(&mut engine, &queued, &open, &no_jobs, NOW_MS);
    assert_eq!(placed_on(&decided).len(), 13);
    let refused = engine.take_refused();
    let text = refused.memory_terms(&host("a")).unwrap().to_string();
    let top = text.split("top=[").nth(1).unwrap();
    let top = top.split("] classes=").next().unwrap();
    let jobs: Vec<&str> = top.split("; ").collect();
    assert_eq!(jobs.len(), 5, "{text}");
    for (n, job) in jobs.iter().enumerate() {
        assert!(job.starts_with(&format!("cov-{n:02} ")), "{text}");
        assert!(job.contains(" age=- "), "{text}");
        assert!(job.ends_with(" held=- by=curve"), "{text}");
    }
}

/// What a compile of `spec`'s key, 310 s old and reporting nothing, alone on `a`, is charged at
/// each slot ahead by the walk at [`NOW_MS`].
fn charged_alone(engine: &mut Engine, tables: &Tables, spec: js_jobs::JobSpec) -> Vec<u64> {
    let model = queued_spec(tables, "alone-model", spec);
    let booked = running(
        engine,
        ("a", "alone-on-a"),
        (Some(&model), 4 * GIB),
        Some(310_000),
    );
    hear(engine, "a", (1, RESIDUAL_MIB * MIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(ROOM))]);
    walk(engine, &[], &open, &[("a", booked)], NOW_MS);
    charge(engine, "a").unwrap().jobs
}

/// Asserts a key with a kept run of its own is charged its own row, not its target class's: a
/// coverage test compile of `sdk_exec` whose own run held 4,096 MiB for 400 s is charged 4,096 MiB
/// at 310 s, where its sibling actions held 15,360 MiB. Catches the target class read ahead of the
/// job's own class.
#[test]
fn a_key_with_a_run_of_its_own_is_charged_its_own_row() {
    let (mut engine, tables) = farm();
    let spec = spec_of_action(&test_compile("test_run_sql_q6"), (SDK_EXEC, KIND));
    let own = memory_run_of(&tables, ("q6-once", spec.clone()), (EVERY, &[4_096; 50]));
    assert!(engine.sizes().observe(&own, run_booking()));
    let jobs = charged_alone(&mut engine, &tables, spec);
    assert_eq!(jobs[0], 4_096 * MIB);
}

/// Asserts a key whose target class has kept no run either is charged its flat figure at every
/// slot, its kind's mean of 3,264 MiB: a compile of a target that has never run. Catches a target
/// class with no run taken as a curve of nothing, and the kind's figure lost on the way.
#[test]
fn a_key_of_a_target_that_never_ran_is_charged_its_kind_s_mean() {
    let (mut engine, tables) = farm();
    let key = "komira//src/fresh:fresh mojo_compile cov/tests/t/t";
    let spec = spec_of_action(key, ("fresh.mojo-compile.build", KIND));
    let jobs = charged_alone(&mut engine, &tables, spec);
    assert_eq!(jobs, vec![3_264 * MIB; MEMORY_SLOTS]);
}
