//! Many compiles of one build action whose own kept CPU runs are short, beside a kind whose runs
//! are long, on a curve host (`docs/design/curve-sum.md`, section 3): a compile is read by its own
//! action's curve alone, to where its runs end and 0 past that, and once older than every one of
//! them it is charged its action's flat figure for 62 s; the kind's long runs are never read for
//! it, as the target's and the kind's are not read for memory past a job's own class's runs.
//!
//! The action's own three runs used 4 cores for 80 s, and the six other runs its kind kept (nine
//! with the action's) 16 cores for 1,408 s. The host has 88 cores and runs nothing else.
//!
//! The runs are taught flat, the action's at 8 s a point and the kind's at 16 s.

use std::collections::BTreeMap;

use js_jobs::{JobRecord, JobSpec};
use js_sched::RefusalKind;

use super::{NOW_MS, engine_in, live, mode, refusal, walk};
use crate::curves::{CurveSettings, TermSource};
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::curve_rig::{queued_spec, run_booking, series_run_of, spec_of_action};
use crate::sizes::{CurveCache, Curves, FLAT_TERM_MS, JobSizes, Resource};

/// What the action's own runs used, in millicores, for 80 s: 4 cores (64 sixteenths).
const OWN: u64 = 4_000;

/// Where the action's own runs end, in milliseconds: 10 points of 8 s.
const OWN_ENDS_MS: u64 = 80_000;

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

/// How many of its compiles are queued at once: 20 x 4 cores fit the host's 88, and 20 x 16 cores
/// of the kind's long runs would not.
const QUEUED: usize = 20;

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

/// Asserts that the walk that offers host `a` twenty compiles of one action whose own runs used 4
/// cores for 80 s places all twenty (80 cores of its 88) and refuses none as `cpu-curve`, though
/// the action's kind kept six other runs of 16 cores for 1,408 s. Catches a compile read past its
/// own action's runs by its kind's curve: then the walk takes five (5 x 16 = 80 cores) and refuses
/// the rest, as the kind's long compiles would book every young compile on the build hosts.
#[test]
fn a_host_takes_every_compile_of_a_short_action_that_its_own_runs_say_fit() {
    let tables = Tables::new();
    let mut engine = farm(&tables);
    let ids: Vec<String> = (0..QUEUED).map(|n| format!("readme_{n:02}")).collect();
    let queue: Vec<JobRecord> = ids.iter().map(|id| queued(&tables, id)).collect();
    let (placed, _) = walk(&mut engine, &queue, (&["a"], NOW_MS));
    let all: BTreeMap<_, _> = queue
        .iter()
        .map(|job| (job.id.clone(), host("a")))
        .collect();
    assert_eq!(placed, all);
    assert_eq!(refusal(&mut engine, "a", RefusalKind::CpuCurve), None);
}

/// Asserts what host `a`'s table charges a compile of the action alone on it, to the millicore,
/// at the moments its own runs and its kind's end and either side of them: placed and not started,
/// or 60 s old (within its own runs), 4 cores to its age 80 s and 0 from there (the kind's 16
/// cores to 1,408 s are never counted); 200 s old (past every one of its own runs), no curve and
/// its flat figure (here the median of its own runs' mean CPU, as the history gives it) for 62 s
/// from now and 0 after. Catches a compile read past its own runs by its kind's curve, 16 cores
/// from age 80 s to 1,408 s.
#[test]
fn a_compile_is_charged_its_actions_runs_and_then_its_flat_figure_once_it_outlives_them() {
    for age_ms in [None, Some(60_000), Some(200_000)] {
        let age = age_ms.unwrap_or(0);
        let offsets = if age < OWN_ENDS_MS {
            [
                0,
                1,
                OWN_ENDS_MS - age - 1,
                OWN_ENDS_MS - age,
                300_000 - age,
                KIND_ENDS_MS - age - 1,
            ]
        } else {
            [
                0,
                1,
                FLAT_TERM_MS - 1,
                FLAT_TERM_MS,
                300_000,
                KIND_ENDS_MS - age - 1,
            ]
        };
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
        let keys = JobSizes::mean_keys_of(&compile);
        let mut cache = CurveCache::default();
        let read = engine
            .sizes()
            .ahead_of(&keys, Resource::Cpu, (age, at(NOW_MS)), &mut cache)
            .expect("bounds are known");
        let (held, source) = if age < OWN_ENDS_MS {
            (OWN, TermSource::Class)
        } else {
            (read.flat, TermSource::Flat)
        };
        assert_eq!(
            (read.curve.is_some(), read.source),
            (age < OWN_ENDS_MS, source),
            "{age_ms:?} ms old"
        );
        let found = offsets.map(|offset| table.total_at(offset));
        assert_eq!(found, [held, held, held, 0, 0, 0], "{age_ms:?} ms old");
    }
}
