//! A build action that has never run, whose sibling actions' only finished runs are the short
//! ones, under `--placement-curves on` (`docs/design/curve-sum.md`, section 3): its target class's
//! curve ends where those runs end, and past that age it is charged its kind's curve, before it is
//! placed as once it runs.
//!
//! The rig is build host `skylake-9` as the job server's log and the host's journal recorded it,
//! 15:24:06 to 15:27:21. The coverage compiles of one target, `sql_shell`, ran for the first time.
//! The first to finish were the smallest, so the target class had kept five runs: 56 to 99 s long,
//! 2,409 to 3,987 MiB at their most. In that time the host took ten more of the target's coverage
//! compiles, each of an action that had never run; all ten still ran 14 minutes after the last was
//! placed, and had held up to 18,869,325,824 bytes (17,995 MiB) each. The six longest of the kind's last 64 runs lasted
//! 600 s and more, 1,413 s at most, and peaked at 13,202 MiB on average. The host's other jobs were
//! counted at 117,890 MiB (the 249,100 MiB of the refusal at 15:27:21 less its correction of
//! 131,210 MiB, which is what its jobs held beyond their curves), of the 218,052 MiB it books.
//!
//! The runs are taught flat at the most each held, at 8 s a point: the log has no series.

use js_jobs::{JobId, JobRecord};

