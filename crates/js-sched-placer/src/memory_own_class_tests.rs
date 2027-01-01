//! A job whose own class has kept memory runs is charged by that class's curve alone, under
//! `--placement-curves on`: its term ends where its class's runs end, and a job that has outlived
//! every one of them is charged its class's flat figure for as long as it runs. Neither is read by
//! the curve of its target class, whose long part is the target's largest compiles.
//!
//! The shape is that of one large target on the build farm whose actions peak at 6 MB to 38 GB,
//! most at 2 to 3 GB, while its biggest compile peaks at 48 GB late in its run: every action was
//! booked at that 48 GB peak at 80 minutes and the placer refused nearly everything. Here the
//! target's `big` action ran three times at 48 GiB for 80 minutes (75 points of 64 s) and its
//! `small` action three times at 2 GiB for 5 minutes (75 points of 4 s).

use js_jobs::{JobId, JobRecord};

use super::tests::{charge, naming, open_of, placed_on, running, walk, world};
use crate::engine::{Engine, rig::Tables};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// The host's name.
const HOST: &str = "build-1";

/// What the host books: room for thirty-one of the small action's jobs and not for one of the
/// big action's.
const ROOM: u64 = 70 * GIB;

/// The `size-class` label of the target both actions belong to.
const TARGET: &str = "sdk.mojo-compile.build";

/// The `size-fallback` label of every compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The action whose runs are the target's largest compiles.
const BIG_ACTION: &str = "komira//src/sdk:sdk mojo_compile build/tests/sdk/big";

/// The action of the target whose runs are short and small.
const SMALL_ACTION: &str = "komira//src/sdk:sdk mojo_compile build/tests/sdk/small";

/// An action of the target that has kept no run.
const NEW_ACTION: &str = "komira//src/sdk:sdk mojo_compile build/tests/sdk/new";

/// Where the small action's runs end: 75 points of 4 s.
const SMALL_ENDS_MS: u64 = 300_000;

/// Where the big action's runs end: 75 points of 64 s.
const BIG_ENDS_MS: u64 = 4_800_000;

/// An engine over [`HOST`], taught the big action's three runs and the small action's three.
fn farm() -> (Engine, Tables) {
    let (mut engine, tables) = world((Curves::On, naming(&[HOST])), &[HOST], BIG);
    let big = [48 * 1024; 75];
    let small = [2 * 1024; 75];
    for (action, (every, points)) in [
        (BIG_ACTION, (64, &big[..])),
        (SMALL_ACTION, (4, &small[..])),
    ] {
        for n in 0..3 {
            let id = format!("run-{n}-{}", action.len());
            let run = memory_run_of(&tables, (&id, spec_of(action)), (every, points));
            assert!(engine.sizes().observe(&run, run_booking()), "{id}");
        }
    }
    (engine, tables)
}

/// The spec of a job of `action`.
fn spec_of(action: &str) -> js_jobs::JobSpec {
    spec_of_action(action, (TARGET, KIND))
}

/// The queued job `id` of `action`.
fn queued(tables: &Tables, (id, action): (&str, &str)) -> JobRecord {
    queued_spec(tables, id, spec_of(action))
}

/// What the job `id`, placed by a walk that offers it alone, is charged `at_ms` after its start.
fn charged_new(action: &str, at_ms: &[u64]) -> Vec<u64> {
    let (mut engine, tables) = farm();
    let job = queued(&tables, ("job_00", action));
    let open = open_of(&[(HOST, Some(ROOM))]);
    let decided = walk(&mut engine, std::slice::from_ref(&job), &open, &[], NOW_MS);
    assert_eq!(placed_on(&decided), [format!("job_00@{HOST}")]);
    let held = charge(&engine, HOST).unwrap();
    let id = JobId::parse("job_00").unwrap();
    at_ms
        .iter()
        .map(|at| held.job_at(&id, *at).unwrap())
        .collect()
}

