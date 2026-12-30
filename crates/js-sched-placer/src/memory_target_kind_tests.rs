//! A coverage compile of an action that has never finished a run, under `--placement-curves on`
//! (`docs/design/memory-host-charge.md`, section 3.4): neither its own class nor its target class
//! (its target's coverage compiles) has kept a run, and it is charged its target's compiles of its
//! kind (every action of its target that its kind's program ran) before its kind, which mixes every
//! target and whose last runs were the short ones.
//!
//! The rig is build host `host-8` as the job server's log recorded it, 01:50 to 02:20 UTC of
//! the night it thrashed. Every coverage compile of `run_sql_tests` that ended in the seven hours
//! before ended without success, so neither their own classes nor their target class kept a run.
//! The 64 compiles of the same target and kind that last ended before the burst, the target's
//! non-coverage compiles of the same test files ([`RUN_SQL_TESTS`]), held 9,460 to 11,840 MiB for
//! 539 to 1,130 s. The kind's curve, which charged the burst, read 3,602,208,085 bytes to its
//! 192nd second and nothing after ([`KIND_MIB`]): its last 64 runs were short compiles. At
//! 02:10:24 the host's sum stood at 29,201,911,411 bytes at its largest ([`OTHERS`]), of the
//! 228,653,490,176 it books ([`ROOM`]); in the next 16 s it took nine coverage compiles of
//! `run_sql_tests` and one of `sql_e2e_shell` ([`BURST`]), which its class's one run charged
//! 16,033 MiB to its 624th second. The burst's compiles then each held 15 to 21 GB for 8 to 12
//! minutes; the host's swap filled and the kernel killed seven of them.
//!
//! The runs are taught flat at the most each held, at 16 s a point: the log has no series.

use js_jobs::{JobId, JobRecord};

use super::super::Engine;
use super::tests::{charge, hear, naming, open_of, placed_on, running, walk, world};
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{
    memory_run_of, queued_spec, run_booking, spec_of_action, without_series_of,
};
use crate::sizes::{Curves, JobSizes, SizedFrom};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 << 30;

/// What `host-8` books (`memory_capacity_bytes` of its placement lines).
const ROOM: u64 = 228_653_490_176;

/// The largest total of `host-8`'s sum before the burst (`booked_max_before_bytes` of the
/// burst's first placement).
const OTHERS: u64 = 29_201_911_411;

/// The seconds of a point of the runs' memory series: a series holds at most 128 points, and the
/// longest run lasted 1,130 s.
const EVERY: u32 = 16;

/// The kind's short runs: 3,602,208,085 bytes (its curve's most at 02:10:37) rounded up to MiB,
/// for 12 points of 16 s (its curve's most at 02:10:24 was at its 192nd second).
const KIND_MIB: u32 = 3_436;

/// The points of a short run of the kind.
const KIND_POINTS: usize = 12;

/// The `size-class` label of `run_sql_tests`'s coverage compiles: their target, kind and `cov`.
const COV: &str = "run-sql-tests.mojo-compile.cov.build";

/// The `size-class` label of `run_sql_tests`'s test compiles: their target, kind and `tests`.
const TESTS: &str = "run-sql-tests.mojo-compile.tests.build";

/// The `size-class` label of the short compiles of the kind, of another target.
const SHORT: &str = "plan-harness.mojo-compile.cov.build";

/// The `size-class` label of `sql_e2e_shell`'s coverage compiles.
const E2E: &str = "sql-e2e-shell.mojo-compile.cov.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The program of every Mojo compile, as its history key names it.
const COMPILE: &str = "komira/tools/build/mojo/__mojo_compile__/mojo_compile";

/// The least and the most any of [`RUN_SQL_TESTS`] held, in MiB.
const LEAST_MIB: u64 = 9_460;
const MOST_MIB: u64 = 11_840;

/// The shortest and the longest of [`RUN_SQL_TESTS`], in seconds.
const SHORTEST_S: u64 = 539;
const LONGEST_S: u64 = 1_130;

/// What `sql_e2e_shell`'s coverage compile's own run held, in MiB (its curve's most,
/// 16,811,819,008 bytes), and its points of 16 s (that most was at its 616th second).
const E2E_MIB: u32 = 16_033;
const E2E_POINTS: usize = 39;

