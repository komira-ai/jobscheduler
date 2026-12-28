//! Many compiles of one build action whose own kept CPU runs are short, on a curve host
//! (`docs/design/curve-sum.md`, section 3): the action's class's curve ends where its runs end,
//! and a compile that runs past that age is charged its kind's curve there, so it is tested and
//! charged by the kind's curve from that age before it is placed, as it is charged once it runs.
//!
//! The shape is the farm's: of a day of the job service's ended bookings on the Linux build
//! hosts, a fifth of the runs were placed with a CPU curve that ended (every slot from some second
//! on 0) before the run did, nearly all of them Mojo compiles, each a class seen a few times. Here
//! the action's own three runs used 4 cores for 80 s, and its kind's six long runs 16 cores for
//! 1,408 s. The host has 88 cores and runs nothing else.
//!
//! The runs are taught flat, the action's at 8 s a point and the kind's at 16 s.

use std::collections::BTreeMap;

use js_jobs::{JobRecord, JobSpec};
use js_sched::RefusalKind;

use super::{LIMIT, NOW_MS, engine_in, live, mode, refusal, walk};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_spec, run_booking, series_run_of, spec_of_action};

/// What the action's own runs used, in millicores, for 80 s: 4 cores (64 sixteenths).
const OWN: u64 = 4_000;

/// Where the action's own runs end, in milliseconds: 10 points of 8 s.
const OWN_ENDS_MS: u64 = 80_000;

/// What the kind's long runs used, in millicores, for 1,408 s: 16 cores (256 sixteenths).
const LONG: u64 = 16_000;

/// Where the kind's long runs end, in milliseconds: 88 points of 16 s.
const KIND_ENDS_MS: u64 = 1_408_000;

/// The `size-class` label of the action's target.
const README: &str = "readme.mojo-compile.build";

/// The `size-class` label of the target whose compiles run long.
const LONG_TARGET: &str = "long.mojo-compile.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The history key of the action every queued compile is a job of.
const ACTION: &str = "komira//src/readme:readme mojo_compile build/tests/readme/bin/readme";

/// How many of its compiles are queued at once.
const QUEUED: usize = 20;

/// How many of them the host fits once each is charged the kind's 16 cores past its own class's
/// 80 s: 5 x 16 = 80 cores of 88, and a sixth would make 96.
const FITS: usize = 5;

/// Teaches `engine` the run `id` of `spec`, whose CPU series is `points` at `seconds` a point.
fn teach_run(
    engine: &mut Engine,
    tables: &Tables,
    (id, spec): (&str, JobSpec),
    (points, seconds): (&[u16], u32),
) {
    let job = series_run_of(tables, (id, spec), (points, seconds));
    assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
}

/// An engine over host `a`, booked by curve, taught the kind's six long runs and then the
/// action's three short ones, its bounds known.
fn farm(tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    for n in 0..6 {
        let key = format!("komira//src/long:long mojo_compile build/t{n}");
        let spec = spec_of_action(&key, (LONG_TARGET, KIND));
        teach_run(
            &mut engine,
            tables,
            (&format!("long-{n}"), spec),
            (&[256; 88], 16),
        );
    }
    for n in 0..3 {
        let spec = spec_of_action(ACTION, (README, KIND));
        teach_run(
            &mut engine,
            tables,
            (&format!("readme-run-{n}"), spec),
            (&[64; 10], 8),
        );
    }
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    engine
}

/// The queued compile `id` of [`ACTION`].
fn queued(tables: &Tables, id: &str) -> JobRecord {
    queued_spec(tables, id, spec_of_action(ACTION, (README, KIND)))
}

/// What a compile of [`ACTION`] is charged at age `age_ms`, by the runs it is read by: its own
/// class's 4 cores to 80 s, its kind's 16 cores from there to 1,408 s, and nothing after.
fn charged_at(age_ms: u64) -> u64 {
    match age_ms {
        age if age < OWN_ENDS_MS => OWN,
        age if age < KIND_ENDS_MS => LONG,
        _ => 0,
    }
}

/// Asserts that the walk that offers host `a` twenty compiles of one action whose own runs used 4
/// cores for 80 s places the five that fit it by what they are charged once older than those runs
/// (their kind's 16 cores to 1,408 s), and refuses the others as `cpu-curve` where the action's
/// runs end, the five counted at 80,000 m and the next adding 16,000 m over the 88,000 m the host
/// has. Catches a compile charged its own class's curve and nothing past it, which placed all
/// twenty (20 x 4 cores fits) and then, with no new placement, had them charged 20 x 16 cores
/// once they were 80 s old: what the hosts whose readings ran tens of cores above their sums did.
#[test]
fn a_host_takes_as_many_compiles_of_a_short_action_as_fit_once_they_outlive_its_runs() {
    let tables = Tables::new();
    let mut engine = farm(&tables);
    let ids: Vec<String> = (0..QUEUED).map(|n| format!("readme_{n:02}")).collect();
    let queue: Vec<JobRecord> = ids.iter().map(|id| queued(&tables, id)).collect();
    let (placed, _) = walk(&mut engine, &queue, (&["a"], NOW_MS));
    let first: BTreeMap<_, _> = queue[..FITS]
        .iter()
        .map(|job| (job.id.clone(), host("a")))
        .collect();
    assert_eq!(placed, first);
    let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    let figures = refused.map(|(_, counted, new, limit)| (counted, new, limit));
    assert_eq!(figures, Some((FITS as u64 * LONG, LONG, LIMIT)));
}

/// Asserts a compile of the action is charged the same at each moment of its age whether it is
/// placed and not started, 60 s old (still within its own class's runs) or 200 s old (past every
/// one of them): host `a`'s table, with the compile alone on it, is at each offset what
/// [`charged_at`] gives for the compile's age then, to the millicore, at the moments its own runs
/// and its kind's end and either side of them. Catches a charge that rises as the job ages with no
/// new placement or reading: 0 from its own runs' end at the walk that places it, and only its
/// flat figure, for 62 s, once it is older than every run of its own class.
#[test]
fn a_compile_is_charged_at_an_age_past_its_actions_runs_what_it_is_charged_once_that_old() {
    let moments = [
        0,
        OWN_ENDS_MS - 1,
        OWN_ENDS_MS,
        300_000,
        KIND_ENDS_MS - 1,
        KIND_ENDS_MS,
    ];
    for age_ms in [None, Some(60_000), Some(200_000)] {
        let tables = Tables::new();
        let mut engine = farm(&tables);
        let compile = queued(&tables, "readme_00");
        live(
            &mut engine,
            "a",
            ("readme_00", OWN),
            (Some(&compile), age_ms),
        );
        engine.book.curves.clear();
        let table = engine.table_of(&host("a"), at(NOW_MS));
        let age = age_ms.unwrap_or(0);
        let ahead = moments.iter().filter(|moment| **moment >= age);
        let (found, expected): (Vec<u64>, Vec<u64>) = ahead
            .map(|moment| (table.total_at(moment - age), charged_at(*moment)))
            .unzip();
        assert_eq!(found, expected, "{age_ms:?} ms old");
    }
}
