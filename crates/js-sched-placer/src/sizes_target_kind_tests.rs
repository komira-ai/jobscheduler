//! A job's target kind class ([`JobSizes::target_kind_key_of`]): the class of its history key's
//! target and program, every action of its target its kind's program ran, which every run teaches
//! and which a new action whose target class has kept no run is read by before its kind.

use std::time::Duration;

use js_jobs::{JobEnd, JobRecord, JobSpec};
use js_sizing::{Bounds, Day, Key};
use js_types::{CpuSeries, HistoryKey, ManualClock, MemorySeries, Timestamp};

use super::super::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};
use super::super::tests::{GIB, MIB, booked, exited, needs, of_class, output, pass, ran, ran_for};
use super::super::{CurveCache, Curves, JobSizes, KindCurves, Resource};
use crate::curves::TermSource;
use crate::engine::Settings;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::place::SchedPlacer;

/// The farm time of the placers: after every run the tests record.
const NOW_MS: u64 = 5_000_000;

/// The program of every Mojo compile, as a history key names it.
const COMPILE: &str = "komira/tools/build/mojo/__mojo_compile__/mojo_compile";

/// The `size-class` labels of `run_sql_tests`'s coverage compiles and test compiles.
const COV: &str = "run-sql-tests.mojo-compile.cov.build";
const TESTS: &str = "run-sql-tests.mojo-compile.tests.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The history key of `run_sql_tests`'s compile of `test` under `dir`.
fn action(dir: &str, test: &str) -> String {
    format!("komira//src/sql_shell:run_sql_tests {COMPILE} {dir}/tests/{test}/{test}")
}

/// The spec of `run_sql_tests`'s coverage compile of `test`.
fn cov(test: &str) -> JobSpec {
    spec_of_action(&action("cov", test), (COV, KIND))
}

/// The spec of `run_sql_tests`'s test compile of `test`.
fn tests(test: &str) -> JobSpec {
    spec_of_action(&action("tests", test), (TESTS, KIND))
}

/// The spec of a compile of another target of the kind, `json`'s library.
fn json() -> JobSpec {
    let key = format!("komira//src/json:json {COMPILE} ungated/json.mojoc");
    spec_of_action(&key, ("json.mojo-compile.ungated.build", KIND))
}

/// The queued probe of `spec`.
fn probe(spec: JobSpec) -> JobRecord {
    queued_spec(&Tables::new(), "probe", spec)
}

/// The target kind class's key of a queued job of `spec`.
fn target_kind_of(spec: JobSpec) -> Option<Key> {
    JobSizes::target_kind_key_of(&probe(spec))
}

/// The spec of a job whose history key is `key` and that names no label.
fn keyed(key: &str) -> JobSpec {
    let mut spec = of_class(TESTS, needs(0, 0));
    spec.labels = js_types::Labels::default();
    spec.history_key = Some(HistoryKey::parse(key).unwrap());
    spec
}

/// A history over hosts of 64 GiB and 32 cores, 4 GiB booked cold, that keeps the profiles
/// `curves` names and teaches the kinds as `kinds` says.
fn sizes_under(curves: Curves, kinds: KindCurves) -> JobSizes {
    let mut sizes = JobSizes::new().with_curves(curves).with_kind_curves(kinds);
    sizes.set_bounds(Some(Bounds {
        default_memory: 4 * GIB,
        host_memory: 64 * GIB,
        node_cpu_millis: 32_000,
    }));
    sizes
}

/// The run `id` of `spec` that exited 0 having held `peak`, taught to `sizes`.
fn teach_peak(sizes: &mut JobSizes, tables: &Tables, (id, spec): (&str, JobSpec), peak: u64) {
    let wide = booked(2_000, 32 * GIB);
    let end = exited(0, peak, Duration::from_secs(10));
    let job = ran(tables, (id, None), spec, wide, end);
    assert!(sizes.observe(&job, wide), "{id}");
}