/// The 64 compiles of `run_sql_tests` of the kind that last ended before the burst, as the log
/// recorded them, oldest first: the test (`test_run_sql_` left out), the most it held in MiB and
/// its seconds from its placement to its end.
const RUN_SQL_TESTS: [(&str, u32, u32); 64] = [
    ("test_sql_e2e_run_sql_checks", 11_301, 979),
    ("group_keys", 9_467, 539),
    ("timers_off", 9_638, 544),
    ("expr_beside_agg", 9_581, 549),
    ("grouped_float_workers", 9_773, 549),
    ("cte", 9_695, 552),
    ("joins", 10_043, 559),
    ("no_from", 9_950, 562),
    ("subquery", 9_795, 562),
    ("q6", 10_894, 563),
    ("refusal_position", 9_961, 572),
    ("set_ops", 9_881, 576),
    ("copy_parquet", 10_415, 575),
    ("union_all", 10_495, 577),
    ("make_date", 9_460, 584),
    ("correlated", 10_097, 585),
    ("join_kinds", 9_946, 588),
    ("window", 10_043, 591),
    ("star_exclude", 9_985, 593),
    ("csv", 10_422, 600),
    ("copy_text", 10_012, 601),
    ("copy_partitioned", 9_658, 605),
    ("generate_series", 10_278, 611),
    ("float_sum_workers", 11_840, 611),
    ("multifile", 9_938, 615),
    ("iceberg", 9_878, 623),
    ("group_keys_mixed", 10_872, 624),
    ("topn", 9_747, 624),
    ("window_frames", 9_835, 626),
    ("copy_csv_options", 10_158, 637),
    ("url_refused", 10_323, 638),
    ("spill", 10_506, 638),
    ("date_shift", 10_832, 642),
    ("partition_topn", 10_851, 644),
    ("int_sum", 10_142, 660),
    ("distinct", 10_762, 660),
    ("test_sql_e2e_run_sql", 10_945, 717),
    ("gcs_azure", 10_642, 731),
    ("s3", 11_823, 743),
    ("multifile", 10_960, 1_048),
    ("correlated", 10_060, 1_040),
    ("timers_off", 10_695, 872),
    ("partition_topn", 10_451, 846),
    ("csv", 10_503, 883),
    ("window", 10_745, 880),
    ("set_ops", 10_160, 878),
    ("refusal_position", 10_041, 809),
    ("no_from", 10_216, 917),
    ("gcs_azure", 11_285, 1_130),
    ("window_frames", 10_005, 947),
    ("url_refused", 10_666, 918),
    ("iceberg", 10_220, 911),
    ("s3", 11_199, 1_056),
    ("star_exclude", 10_353, 989),
    ("distinct", 10_889, 998),
    ("q6", 9_637, 867),
    ("cte", 9_709, 904),
    ("group_keys", 10_527, 912),
    ("union_all", 10_821, 923),
    ("joins", 10_971, 915),
    ("copy_parquet", 10_643, 866),
    ("copy_text", 10_497, 925),
    ("grouped_float_workers", 10_688, 906),
    ("join_kinds", 10_651, 955),
];

/// The jobs `host-8` took from 02:10:24 to 02:10:40, in order: `run_sql_tests`'s coverage
/// compiles of these tests (`test_run_sql_` left out), and, fourth, `sql_e2e_shell`'s (`e2e`).
const BURST: [&str; 10] = [
    "window_frames",
    "gcs_azure",
    "timers_off",
    "e2e",
    "topn",
    "copy_partitioned",
    "expr_beside_agg",
    "csv",
    "window",
    "union_all",
];

/// The history key of `run_sql_tests`'s compile of `test` under `dir` (`cov` or `tests`).
fn run_sql_tests(dir: &str, test: &str) -> String {
    let test = if test.starts_with("test_") {
        test.to_owned()
    } else {
        format!("test_run_sql_{test}")
    };
    format!("komira//src/sql_shell:run_sql_tests {COMPILE} {dir}/tests/{test}/{test}")
}

