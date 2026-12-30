//! Coverage compiles whose own classes ended one run each, cancelled, under `--placement-curves on`
//! (`docs/design/sizing.md`, "A run cancelled or lost"): the farm's evening of the placement
//! replay, when a build host took five coverage compiles of `run_sql_tests` and `sdk_exec` whose
//! own class's one ended run had been cancelled at a peak of 23,437 to 24,034 MiB. A cancelled
//! run was no sample, so each was charged as a new action, by its target's compiles of its kind,
//! about 7 GiB, and the host took all five and stood above its memory and its swap.
//!
//! The rig: the target's 64 test compiles of the kind held 7,168 MiB for 600 s (its target kind
//! class's curve), each coverage compile's own class ended one run cancelled at its peak, and the
//! host books [`ROOM`] with [`OTHERS`] held by its other jobs.

use js_jobs::{JobId, JobRecord};

use super::super::Engine;
use super::tests::{charge, hear, naming, open_of, placed_on, running, walk, world};
use crate::engine::rig::Tables;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{
    cancelled_of, memory_run_of, queued_spec, run_booking, spec_of_action,
};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 << 30;

/// What the host books.
const ROOM: u64 = 120 << 30;

/// What the host's other jobs hold, at most, before the compiles.
const OTHERS: u64 = 40 << 30;

/// The program of every Mojo compile, as its history key names it.
const COMPILE: &str = "komira/tools/build/mojo/__mojo_compile__/mojo_compile";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The five compiles, in the order the host took them: the target, its `size-class` label, the
/// test, and what its own class's one run held when it was cancelled, in MiB.
const BURST: [(&str, &str, &str, u64); 5] = [
    (
        "komira//src/sql_shell:run_sql_tests",
        "run-sql-tests.mojo-compile.cov.build",
        "window",
        24_034,
    ),
    (
        "komira//src/sql_shell:run_sql_tests",
        "run-sql-tests.mojo-compile.cov.build",
        "joins",
        23_437,
    ),
    (
        "komira//src/sdk:sdk_exec",
        "sdk-exec.mojo-compile.cov.build",
        "exec_basic",
        23_910,
    ),
    (
        "komira//src/sql_shell:run_sql_tests",
        "run-sql-tests.mojo-compile.cov.build",
        "spill",
        23_602,
    ),
    (
        "komira//src/sdk:sdk_exec",
        "sdk-exec.mojo-compile.cov.build",
        "exec_udf",
        23_795,
    ),
];

/// What the target's test compiles held, in MiB, and their points of 8 s (600 s).
const KIN_MIB: u32 = 7_168;
const KIN_POINTS: usize = 75;

/// The history key of the coverage compile (`cov`) or test compile (`tests`) of `test` of `target`.
fn action(target: &str, dir: &str, test: &str) -> String {
    format!("{target} {COMPILE} {dir}/tests/{test}/{test}")
}

/// An engine over `host-1`, its memory judged by curve, taught each target's 64 test compiles and
/// each compile of [`BURST`]'s cancelled run.
fn farm() -> (Engine, Tables) {
    let (mut engine, tables) = world((Curves::On, naming(&["host-1"])), &["host-1"], BIG);
    let targets = [
        ("komira//src/sql_shell:run_sql_tests", "run-sql-tests"),
        ("komira//src/sdk:sdk_exec", "sdk-exec"),
    ];
    for (target, name) in targets {
        let class = format!("{name}.mojo-compile.tests.build");
        for n in 0..64 {
            let spec = spec_of_action(&action(target, "tests", &format!("t{n}")), (&class, KIND));
            let id = format!("tests-{name}-{n}");
            let job = memory_run_of(&tables, (&id, spec), (8, &[KIN_MIB; KIN_POINTS]));
            assert!(engine.sizes().observe(&job, run_booking()), "{id}");
        }
    }
    for (target, class, test, mib) in BURST {
        let spec = spec_of_action(&action(target, "cov", test), (class, KIND));
        let id = format!("cancelled-{test}");
        let job = cancelled_of(&tables, (&id, spec), (mib * MIB, None, 400));
        assert!(!engine.sizes().observe(&job, run_booking()), "{id}");
    }
    (engine, tables)
}

/// The queued coverage compile of the burst's `test`.
fn queued(tables: &Tables, test: &str) -> JobRecord {
    let (target, class, _, _) = BURST.into_iter().find(|(_, _, t, _)| *t == test).unwrap();
    queued_spec(
        tables,
        test,
        spec_of_action(&action(target, "cov", test), (class, KIND)),
    )
}

/// The charge of `job` on `host-1` at each of `ages_ms` after the last walk.
fn terms(engine: &Engine, job: &str, ages_ms: &[u64]) -> Vec<u64> {
    let held = charge(engine, "host-1").unwrap();
    let job = JobId::parse(job).unwrap();
    ages_ms
        .iter()
        .map(|age| held.job_at(&job, *age).unwrap())
        .collect()
}

/// Asserts a coverage compile whose own class's one ended run was cancelled at 24,034 MiB is
/// charged exactly that, flat, at 0 s, 300 s, at its kin's 600th second and past it, and 3 h on;
/// its flat booking still comes from its kind (a cancel is no sample). Catches the compile charged
/// its target's test compiles, 7,168 MiB to their 600th second and nothing after, while its own
/// class's run held over three times that before it was cancelled.
#[test]
fn a_compile_whose_class_ended_one_run_cancelled_is_charged_the_peak_it_held() {
    let (mut engine, tables) = farm();
    let compile = queued(&tables, "window");
    let open = open_of(&[("host-1", Some(ROOM))]);
    walk(
        &mut engine,
        std::slice::from_ref(&compile),
        &open,
        &[],
        NOW_MS,
    );
    let ages = [0, 300_000, 600_000, 900_000, 3 * 3_600_000];
    assert_eq!(terms(&engine, "window", &ages), [24_034 * MIB; 5]);
}

/// Asserts the host, offered the five compiles beside the 40 GiB its other jobs hold, takes only
/// those its 120 GiB books at what their own runs held: three (40 GiB and 71,381 MiB), each
/// charged its own peak, and its sum at its largest stays within what it books. Catches the five
/// placed at their kin's 7,168 MiB, which the host's sum holds at 75 GiB, and the host then standing
/// at 156 GiB once they hold what their cancelled runs held.
#[test]
fn the_host_takes_only_the_compiles_their_cancelled_runs_say_it_holds() {
    let (mut engine, tables) = farm();
    let others = running(
        &mut engine,
        ("host-1", "others"),
        (None, OTHERS),
        Some(600_000),
    );
    hear(&mut engine, "host-1", (1, OTHERS), NOW_MS - 1_000);
    let queue = BURST.map(|(_, _, test, _)| queued(&tables, test));
    let open = open_of(&[("host-1", Some(ROOM))]);
    let decided = walk(&mut engine, &queue, &open, &[("host-1", others)], NOW_MS);
    assert_eq!(
        placed_on(&decided),
        ["window@host-1", "joins@host-1", "exec_basic@host-1"]
    );
    for (_, _, test, mib) in &BURST[..3] {
        assert_eq!(
            terms(&engine, test, &[0, 600_000]),
            [mib * MIB; 2],
            "{test}"
        );
    }
    let most = charge(&engine, "host-1").unwrap().peak().total;
    assert_eq!(most, OTHERS + (24_034 + 23_437 + 23_910) * MIB);
    assert!(most <= ROOM, "{most} bytes at most");
}
