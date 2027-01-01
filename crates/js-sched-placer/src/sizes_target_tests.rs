//! A job's target class ([`JobSizes::target_key_of`]): the class its `size-class` label names
//! beside its history key, which every run teaches, its peak and its memory series, and which a
//! restarted server loads as the last one kept it.

use std::time::Duration;

use js_jobs::{JobEnd, JobRecord, JobSpec, ResultReason};
use js_sizing::{Bounds, Day, Summary};
use js_types::{CpuSeries, HistoryKey, ManualClock, MemoryBasis, MemorySeries, Timestamp};

use super::super::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};
use super::super::tests::{GIB, MIB, booked, exited, needs, of_class, output, pass, ran, ran_for};
use super::super::{Curves, JobSizes, KindCurves};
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
    let points = [vec![2_048; 8], vec![15_360; 67]].concat();
    let run = memory_run_of(&tables, ("cte", spec("test_run_sql_cte")), (8, &points));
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

/// The bounds of the tests that teach actions: hosts of 64 GiB and 32 cores, 4 GiB booked cold.
fn farm_bounds() -> Bounds {
    Bounds {
        default_memory: 4 * GIB,
        host_memory: 64 * GIB,
        node_cpu_millis: 32_000,
    }
}

/// A history under [`farm_bounds`] that keeps the profiles `curves` names and teaches no kind.
fn sizes_under(curves: Curves) -> JobSizes {
    let mut sizes = JobSizes::new()
        .with_curves(curves)
        .with_kind_curves(KindCurves::Off);
    sizes.set_bounds(Some(farm_bounds()));
    sizes
}

/// The run `id` of `spec` that ended as `end`, booked two cores and 32 GiB, taught to `sizes`.
fn teach_end(sizes: &mut JobSizes, tables: &Tables, (id, spec): (&str, JobSpec), end: JobEnd) {
    let wide = booked(2_000, 32 * GIB);
    let job = ran(tables, (id, None), spec, wide, end);
    assert!(sizes.observe(&job, wide), "{id}");
}

/// A successful run `id` of `spec` of `secs` seconds that records both series: a CPU series of
/// `cpu` sixteenths of a core at every point (two seconds a point) and a memory series of
/// `memory` MiB at every second.
fn both_run(
    tables: &Tables,
    (id, spec): (&str, JobSpec),
    (cpu, memory, secs): (u16, u32, usize),
) -> JobRecord {
    let wall = u64::try_from(secs).unwrap();
    let used = Duration::from_micros(u64::from(cpu) * wall * 62_500);
    let mut out = output(u64::from(memory) * MIB, used);
    let points = vec![cpu; secs / 2];
    out.cpu_series = Some(CpuSeries::new(2, points, wall * 1_000_000, false).unwrap());
    let memory = MemorySeries::new(1, vec![memory; secs], wall * 1_000_000, false);
    out.memory_series = Some(memory.unwrap());
    out.usage.as_mut().unwrap().cpu_peak = None;
    let end = JobEnd::Exited {
        exit_code: 0,
        output: out,
    };
    let ran = Duration::from_secs(wall);
    ran_for(tables, (id, None), spec, booked(2_000, 4 * GIB), end, ran)
}

/// The kill floor of the class `key` in `sizes`, 0 when the history keeps no sample of it.
fn floor_of(sizes: &JobSizes, key: &js_sizing::Key) -> u64 {
    sizes.summaries.get(key).map_or(0, Summary::oom_floor)
}

