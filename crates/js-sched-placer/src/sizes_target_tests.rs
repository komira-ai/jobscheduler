//! A job's target class ([`JobSizes::target_key_of`]): the class its `size-class` label names
//! beside its history key, which every run teaches, its peak and its memory series, and which a
//! restarted server loads as the last one kept it.

use std::time::Duration;

use js_jobs::JobSpec;
use js_types::{HistoryKey, ManualClock, Timestamp};

use super::super::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};
use super::super::tests::{GIB, MIB, booked, exited, needs, of_class, pass, ran};
use super::super::{Curves, JobSizes};
use crate::engine::Settings;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::place::SchedPlacer;

/// The farm time of the placers: after every run the tests record.
const NOW_MS: u64 = 5_000_000;

/// The `size-class` label of the tests' actions: their target and kind.
const TARGET: &str = "sdk-exec.mojo-compile.build";

/// The `size-fallback` label of the tests' actions: their kind.
const KIND: &str = "mojo-compile.build.kind";

/// The history key of `sdk_exec`'s coverage test compile of `test`.
fn action(test: &str) -> String {
    format!("komira//src/sdk_exec:sdk_exec mojo_compile cov/tests/{test}/{test}")
}

/// The spec of `sdk_exec`'s coverage test compile of `test`.
fn spec(test: &str) -> JobSpec {
    spec_of_action(&action(test), (TARGET, KIND))
}

/// The estimator's key of the class a queued job of `spec` is of.
fn key_of(spec: JobSpec) -> js_sizing::Key {
    JobSizes::key_of(&queued_spec(&Tables::new(), "probe", spec))
}

/// The target class's key of a queued job of `spec`.
fn target_of(spec: JobSpec) -> Option<js_sizing::Key> {
    JobSizes::target_key_of(&queued_spec(&Tables::new(), "probe", spec))
}

/// Asserts that a job sending a history key and a `size-class` label has the label's class as its
/// target class, the class a job naming only that label is of; and that it has none when it sends
/// no history key (the label is its class), when it names no label, when its history key is the
/// label's text (one class), or when its label names its kind's class. Catches the target read
/// from the history key or the kind, or a label that is already the job's class or its kind,
/// which would teach one run to one class twice.
#[test]
fn a_job_s_target_class_is_its_size_class_label_beside_its_history_key() {
    let by_label = key_of(of_class(TARGET, needs(0, 0)));
    assert_eq!(target_of(spec("test_run_sql_q6")), Some(by_label));
    assert_eq!(target_of(of_class(TARGET, needs(0, 0))), None);
    let mut keyed = of_class(TARGET, needs(0, 0));
    keyed.labels = js_types::Labels::default();
    keyed.history_key = Some(HistoryKey::parse(&action("test_run_sql_q6")).unwrap());
    assert_eq!(target_of(keyed), None);
    let mut same = of_class(TARGET, needs(0, 0));
    same.history_key = Some(HistoryKey::parse(TARGET).unwrap());
    assert_eq!(target_of(same), None);
    let kind_named = spec_of_action(&action("test_run_sql_q6"), (KIND, KIND));
    assert_eq!(target_of(kind_named), None);
}

/// Asserts that every run of an action teaches its target class its peak, and that a job of a
/// key with no sample of its own is charged its target class's mean ahead of its kind's: two
/// sibling compiles of `sdk_exec` peaked at 15 GiB and a compile of another target of the kind at
/// 1 GiB, so the kind's mean is about 10.3 GiB, and a compile of `sdk_exec` that never ran is
/// charged the target's 15 GiB. Once one of its own peaked at 3 GiB it is charged its own 3 GiB,
/// and the kind has learned all four runs (8.5 GiB). Catches the target class not taught, read
/// after the kind, or read ahead of the job's own class.
#[test]
fn every_run_teaches_its_target_class_whose_mean_comes_before_the_kind_s() {
    let tables = Tables::new();
    let mut sizes = JobSizes::new();
    sizes.set_bounds(Some(js_sizing::Bounds {
        default_memory: 4 * GIB,
        host_memory: 64 * GIB,
        node_cpu_millis: 32_000,
    }));
    let wide = booked(2_000, 32 * GIB);
    let mut teach = |id: &str, spec: JobSpec, peak: u64| {
        let end = exited(0, peak, Duration::from_secs(10));
        let job = ran(&tables, (id, None), spec, wide, end);
        assert!(sizes.observe(&job, wide), "{id}");
    };
    teach("cte", spec("test_run_sql_cte"), 15 * GIB);
    teach("window", spec("test_run_sql_window"), 15 * GIB);
    let other = spec_of_action(
        "komira//src/json:json mojo_compile lib/json.mojoc",
        ("json.mojo-compile.build", KIND),
    );
    teach("json", other, GIB);
    let figure = |sizes: &JobSizes, id: &str| {
        let job = queued_spec(&tables, id, spec("test_run_sql_q6"));
        sizes.mean_memory_of(&JobSizes::mean_keys_of(&job), js_sizing::Day(0))
    };
    assert_eq!(figure(&sizes, "q6-first"), Some(15 * GIB));
    let end = exited(0, 3 * GIB, Duration::from_secs(10));
    let own = ran(&tables, ("q6", None), spec("test_run_sql_q6"), wide, end);
    assert!(sizes.observe(&own, wide));
    assert_eq!(figure(&sizes, "q6-second"), Some(3 * GIB));
    let kind = key_of(of_class(KIND, needs(0, 0)));
    let kind_mean = sizes.class_mean_memory_of(&kind, js_sizing::Day(0));
    assert_eq!(kind_mean, Some((15 + 15 + 1 + 3) * GIB / 4));
}

/// Asserts that a restarted server charges a new action by its target class's memory runs as the
/// last server learned them: a sibling compile of `sdk_exec` with a whole memory series, taught to
/// one server, gives the next server's target class a kept run, and the new key none. Catches the
/// target class's profile learned and never written, which would charge every new action its kind's
/// mean again after each restart.
#[test]
fn a_restarted_server_keeps_the_target_class_s_memory_runs() {
    let tables = Tables::new();
    let placer = || {
        let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
        let settings = Settings {
            curves: Curves::On,
            ..Settings::default()
        };
        let placer = SchedPlacer::new(settings, clock);
        let shape = capped_shape(88_000, 256 * GIB);
        placer.engine().host_up(&host("a"), &shape, at(NOW_MS));
        placer
    };
    let first = placer();
    assert!(first.load_sizes(&tables.jobs).unwrap().is_none());
    let teaching = first.begin_teaching(&tables.jobs, super::super::BRIDGE_PAGES);
    first.teach(teaching.unwrap());
    let points = [vec![2_048; 6], vec![15_360; 54]].concat();
    let run = memory_run_of(&tables, ("cte", spec("test_run_sql_cte")), (10, &points));
    assert!(first.engine().sizes().observe(&run, run_booking()));
    pass(&first, &tables);
    let second = placer();
    assert!(second.load_sizes(&tables.jobs).unwrap().is_some());
    let target = target_of(spec("test_run_sql_q6")).unwrap();
    let now = at(NOW_MS);
    let mut engine = second.engine();
    let sizes = engine.sizes();
    let curve = sizes.memory_charge_of(&target, 4 * GIB, now).unwrap();
    assert_eq!(curve.mean_charge(0, None).unwrap()[0], 2_048 * MIB);
    let own = key_of(spec("test_run_sql_q6"));
    assert!(sizes.memory_charge_of(&own, 4 * GIB, now).is_none());
}