/// The history key of `sql_e2e_shell`'s coverage compile.
fn e2e() -> String {
    let test = "test_sql_capability_shell_checks";
    format!("komira//src/sql_shell:sql_e2e_shell {COMPILE} cov/tests/{test}/{test}")
}

/// Teaches the engine the run `id` of the action `key` of target class `class`.
fn teach_run(
    engine: &mut Engine,
    tables: &Tables,
    (id, key, class): (&str, &str, &str),
    points: &[u32],
) {
    let spec = spec_of_action(key, (class, KIND));
    let job = memory_run_of(tables, (id, spec), (EVERY, points));
    assert!(engine.sizes().observe(&job, run_booking()), "{id}");
}

/// The points of [`EVERY`] seconds a run of `secs` seconds holding `mib` fills.
fn flat(mib: u32, secs: u32) -> Vec<u32> {
    vec![mib; secs.div_ceil(EVERY) as usize]
}

/// An engine over `host-8`, its memory judged by curve, taught the target's 64 compiles of the
/// kind, `sql_e2e_shell`'s coverage compile's run and then the kind's 64 short runs.
fn farm() -> (Engine, Tables) {
    let on = "host-8";
    let (mut engine, tables) = world((Curves::On, naming(&[on])), &[on], BIG);
    for (n, (test, most, secs)) in RUN_SQL_TESTS.into_iter().enumerate() {
        let run = (
            &*format!("tests-{n}"),
            &*run_sql_tests("tests", test),
            TESTS,
        );
        teach_run(&mut engine, &tables, run, &flat(most, secs));
    }
    let run = ("e2e-run", &*e2e(), E2E);
    teach_run(&mut engine, &tables, run, &[E2E_MIB; E2E_POINTS]);
    for n in 0..64 {
        let key = format!("komira//src/plan_harness:plan_harness {COMPILE} cov/tests/t{n}/t{n}");
        let run = (&*format!("plan-harness-{n}"), &*key, SHORT);
        teach_run(&mut engine, &tables, run, &[KIND_MIB; KIND_POINTS]);
    }
    (engine, tables)
}

/// The queued job `id` of the burst: `run_sql_tests`'s coverage compile of `id`, or, for `e2e`,
/// `sql_e2e_shell`'s.
fn queued(tables: &Tables, id: &str) -> JobRecord {
    let spec = if id == "e2e" {
        spec_of_action(&e2e(), (E2E, KIND))
    } else {
        spec_of_action(&run_sql_tests("cov", id), (COV, KIND))
    };
    queued_spec(tables, id, spec)
}

/// The charge of `job` on `host-8` at each of `ages_ms` after the last walk.
fn terms(engine: &Engine, job: &str, ages_ms: &[u64]) -> Vec<u64> {
    let held = charge(engine, "host-8").unwrap();
    let job = JobId::parse(job).unwrap();
    ages_ms
        .iter()
        .map(|age| held.job_at(&job, *age).unwrap())
        .collect()
}

/// Asserts a coverage compile of `run_sql_tests` whose action and target class have kept no run is
/// charged its target's compiles of its kind from age 0 to the end of the shortest of them, each
/// point at least the least any of them held and at most the most (the mean of those still
/// running), and nothing past the longest: at 0, at the kind's 180th second and past it, and at
/// the shortest's 538th second; and nothing 200 s past the longest. Catches the job charged its
/// kind's short runs, 3,436 MiB to its 192nd second and nothing after, while its target's compiles of the same test files held 9,460
/// to 11,840 MiB for nine minutes and more.
#[test]
fn a_new_coverage_compile_is_charged_its_targets_compiles_of_its_kind_before_its_kind() {
    let (mut engine, tables) = farm();
    let compile = queued(&tables, "window_frames");
    let open = open_of(&[("host-8", Some(ROOM))]);
    walk(&mut engine, &[compile], &open, &[], NOW_MS);
    let running = [0, 180_000, 200_000, SHORTEST_S * 1_000 - 1_000];
    for (age, term) in running
        .iter()
        .zip(terms(&engine, "window_frames", &running))
    {
        let within = (LEAST_MIB * MIB..=MOST_MIB * MIB).contains(&term);
        assert!(within, "{term} bytes at {age} ms");
    }
    let past = [(LONGEST_S + 200) * 1_000];
    assert_eq!(terms(&engine, "window_frames", &past), [0]);
}

