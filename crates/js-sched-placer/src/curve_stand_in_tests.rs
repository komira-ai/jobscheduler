//! A build action whose own class has kept no CPU run, on a curve host: its term is read from the
//! class it falls back to (its target class here) at the 90th percentile of that class's kept runs
//! still running at each point (the nearest rank: the `ceil(0.9 x n)`-th smallest), not their
//! recency-weighted mean.
//!
//! The rig: a target whose ten compiles each ran under a key of their own for 320 s, eight of them
//! at one core throughout and two at one core for 200 s and 40 cores from then on. A new compile
//! of the target is as likely to be one of the two as one of the eight: from 200 s the 9th
//! smallest of the ten is 40 cores, where their mean is 8.8 cores.

use std::collections::BTreeMap;

use js_jobs::{JobRecord, JobSpec};
use js_sched::RefusalKind;

use super::{NOW_MS, engine_in, mode, refusal, walk};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_spec, run_booking, series_run_of, spec_of_action};

/// The `size-class` label of the target's compiles: its target and kind.
const TARGET: &str = "lib.mojo-compile.build";

/// The `size-fallback` label of the compiles: their kind.
const KIND: &str = "mojo-compile.build.kind";

/// The spec of the target's compile of `output`, whose key is its own.
fn compile(output: &str) -> JobSpec {
    let key = format!("komira//src/lib:lib mojo_compile {output}/lib.mojoc");
    spec_of_action(&key, (TARGET, KIND))
}

/// An engine over host `a` (88 cores), booked by curve, taught the target's ten compiles (the
/// module docs), the two that grow first, so that the recency weights put their mean no higher
/// than 8.8 cores.
fn farm(tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    let light = vec![16; 80];
    let heavy = [vec![16; 50], vec![640; 30]].concat();
    let runs = std::iter::repeat_n(&heavy, 2).chain(std::iter::repeat_n(&light, 8));
    for (n, points) in runs.enumerate() {
        let id = format!("old-{n}");
        let job = series_run_of(tables, (&id, compile(&format!("old{n}"))), (points, 4));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    engine
}

/// Asserts an empty host of 88 cores takes two of three new compiles of the target and refuses
/// the third as `cpu-curve`: each is predicted 40 cores from 200 s, so two count 80 000 m there and
/// a third would add 40 000 m past the 88 000 m limit. Catches the target's curve read at its runs'
/// mean (8.8 cores at most), which placed all three, 120 cores together from their 200th second.
#[test]
fn a_host_takes_new_compiles_by_the_90th_percentile_of_their_targets_curve() {
    let tables = Tables::new();
    let mut engine = farm(&tables);
    let queued: Vec<JobRecord> = (0..3)
        .map(|n| queued_spec(&tables, &format!("new-{n}"), compile(&format!("new{n}"))))
        .collect();
    let (placed, _) = walk(&mut engine, &queued, (&["a"], NOW_MS));
    let first_two = queued[..2].iter().map(|job| (job.id.clone(), host("a")));
    assert_eq!(placed, first_two.collect::<BTreeMap<_, _>>());
    let refused = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    assert_eq!(refused, Some(("new-2".to_owned(), 80_000, 40_000, 88_000)));
}
