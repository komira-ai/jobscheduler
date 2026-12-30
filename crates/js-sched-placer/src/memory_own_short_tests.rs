//! Many compiles of one build action whose own kept runs are short, under `--placement-curves on`
//! (`docs/design/curve-sum.md`, section 3): the action's class's curve ends where its runs end, and
//! a compile that runs past that age is charged the action's flat figure for as long as it runs,
//! not its kind's long compiles, so it is tested and charged the same before it is placed as once
//! it runs.
//!
//! The shape is that of a target whose actions' own runs are short and small while its kind holds
//! long, large compiles: the action's own three runs held 2,048 MiB for 80 s, and its kind's six
//! long runs held 13,202 MiB for 1,408 s. The host books 218,052 MiB and runs nothing else.
//!
//! The runs are taught flat, the action's at 8 s a point and the kind's at 16 s.

use js_jobs::{JobId, JobRecord};

use super::super::Engine;
use super::tests::{
    charge, memory_of, memory_refusal_at, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::rig::Tables;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 << 30;

/// The host's name.
const HOST: &str = "build-1";

/// What the host books.
const ROOM: u64 = 218_052 * MIB;

/// What the action's own runs held, in MiB, for [`OWN_POINTS`] points of 8 s.
const OWN_MIB: u32 = 2_048;

/// The points of 8 s of the action's own runs: 80 s.
const OWN_POINTS: usize = 10;

/// Where the action's own runs end, in milliseconds.
const OWN_ENDS_MS: u64 = 80_000;

/// What the kind's long runs held, in MiB, for 88 points of 16 s.
const LONG_MIB: u32 = 13_202;

/// Where the kind's long runs end, in milliseconds: 88 points of 16 s.
const KIND_ENDS_MS: u64 = 1_408_000;

/// The `size-class` label of the action's target and kind.
const README: &str = "readme.mojo-compile.build";

/// The `size-class` label of the target whose compiles run long.
const LONG: &str = "long.mojo-compile.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The history key of the action every queued compile is a job of.
const ACTION: &str = "komira//src/readme:readme mojo_compile build/tests/readme/bin/readme";

/// How many of its compiles are queued at once.
const QUEUED: usize = 20;

/// Teaches the engine the run `id` of the action `key` of target class `class`, a point every
/// `every` seconds.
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

/// An engine over [`HOST`], its memory judged by curve, taught the kind's six long runs and then
/// the action's three short ones.
fn farm() -> (Engine, Tables) {
    let (mut engine, tables) = world((Curves::On, naming(&[HOST])), &[HOST], BIG);
    for n in 0..6 {
        let key = format!("komira//src/long:long mojo_compile build/t{n}");
        let run = (format!("long-{n}"), [LONG_MIB; 88]);
        teach_run(&mut engine, &tables, (&run.0, &key, LONG), (16, &run.1));
    }
    for n in 0..3 {
        let run = format!("readme-run-{n}");
        let points = [OWN_MIB; OWN_POINTS];
        teach_run(&mut engine, &tables, (&run, ACTION, README), (8, &points));
    }
    (engine, tables)
}

/// The queued compile `id` of [`ACTION`].
fn queued(tables: &Tables, id: &str) -> JobRecord {
    queued_spec(tables, id, spec_of_action(ACTION, (README, KIND)))
}

/// The ids of the queued compiles, in queue order.
fn ids() -> Vec<String> {
    (0..QUEUED).map(|n| format!("readme_{n:02}")).collect()
}

/// Asserts that the walk that offers the host twenty compiles of one action whose own runs held
/// 2,048 MiB for 80 s places all twenty, each charged those runs and then its flat 2,048 MiB, and
/// refuses none; and that the host's sum, with the twenty running 100 s old (on an engine that holds
/// them alone), is 20 x 2,048 MiB at its largest, within the 218,052 MiB the host books. Catches a
/// compile charged its kind's 13,202 MiB past its own class's runs, which refuses the seventeenth
/// of the twenty although the compiles hold 2,048 MiB each.
#[test]
fn a_host_takes_all_the_compiles_of_a_short_action_that_its_own_runs_say_fit() {
    let (mut engine, tables) = farm();
    let ids = ids();
    let queue: Vec<JobRecord> = ids.iter().map(|id| queued(&tables, id)).collect();
    let open = open_of(&[(HOST, Some(ROOM))]);
    let decided = walk(&mut engine, &queue, &open, &[], NOW_MS);
    let refused = memory_refusal_at(&mut engine, HOST);
    let (mut later, _) = farm();
    let mut booked = Vec::with_capacity(decided.len());
    for (job, _, placed) in &decided {
        let model = queue.iter().find(|queued| queued.id == *job).unwrap();
        let held = (Some(model), memory_of(*placed));
        let name = job.to_string();
        let on = running(&mut later, (HOST, &name), held, Some(100_000));
        booked.push((HOST, on));
    }
    walk(&mut later, &[], &open, &booked, NOW_MS);
    let held = charge(&later, HOST).unwrap();
    let own = u64::from(OWN_MIB) * MIB;
    assert_eq!(held.peak().total, QUEUED as u64 * own);
    let all: Vec<String> = ids.iter().map(|id| format!("{id}@{HOST}")).collect();
    assert_eq!(placed_on(&decided), all);
    assert_eq!(refused, None);
}

/// Asserts a compile of the action is charged its own class's runs to their end, 2,048 MiB to its
/// 80th second and 0 after, read by the walk that places it; one 60 s old, still within them, the
/// same for the 20 s left; and one 200 s old, past them, its flat 2,048 MiB for as long as it runs.
/// Catches a charge past the action's runs that is its kind's 13,202 MiB, and an outlived compile
/// charged nothing.
#[test]
fn a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them() {
    let (mut engine, tables) = farm();
    let compile = queued(&tables, "readme_00");
    let job = JobId::parse("readme_00").unwrap();
    let open = open_of(&[(HOST, Some(ROOM))]);
    let ages = [
        0,
        OWN_ENDS_MS - 1,
        OWN_ENDS_MS,
        KIND_ENDS_MS - 1,
        KIND_ENDS_MS,
    ];
    let own = u64::from(OWN_MIB) * MIB;
    let decided = walk(
        &mut engine,
        std::slice::from_ref(&compile),
        &open,
        &[],
        NOW_MS,
    );
    let held = charge(&engine, HOST).unwrap();
    let placed = ages.map(|age| held.job_at(&job, age).unwrap());
    assert_eq!(placed, [own, own, 0, 0, 0], "placed");
    let flat = memory_of(decided[0].2);
    for (age_ms, expected) in [
        (60_000, [None, Some(own), Some(0), Some(0), Some(0)]),
        (200_000, [None, None, None, Some(own), Some(own)]),
    ] {
        let booked = running(
            &mut engine,
            (HOST, "readme_00"),
            (Some(&compile), flat),
            Some(age_ms),
        );
        walk(&mut engine, &[], &open, &[(HOST, booked)], NOW_MS);
        let held = charge(&engine, HOST).unwrap();
        let left = ages.map(|age| age.checked_sub(age_ms));
        let now = left.map(|s| s.map(|s| held.job_at(&job, s).unwrap()));
        assert_eq!(now, expected, "{age_ms} ms old");
    }
}