/// Asserts the burst `host-8` took is charged by its target's compiles: the walk that offers it
/// the ten jobs beside its 29,201,911,411 bytes places all ten (the host books 228,653,490,176),
/// and then holds at its largest at least those bytes, nine times the least a compile of the
/// target held (9,460 MiB) and `sql_e2e_shell`'s 16,033 MiB: 135,289,491,059 bytes. Catches the
/// nine charged their kind's 3,436 MiB to their 192nd second, which left the host's sum at about
/// 45 GB, as its placement lines logged (`booked_max_after_bytes` 45,440,865,762 after the last),
/// and the host open to the compiles that followed.
///
/// The ten are all placed after the change too: charged what the target's compiles held, nine of
/// them and `sql_e2e_shell` fit the 199 GB the host had free. They held 15 to 21 GB each, more
/// than any run of their kin: none of the target's coverage compiles that ended in the seven hours
/// before had succeeded, so no run taught what a coverage compile of it holds.
#[test]
fn the_burst_host_8_took_is_charged_its_targets_compiles() {
    let (mut engine, tables) = farm();
    let others = running(
        &mut engine,
        ("host-8", "others"),
        (None, OTHERS),
        Some(600_000),
    );
    hear(&mut engine, "host-8", (1, OTHERS), NOW_MS - 1_000);
    let queue = BURST.map(|id| queued(&tables, id));
    let open = open_of(&[("host-8", Some(ROOM))]);
    let decided = walk(&mut engine, &queue, &open, &[("host-8", others)], NOW_MS);
    let all: Vec<String> = BURST.iter().map(|id| format!("{id}@host-8")).collect();
    assert_eq!(placed_on(&decided), all);
    let held = charge(&engine, "host-8").unwrap();
    let least = OTHERS + 9 * LEAST_MIB * MIB + u64::from(E2E_MIB) * MIB;
    assert_eq!(least, 135_289_491_059);
    let most = held.peak().total;
    assert!(most >= least, "{most} bytes at most");
    assert!(most <= ROOM, "{most} bytes at most");
}

/// Asserts a coverage compile whose own class holds a peak but no memory run (a run with no memory
/// series, whose peak is its group's `memory.peak`: 1 GiB here) is booked flat from its own class
/// and charged the most that class's runs measured, its own run's 1 GiB, at its start, at 200 s, at
/// its target's shortest compile's 538th second and 200 s past their longest: what its own run
/// measured, not its target's compiles' rows (9,460 to 11,840 MiB). Catches a class whose own run
/// measured its memory read by its kin's curve because it keeps no memory run: on a build farm,
/// coverage compiles whose own classes the profiles' bound had dropped were read by their target's
/// test compiles, one low figure for every file (`memory_own_dropped_tests.rs`).
#[test]
fn a_coverage_compile_with_a_peak_and_no_curve_of_its_own_is_charged_its_own_peak_for_its_life() {
    let (mut engine, tables) = farm();
    let spec = spec_of_action(&run_sql_tests("cov", "make_date"), (COV, KIND));
    let peaked = without_series_of(&tables, "own", spec);
    assert!(engine.sizes().observe(&peaked, run_booking()));
    let compile = queued(&tables, "make_date");
    assert!(JobSizes::target_key_of(&compile).is_some());
    let open = open_of(&[("host-8", Some(ROOM))]);
    walk(
        &mut engine,
        std::slice::from_ref(&compile),
        &open,
        &[],
        NOW_MS,
    );
    let from = engine.sizes().sized_from(&compile, js_sizing::Day(0));
    assert_eq!(from, Some(SizedFrom::Class));
    let own = JobSizes::key_of(&compile);
    let most = engine.sizes().class_max_memory_of(&own, js_sizing::Day(0));
    assert_eq!(most, Some(1_024 * MIB));
    let ages = [
        0,
        200_000,
        SHORTEST_S * 1_000 - 1_000,
        (LONGEST_S + 200) * 1_000,
    ];
    assert_eq!(terms(&engine, "make_date", &ages), [1_024 * MIB; 4]);
}