/// Asserts a job's target kind class is named by its history key's first two words when a third
/// follows them: a coverage compile and a test compile of `run_sql_tests` share it, a compile of
/// another target has another, and it is neither the class of a history key of those two words
/// (it is a key of `target-kind`, NUL and them) nor the test compile's target class. A job has
/// none with no history key, with a key of one or two words, or with an empty word among the first
/// three (two spaces in a row, a space at the end). Catches the class read from the label, from a
/// key of no output path (which would name one action's class twice) or across targets, and a
/// target kind class that a job naming its two words as its own key would share, or that is the
/// target class itself.
#[test]
fn a_job_s_target_kind_class_is_its_history_key_s_target_and_program() {
    let target_kind = target_kind_of(cov("test_run_sql_q6")).unwrap();
    assert_eq!(
        target_kind_of(tests("test_run_sql_cte")),
        Some(target_kind.clone())
    );
    assert_ne!(target_kind_of(json()), Some(target_kind.clone()));
    let words = format!("komira//src/sql_shell:run_sql_tests {COMPILE}");
    assert_ne!(JobSizes::key_of(&probe(keyed(&words))), target_kind);
    let target = JobSizes::target_key_of(&probe(tests("test_run_sql_cte")));
    assert_ne!(target, Some(target_kind));
    assert_eq!(target_kind_of(of_class(TESTS, needs(0, 0))), None);
    assert_eq!(target_kind_of(keyed(&words)), None);
    assert_eq!(
        target_kind_of(keyed("komira//src/sql_shell:run_sql_tests")),
        None
    );
    let gap = format!("komira//src/sql_shell:run_sql_tests  {COMPILE} cov/x");
    assert_eq!(target_kind_of(keyed(&gap)), None);
    assert_eq!(target_kind_of(keyed(&format!("{words} "))), None);
}

/// Asserts every run teaches its target kind class, and a coverage compile whose own class and
/// target class have no sample has its target kind class's mean as its flat figure, before its
/// kind's: two test compiles of `run_sql_tests` peaked at 10 GiB and `json`'s library at 1 GiB, so
/// the kind's mean is 7 GiB and the target kind class's 10 GiB. Once a coverage compile of the
/// target peaked at 15 GiB its target class's 15 GiB comes first. Catches the target kind class
/// not taught, read after the kind, or read before the target class.
#[test]
fn a_new_coverage_compile_s_flat_figure_is_its_target_s_compiles_of_its_kind() {
    let tables = Tables::new();
    let mut sizes = sizes_under(Curves::Off, KindCurves::Off);
    teach_peak(
        &mut sizes,
        &tables,
        ("cte", tests("test_run_sql_cte")),
        10 * GIB,
    );
    teach_peak(
        &mut sizes,
        &tables,
        ("csv", tests("test_run_sql_csv")),
        10 * GIB,
    );
    teach_peak(&mut sizes, &tables, ("json", json()), GIB);
    let figure = |sizes: &JobSizes, id: &str| {
        let job = queued_spec(&tables, id, cov("test_run_sql_q6"));
        sizes.mean_memory_of(&JobSizes::mean_keys_of(&job), Day(0))
    };
    let kind = JobSizes::key_of(&probe(of_class(KIND, needs(0, 0))));
    assert_eq!(sizes.class_mean_memory_of(&kind, Day(0)), Some(7 * GIB));
    assert_eq!(figure(&sizes, "q6-first"), Some(10 * GIB));
    teach_peak(
        &mut sizes,
        &tables,
        ("window", cov("test_run_sql_window")),
        15 * GIB,
    );
    assert_eq!(figure(&sizes, "q6-second"), Some(15 * GIB));
}

/// A successful run `id` of `spec` of `secs` seconds that records a CPU series of `cpu` sixteenths
/// of a core at every point (two seconds a point) and a memory series of 1 GiB at every second.
fn cpu_run(tables: &Tables, (id, spec): (&str, JobSpec), (cpu, secs): (u16, usize)) -> JobRecord {
    let wall = u64::try_from(secs).unwrap();
    let used = Duration::from_micros(u64::from(cpu) * wall * 62_500);
    let mut out = output(GIB, used);
    let points = vec![cpu; secs / 2];
    out.cpu_series = Some(CpuSeries::new(2, points, wall * 1_000_000, false).unwrap());
    let memory = MemorySeries::new(1, vec![1_024; secs], wall * 1_000_000, false);
    out.memory_series = Some(memory.unwrap());
    out.usage.as_mut().unwrap().cpu_peak = None;
    let end = JobEnd::Exited {
        exit_code: 0,
        output: out,
    };
    let ran = Duration::from_secs(wall);
    ran_for(tables, (id, None), spec, booked(2_000, 4 * GIB), end, ran)
}