use super::super::Engine;
use super::tests::{
    charge, hear, memory_of, memory_refusal_at, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::rig::Tables;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 << 30;

/// What `skylake-9` books.
const ROOM: u64 = 218_052 * MIB;

/// What its other jobs were counted at.
const OTHERS: u64 = 117_890 * MIB;

/// What the kind's long runs held, in MiB.
const LONG_MIB: u32 = 13_202;

/// The seconds of a point of the runs' memory series.
const EVERY: u32 = 8;

/// The `size-class` label of `sql_shell`'s coverage compiles: its target and kind and `cov`.
const SQL_SHELL: &str = "sql-shell.mojo-compile.cov.build";

/// The `size-class` label of the coverage compiles of the target whose runs are long.
const SDK_EXEC: &str = "sdk-exec.mojo-compile.cov.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The target's five finished runs: the test, its points of [`EVERY`] seconds and the most it held,
/// in MiB.
const FINISHED: [(&str, usize, u32); 5] = [
    ("test_input", 7, 2_409),
    ("test_script", 8, 2_435),
    ("test_library", 11, 3_547),
    ("test_interrupt", 12, 3_683),
    ("test_output", 13, 3_987),
];

/// The compiles `skylake-9` took from 15:24:06 to 15:26:51, in order.
const TAKEN: [&str; 10] = [
    "refusal_position",
    "grouped_float_workers",
    "union_all",
    "expr_beside_agg",
    "window_frames",
    "group_keys",
    "s3",
    "url_refused",
    "timers_off",
    "cli",
];

/// The first age no finished run of the target reached, in points of the kind's 16 s: the longest
/// ended at 104 s, so it is in the point from 96 s to 112 s, which holds the kind's figure too.
const PAST_TARGET_MS: u64 = 112_000;

/// The offset the kind's long runs ended at: 88 points of 16 s.
const KIND_ENDS_MS: u64 = 1_408_000;

/// Teaches the engine the run `id` of the action `key` of target class `class`.
fn teach_run(
    engine: &mut Engine,
    tables: &Tables,
    (id, key, class): (&str, &str, &str),
    (every, points): (u32, &[u32]),
) {
    let spec = spec_of_action(key, (class, KIND));
    let job = memory_run_of(tables, (id, spec), (every, points));
    assert!(engine.sizes().observe(&job, run_booking()), "{id}");
}

/// The history key of `sql_shell`'s coverage compile of `test`.
fn sql_shell(test: &str) -> String {
    format!("komira//src/sql_shell:sql_shell mojo_compile cov/tests/{test}/{test}")
}

/// An engine over `skylake-9`, its memory judged by curve, taught the kind's six long runs and
/// then the target's five.
fn farm() -> (Engine, Tables) {
    let on = "skylake-9";
    let (mut engine, tables) = world((Curves::On, naming(&[on])), &[on], BIG);
    for n in 0..6 {
        let key = format!("komira//src/sdk_exec:sdk_exec mojo_compile cov/tests/t{n}/t{n}");
        let run = (format!("long-{n}"), [LONG_MIB; 88]);
        teach_run(&mut engine, &tables, (&run.0, &key, SDK_EXEC), (16, &run.1));
    }
    for (test, points, most) in FINISHED {
        let points = vec![most; points];
        let run = (test, &*sql_shell(test), SQL_SHELL);
        teach_run(&mut engine, &tables, run, (EVERY, &points));
    }
    (engine, tables)
}

/// The queued coverage compile `test` of `sql_shell`, whose action has never run.
fn queued(tables: &Tables, test: &str) -> JobRecord {
    let spec = spec_of_action(&sql_shell(test), (SQL_SHELL, KIND));
    queued_spec(tables, test, spec)
}

/// Asserts the walk that offers `skylake-9` the ten compiles it took places the seven that fit it
/// by what their kind's long runs held (7 x 13,202 MiB beside the 117,890 MiB of the host's other
/// jobs is 210,304 MiB of 218,052) and refuses the eighth as `memory-curve` 96 s ahead, in the
/// point from 96 s to 112 s, where the target's runs end (104 s) and the kind's curve takes up:
/// the kind's memory at a point is the largest mean over the runs that go on past it, which at
/// every point is its six long runs alone (13,202 MiB; the target's five short runs are in the
/// kind too, but only lower a mean that takes them in), so the point holds 13,202 MiB all through.
/// The host is then held for it, and the last two wait. Catches a job of a new action counted 0
/// from the 104th second on, where its target's short runs end, which placed all ten: the host's
/// jobs then held 131,210 MiB more than their curves said, and its swap filled.
#[test]
fn a_host_stops_taking_new_actions_whose_kind_outlasts_their_targets_short_runs() {
    let (mut engine, tables) = farm();
    let others = running(
        &mut engine,
        ("skylake-9", "others"),
        (None, OTHERS),
        Some(600_000),
    );
    hear(&mut engine, "skylake-9", (1, OTHERS), NOW_MS - 1_000);
    let queue = TAKEN.map(|test| queued(&tables, test));
    let open = open_of(&[("skylake-9", Some(ROOM))]);
    let decided = walk(&mut engine, &queue, &open, &[("skylake-9", others)], NOW_MS);
    let first: Vec<String> = TAKEN[..7]
        .iter()
        .map(|test| format!("{test}@skylake-9"))
        .collect();
    assert_eq!(placed_on(&decided), first);
    let long = u64::from(LONG_MIB) * MIB;
    let figures = (TAKEN[7].to_owned(), OTHERS + 7 * long, long, ROOM);
    let refused = memory_refusal_at(&mut engine, "skylake-9");
    assert_eq!(refused, Some((figures, (96_000, 0))));
}

/// Asserts a compile of a new action is charged the same at an age before it is placed, just
/// started and once it has passed the target's runs: its kind's 13,202 MiB from the 112th second,
/// past its target's runs, to the end of its kind's, and nothing after, read by the walk that
/// places it, by one 60 s later and by one 200 s later. Catches a charge that rises as the job ages with no new
/// placement or reading: 0 at the walk that places it, 13,202 MiB at the one 200 s on.
#[test]
fn a_new_action_is_charged_at_an_age_what_it_is_charged_once_it_is_that_old() {
    let (mut engine, tables) = farm();
    let compile = queued(&tables, "union_all");
    let job = JobId::parse("union_all").unwrap();
    let open = open_of(&[("skylake-9", Some(ROOM))]);
    let ages = [PAST_TARGET_MS, 300_000, KIND_ENDS_MS - 1, KIND_ENDS_MS];
    let long = u64::from(LONG_MIB) * MIB;
    let decided = walk(
        &mut engine,
        std::slice::from_ref(&compile),
        &open,
        &[],
        NOW_MS,
    );
    let held = charge(&engine, "skylake-9").unwrap();
    let placed = ages.map(|age| held.job_at(&job, age).unwrap());
    assert_eq!(placed, [long, long, long, 0], "placed");
    let flat = memory_of(decided[0].2);
    for age_ms in [60_000, 200_000] {
        let on = ("skylake-9", "union_all");
        let booked = running(&mut engine, on, (Some(&compile), flat), Some(age_ms));
        walk(&mut engine, &[], &open, &[("skylake-9", booked)], NOW_MS);
        let held = charge(&engine, "skylake-9").unwrap();
        let left = ages.map(|age| age.checked_sub(age_ms));
        let now = left.map(|s| s.map(|s| held.job_at(&job, s).unwrap()));
        let passed = (age_ms <= PAST_TARGET_MS).then_some(long);
        assert_eq!(
            now,
            [passed, Some(long), Some(long), Some(0)],
            "{age_ms} ms old"
        );
    }
}

/// Asserts a compile whose own action has kept a run is charged that run to its end and nothing
/// after it, its target's and kind's runs not following it: its own run held 2,048 MiB for 80 s, so
/// it is charged 2,048 MiB to its 80th second and 0 from there, also at its 300th second, where
/// only the kind's long runs reach. Catches a job of an action with a run of its own charged its
/// kin's long compiles past that run.
#[test]
fn an_action_with_a_run_of_its_own_is_charged_nothing_past_that_run() {
    let (mut engine, tables) = farm();
    let run = ("own", &*sql_shell("union_all"), SQL_SHELL);
    teach_run(&mut engine, &tables, run, (EVERY, &[2_048; 10]));
    let compile = queued(&tables, "union_all");
    let open = open_of(&[("skylake-9", Some(ROOM))]);
    walk(&mut engine, &[compile], &open, &[], NOW_MS);
    let held = charge(&engine, "skylake-9").unwrap();
    let job = JobId::parse("union_all").unwrap();
    let at = [0, 79_999, 300_000, KIND_ENDS_MS];
    let terms = at.map(|ms| held.job_at(&job, ms).unwrap());
    assert_eq!(terms, [2_048 * MIB, 2_048 * MIB, 0, 0]);
    assert_eq!(held.job_at(&job, 80_000), Some(0));
}