/// Asserts that a run ended at its own memory limit raises the kill floor of the job's own class,
/// its target class and its kind, and not the client's whole history: a compile of `sdk_exec`
/// killed at its 4 GiB booking leaves each of the three floors above 4 GiB, the target's the
/// same as the job's, while the client's has no sample and no floor, and a sibling action's
/// class (never run) has none. Catches a memory kill taught to the client's whole history, which
/// would book every class of the client at the size one target outgrew, and a target class that
/// a kill never reaches.
#[test]
fn a_memory_kill_raises_the_target_class_s_floor_and_not_the_client_s() {
    let tables = Tables::new();
    let mut sizes = sizes_under(Curves::Off);
    let end = JobEnd::Memory {
        exit_code: None,
        output: output(4 * GIB, Duration::from_secs(5)),
    };
    let booking = booked(2_000, 4 * GIB);
    let job = ran(
        &tables,
        ("kill", None),
        spec("test_run_sql_q6"),
        booking,
        end,
    );
    assert!(sizes.observe(&job, booking), "the kill teaches");
    let target = target_of(spec("test_run_sql_q6")).unwrap();
    let own = key_of(spec("test_run_sql_q6"));
    let kind = key_of(of_class(KIND, needs(0, 0)));
    let client = JobSizes::client_key_of(&job);
    let floor = |key| floor_of(&sizes, key);
    assert!(floor(&target) > 4 * GIB, "the target's floor");
    assert_eq!(floor(&target), floor(&own), "as the job's own");
    assert_eq!(floor(&kind), floor(&own), "as its kind's");
    assert_eq!(floor(&client), 0, "the client's whole history");
    assert!(sizes.summaries.get(&client).is_none(), "no client sample");
    assert_eq!(floor(&key_of(spec("test_run_sql_cte"))), 0, "a sibling");
}

/// Asserts that a run its host's memory ended is scored in its target class's check 3 as well as
/// its own: after a compile of `sdk_exec` held 6 GiB when it was charged 4 GiB, the memory basis
/// of its target class and of its own class says a run held more than it was charged (`HeldOut`),
/// where both had no profile before; a sibling action's class and the client have none. Catches
/// a node-pressure kill scored in the job's own class alone, which leaves the target class
/// charging by its rows after a run of its siblings outgrew them.
#[test]
fn a_node_pressure_kill_is_scored_in_the_target_class_s_check_too() {
    let tables = Tables::new();
    let mut sizes = sizes_under(Curves::On);
    let target = target_of(spec("test_run_sql_q6")).unwrap();
    let own = key_of(spec("test_run_sql_q6"));
    let now = at(NOW_MS);
    let basis = |sizes: &JobSizes, key| sizes.memory_basis(key, 4 * GIB, now);
    assert_eq!(basis(&sizes, &target), MemoryBasis::NoProfile, "before");
    let booking = booked(2_000, 4 * GIB);
    let end = exited(0, 6 * GIB, Duration::from_secs(10));
    let mut job = ran(
        &tables,
        ("kill", None),
        spec("test_run_sql_q6"),
        booking,
        end,
    );
    let result = job.result.as_mut().unwrap();
    (result.reason, result.exit_code) = (ResultReason::HostMemory, Some(137));
    assert!(sizes.observe(&job, booking), "the kill teaches");
    assert_eq!(basis(&sizes, &target), MemoryBasis::HeldOut, "its target");
    assert_eq!(basis(&sizes, &own), MemoryBasis::HeldOut, "its own class");
    let sibling = key_of(spec("test_run_sql_cte"));
    assert_eq!(basis(&sizes, &sibling), MemoryBasis::NoProfile, "a sibling");
    let client = JobSizes::client_key_of(&job);
    assert_eq!(basis(&sizes, &client), MemoryBasis::NoProfile, "the client");
}