/// Asserts a coverage compile whose target's test compile kept a CPU run is read by that run's
/// curve (counted as its target's, 4 cores at age 0) with that class's CPU as its flat figure
/// (3,999 millicores: the 90th percentile of its one run's CPU time over the wall time its record
/// holds, a little over its 20 s), and has no kind curve; while a compile of another target of
/// the kind, whose target kind class kept none, has the kind's curve and the kind's 90th
/// percentile CPU as its flat figure: the kind's three runs are the test compile's 4 cores
/// (3,999 millicores) and `json`'s two of 1 core (999 each, measured the same way), and the
/// nearest-rank 90th percentile of three is the third smallest, 3,999, where the median was 999.
/// Catches the target kind class left out of the CPU chain, the flat CPU or the kind curve's test,
/// each of which would read the kind's mixed runs for every coverage compile, and a class other
/// than the job's own read at its median instead of its 90th percentile.
#[test]
fn a_new_coverage_compile_is_read_by_its_target_s_cpu_curve_before_its_kind_s() {
    let tables = Tables::new();
    let mut sizes = sizes_under(Curves::On, KindCurves::On);
    let run = cpu_run(&tables, ("cte", tests("test_run_sql_cte")), (64, 20));
    assert!(sizes.observe(&run, booked(2_000, 4 * GIB)));
    for id in ["json-0", "json-1"] {
        let run = cpu_run(&tables, (id, json()), (16, 20));
        assert!(sizes.observe(&run, booked(2_000, 4 * GIB)));
    }
    let now = at(NOW_MS);
    let read = |spec: JobSpec| {
        let keys = JobSizes::mean_keys_of(&probe(spec));
        let mut cache = CurveCache::default();
        let ahead = sizes.ahead_of(&keys, Resource::Cpu, (0, now), &mut cache);
        let kind_curve = sizes.kind_curve_of(&keys, now, &mut cache);
        let ahead = ahead.unwrap();
        let first = ahead.curve.map(|curve| curve.value_at(0));
        (ahead.source, first, ahead.flat, kind_curve.is_some())
    };
    let new = read(cov("test_run_sql_q6"));
    assert_eq!(new, (TermSource::Target, Some(4_000), 3_999, false));
    let other = format!("komira//src/csv:csv {COMPILE} ungated/csv.mojoc");
    let other = spec_of_action(&other, ("csv.mojo-compile.ungated.build", KIND));
    let (source, _, flat, kind_curve) = read(other);
    assert_eq!((source, flat, kind_curve), (TermSource::Kind, 3_999, true));
}

/// Asserts a restarted server keeps the target kind class's memory runs: a test compile of
/// `run_sql_tests` with a whole memory series, taught to one server, gives the next server's
/// target kind class a kept run and a coverage compile's own class and target class none. Catches
/// the class's profile learned and never written, which would charge every new coverage compile
/// its kind's curve again after each restart.
#[test]
fn a_restarted_server_keeps_the_target_kind_class_s_memory_runs() {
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
    let points = [vec![2_048; 8], vec![10_240; 67]].concat();
    let run = memory_run_of(&tables, ("cte", tests("test_run_sql_cte")), (8, &points));
    assert!(first.engine().sizes().observe(&run, run_booking()));
    pass(&first, &tables);
    let second = placer();
    assert!(second.load_sizes(&tables.jobs).unwrap().is_some());
    let job = probe(cov("test_run_sql_q6"));
    let now = at(NOW_MS);
    let mut engine = second.engine();
    let sizes = engine.sizes();
    let target_kind = JobSizes::target_kind_key_of(&job).unwrap();
    let curve = sizes.memory_charge_of(&target_kind, 4 * GIB, now).unwrap();
    assert_eq!(curve.mean_charge(0, None).unwrap()[0], 2_048 * MIB);
    let target = JobSizes::target_key_of(&job).unwrap();
    assert!(sizes.memory_charge_of(&target, 4 * GIB, now).is_none());
    assert!(
        sizes
            .memory_charge_of(&JobSizes::key_of(&job), 4 * GIB, now)
            .is_none()
    );
}