/// Asserts a job of the small action, whose runs all end by 5 minutes at 2 GiB under a target whose
/// big action holds 48 GiB for 80 minutes, is charged 2 GiB to the end of its class's runs and
/// nothing after it, at the walk that places it. Catches the job read past its class's runs by its
/// target's curve, which charges it 48 GiB from the 5th minute to the 80th.
#[test]
fn a_job_of_a_short_action_is_charged_nothing_past_its_actions_runs() {
    let at = [
        0,
        SMALL_ENDS_MS - 1,
        SMALL_ENDS_MS,
        3_600_000,
        BIG_ENDS_MS - 1,
    ];
    let held = charged_new(SMALL_ACTION, &at);
    assert_eq!(held, [2 * GIB, 2 * GIB, 0, 0, 0]);
}

/// Asserts a job of the small action 6 minutes old, past all its class's runs, is charged its
/// class's flat 2 GiB for as long as it runs (at its start, 1 minute and 79 minutes on), and not
/// its target's 48 GiB. Catches the overdue job read by its target's curve at its age.
#[test]
fn a_job_past_all_its_actions_runs_is_charged_its_actions_flat_figure() {
    let (mut engine, tables) = farm();
    let job = queued(&tables, ("job_00", SMALL_ACTION));
    let open = open_of(&[(HOST, Some(ROOM))]);
    let booked = running(
        &mut engine,
        (HOST, "job_00"),
        (Some(&job), 2 * GIB),
        Some(360_000),
    );
    walk(&mut engine, &[], &open, &[(HOST, booked)], NOW_MS);
    let held = charge(&engine, HOST).unwrap();
    let id = JobId::parse("job_00").unwrap();
    let at = [0, 60_000, 79 * 60_000];
    let charged: Vec<u64> = at.iter().map(|at| held.job_at(&id, *at).unwrap()).collect();
    assert_eq!(charged, [2 * GIB; 3]);
}

/// Asserts a host running thirty jobs of the small action, started 20 s apart (the older half past
/// its class's runs), admits a thirty-first: the sum is 60 GiB now and 62 GiB with the new job, of
/// the 70 GiB the host books. Catches every one of them charged the target's 48 GiB at some
/// offset, which refuses the thirty-first as `memory-curve`.
#[test]
fn a_host_of_thirty_short_jobs_started_apart_admits_a_thirty_first() {
    let (mut engine, tables) = farm();
    let open = open_of(&[(HOST, Some(ROOM))]);
    let mut booked = Vec::new();
    for n in 0..30u64 {
        let name = format!("live_{n:02}");
        let job = queued(&tables, (&name, SMALL_ACTION));
        let age = Some(n * 20_000);
        booked.push((
            HOST,
            running(&mut engine, (HOST, &name), (Some(&job), 2 * GIB), age),
        ));
    }
    let next = queued(&tables, ("next_00", SMALL_ACTION));
    let decided = walk(
        &mut engine,
        std::slice::from_ref(&next),
        &open,
        &booked,
        NOW_MS,
    );
    assert_eq!(placed_on(&decided), [format!("next_00@{HOST}")]);
}

/// Asserts a new action of the target, whose own class has kept no run, is read as before: by its
/// target class's curve, which at each moment is the largest mean over the runs that go on: at the
/// start the small action's runs are 2 GiB and the big action's 48 GiB, so the mean of all six
/// (25 GiB) is below the mean of the three that go on past the 5th minute, and the new action is
/// charged the latter, 48 GiB, from its start to the end of the big action's runs, 80 minutes, and
/// nothing after. Catches the young job charged the mean of the runs still running, 25 GiB for its
/// first 5 minutes, which books it less than the runs that go on will use.
#[test]
fn a_new_action_is_read_by_its_target_class() {
    let held = charged_new(NEW_ACTION, &[0, 400_000, BIG_ENDS_MS - 1, BIG_ENDS_MS]);
    assert_eq!(held, [48 * GIB, 48 * GIB, 48 * GIB, 0]);
}