/// Asserts that a target class with a profile and no kept memory run charges nothing by rows and
/// gives a new key its 90th percentile peak: runs of three actions that peaked at 3 GiB and 5 GiB
/// (two compiles of `sdk_exec`) and 1 GiB (one of another target) and recorded no memory series
/// leave seven classes with a profile (three action keys, two targets and their two target kind
/// classes) and none with a memory run; the `sdk_exec` target has no memory charge and an unscored
/// memory basis, and a compile of `sdk_exec` that never ran has the target's nearest-rank 90th
/// percentile peak as its flat figure, no margin: the 2nd smallest of two peaks, 5 GiB (not their
/// 4 GiB mean). The client's own history keeps its plain mean of 3 GiB, which no job is booked
/// by. Catches a target class that is read as a source of rows when it kept no run, a flat figure
/// of a class other than the job's own read as the mean and not the 90th percentile, and a flat
/// figure read from the client's history ahead of the target's.
#[test]
fn a_target_class_with_no_memory_run_gives_a_new_key_its_mean_peak() {
    let tables = Tables::new();
    let mut sizes = sizes_under(Curves::On);
    let end = |peak: u64| exited(0, peak, Duration::from_secs(10));
    let cte = ("cte", spec("test_run_sql_cte"));
    teach_end(&mut sizes, &tables, cte, end(3 * GIB));
    let window = ("window", spec("test_run_sql_window"));
    teach_end(&mut sizes, &tables, window, end(5 * GIB));
    let json = spec_of_action(
        "komira//src/json:json mojo_compile lib/json.mojoc",
        ("json.mojo-compile.build", KIND),
    );
    teach_end(&mut sizes, &tables, ("json", json), end(GIB));
    let (kept, flat, _) = sizes.memory_curve_counts();
    assert_eq!((kept, flat), (0, 7), "profiles, none with a memory run");
    let target = target_of(spec("test_run_sql_q6")).unwrap();
    let now = at(NOW_MS);
    assert!(sizes.memory_charge_of(&target, 4 * GIB, now).is_none());
    let basis = sizes.memory_basis(&target, 4 * GIB, now);
    assert_eq!(basis, MemoryBasis::Unscored, "a profile, no curve");
    let job = queued_spec(&tables, "q6-new", spec("test_run_sql_q6"));
    let keys = JobSizes::mean_keys_of(&job);
    assert_eq!(keys.target, Some(target));
    assert_eq!(sizes.mean_memory_of(&keys, Day(0)), Some(5 * GIB));
    let client = JobSizes::client_key_of(&job);
    assert_eq!(sizes.class_mean_memory_of(&client, Day(0)), Some(3 * GIB));
}

/// Asserts that the counts of classes with and without a kept run count a target class as a class
/// of its own: one run each of two compiles of `sdk_exec` that record both series and one run of
/// a compile of another target that records a memory series alone leave seven classes with a
/// profile (three action keys, the `sdk_exec` target and the other target, and each target's
/// target kind class; the kind is not taught and the client's whole history keeps none). The
/// memory counts are 7 with a kept run and none without; the CPU counts are 4 with and 3 without,
/// the other target's two classes and its action key having kept no CPU run. Catches a target
/// class or a target kind class left out of either count.
#[test]
fn the_curve_counts_include_the_target_class_as_a_class_of_its_own() {
    let tables = Tables::new();
    let mut sizes = sizes_under(Curves::On);
    let shape = (16, 1_024, 20);
    for (id, test) in [
        ("cte", "test_run_sql_cte"),
        ("window", "test_run_sql_window"),
    ] {
        let job = both_run(&tables, (id, spec(test)), shape);
        assert!(sizes.observe(&job, booked(2_000, 4 * GIB)), "{id}");
    }
    let json = spec_of_action(
        "komira//src/json:json mojo_compile lib/json.mojoc",
        ("json.mojo-compile.build", KIND),
    );
    let points = vec![1_024; 20];
    let run = memory_run_of(&tables, ("json", json), (1, &points));
    assert!(sizes.observe(&run, booked(2_000, 4 * GIB)), "json");
    let (kept, flat, _) = sizes.memory_curve_counts();
    assert_eq!((kept, flat), (7, 0), "memory runs");
    let (kept, flat, _) = sizes.curve_counts();
    assert_eq!((kept, flat), (4, 3), "CPU runs");
}
