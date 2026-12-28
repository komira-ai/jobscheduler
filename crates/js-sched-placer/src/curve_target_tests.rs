//! A build action whose own class has kept no CPU run, on a curve host: its term is read from its
//! target class (its sibling actions, the class its `size-class` label names) before its kind
//! (every target of its `size-fallback` label mixed), as its memory is.
//!
//! The rig is the farm's case on a host of 88 cores. Each Mojo compile sends a history key of its
//! target, kind and output path, so each test binary's compile is a class seen once at most. The
//! kind's runs are 20 library compiles of `json` (20 s at 3 cores), one compile of `komira`, the
//! largest target (1,024 s at 64 cores), and three earlier compiles of `wns`'s test binaries (320
//! s: 8 cores for 40 s, then 2 cores), each of a key of its own; those three are `wns`'s target
//! class. A compile of a new `wns` test binary 100 s old is past every `json` compile, so read by
//! the kind it is charged a weighted mean of `komira` and the `wns` compiles there, many times
//! what it uses, which is what the `wns` compiles used, 2 cores. Past the end of its target's
//! runs, at 320 s, it is read by its kind, where `komira`'s compile alone runs on: one test teaches
//! a `komira` compile that ends with the `wns` compiles, so that nothing is read past them.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{JobRecord, JobSpec};

use super::{LIMIT, NOW_MS, engine_in, live, mode, reading, walk};
use crate::curves::{CurveSettings, TermSource};
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_of, queued_spec, run_booking, series_run_of, spec_of_action};

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The `size-class` label of `wns`'s test binaries' compiles: its target and kind.
const WNS: &str = "wns.mojo-compile.build";

/// The `size-class` label of `json`'s library compiles.
const JSON: &str = "json.mojo-compile.build";

/// The `size-class` label of `komira`'s compile, the largest of the kind.
const KOMIRA: &str = "komira.mojo-compile.build";

/// The history key, the `size-class` label and the `size-fallback` label of an index step, which
/// ends in a second or two.
const INDEX_KEY: &str = "komira//src/json:json graph_index json.graph/files";
const INDEX: &str = "json.index.build";
const INDEX_KIND: &str = "index.build.kind";

/// The history key of `komira`'s compile.
const KOMIRA_KEY: &str = "komira//src/komira:komira mojo_compile komira.mojoc";

/// What a `wns` compile uses after its first 40 s, in millicores: 2 cores.
const WNS_STEADY: u64 = 2_000;

/// What a `wns` compile uses in its first 40 s, in millicores: 8 cores.
const WNS_START: u64 = 8_000;

/// The age of a running compile of a new `wns` test binary at [`NOW_MS`]: 100 s, past every
/// `json` compile (20 s) and inside the `wns` compiles (320 s).
const AGED_MS: u64 = 100_000;

/// How many compiles of new `wns` test binaries run on the host.
const RUNNING: usize = 5;

/// The history key of the compile of `wns`'s test binary `test`.
fn wns_key(test: &str) -> String {
    format!("komira//src/wns:wns mojo_compile tests/readme/bin/{test}")
}

/// The spec of the compile of `wns`'s test binary `test`.
fn wns(test: &str) -> JobSpec {
    spec_of_action(&wns_key(test), (WNS, KIND))
}

/// A `wns` compile, 4 s a point over 320 s: 8 cores (128 sixteenths) for 40 s, then 2 cores.
fn wns_series() -> Vec<u16> {
    [vec![128; 10], vec![32; 70]].concat()
}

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

/// The points of 8 s of `komira`'s compile: 1,024 s.
const KOMIRA_POINTS: usize = 128;

/// The points of 8 s of a `komira` compile that ends with the `wns` compiles: 320 s.
const KOMIRA_WITH_WNS: usize = 40;

/// Teaches `engine` the kind's runs (the module docs): 20 compiles of `json`, one of `komira`
/// (`komira_points` of 8 s at 64 cores) and three of `wns`'s test binaries, each of a key of its
/// own.
fn teach_kind(engine: &mut Engine, tables: &Tables, komira_points: usize) {
    for n in 0..20 {
        let key = format!("komira//src/json:json mojo_compile lib{n}/json.mojoc");
        let spec = spec_of_action(&key, (JSON, KIND));
        teach_run(engine, tables, (&format!("json-{n}"), spec), (&[48; 10], 2));
    }
    let spec = spec_of_action(KOMIRA_KEY, (KOMIRA, KIND));
    let komira = vec![1_024; komira_points];
    teach_run(engine, tables, ("komira-0", spec), (&komira, 8));
    for n in 0..3 {
        let test = format!("old{n}");
        let id = format!("wns-{test}");
        teach_run(engine, tables, (&id, wns(&test)), (&wns_series(), 4));
    }
}

/// The record of the compile of a new `wns` test binary, `id`, whose key has never run.
fn new_wns(tables: &Tables, id: &str) -> JobRecord {
    queued_spec(tables, id, wns(id))
}

/// An engine over host `a`, booked by curve, taught the kind's runs (`komira`'s compile
/// `komira_points` of 8 s), with the compiles of new `wns` test binaries `ages` running on it,
/// each `age` old at [`NOW_MS`] and booked 2 cores.
fn farm(tables: &Tables, ages: &[u64], komira_points: usize) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    teach_kind(&mut engine, tables, komira_points);
    for (n, age) in ages.iter().enumerate() {
        let record = new_wns(tables, &format!("running-{n}"));
        let name = format!("running-{n}");
        live(
            &mut engine,
            "a",
            (&name, 2_000),
            (Some(&record), Some(*age)),
        );
    }
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    engine
}

/// The total of host `a`'s table at `offsets` (milliseconds from [`NOW_MS`]), its curves read
/// afresh.
fn totals(engine: &mut Engine, offsets: &[u64]) -> Vec<u64> {
    engine.book.curves.clear();
    let table = engine.table_of(&host("a"), at(NOW_MS));
    offsets
        .iter()
        .map(|offset| table.total_at(*offset))
        .collect()
}

/// Asserts the farm's case: a host whose five running compiles of new `wns` test binaries, 100 s
/// old, use 2 cores each (its reading over the newest window is 10 cores) takes the compile of
/// another new `wns` test binary. Each running compile is charged what its target's compiles used
/// at its age, 2 cores, and the new one 8 cores for 40 s and 2 cores after: the sum is 18 cores at
/// its fullest on a host of 88. Charged the kind's mean of the long runs at 100 s, where
/// `komira`'s 64 cores weigh in, the five are charged far above the 10 cores the host reads, and
/// once the reading's correction has faded the new compile is refused as `cpu-curve`. The kind's
/// `komira` compile ends with the `wns` compiles, at 320 s, so nothing is read past their end.
/// Catches a CPU term of a new action read from its kind while its target class has runs.
#[test]
fn a_host_whose_new_actions_use_little_takes_another_by_their_targets_curve() {
    let tables = Tables::new();
    let mut engine = farm(&tables, &[AGED_MS; RUNNING], KOMIRA_WITH_WNS);
    let used = WNS_STEADY * RUNNING as u64;
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, used)), at(NOW_MS));
    let queued = new_wns(&tables, "queued");
    let (placed, waiting) = walk(&mut engine, std::slice::from_ref(&queued), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(queued.id.clone(), host("a"))]));
    assert_eq!(waiting, Vec::new());
    let peak = engine.curve_view().unwrap().host_peaks[&host("a")];
    assert_eq!(peak, used + WNS_START, "within the {LIMIT} m of the host");
}

/// Asserts that the sum of a host's running compiles of new `wns` test binaries is, now and 60 s
/// ahead, what their target's recorded compiles used at those ages, to the millicore (every point
/// of those runs is a whole number of millicores): one compile 10 s old and four 100 s old are
/// 8 + 4 x 2 = 16 cores now, and 5 x 2 = 10 cores 60 s ahead, when the young one is 70 s old.
/// Past the end of their target's runs, at 320 s, each is read by its kind, where `komira`'s
/// compile alone runs on, at 64 cores: 290 s ahead the young one (300 s old) is 2 cores and the
/// four aged ones (390 s old) 4 x 64 cores, and 310 s ahead, when the young one is 320 s old, all
/// five are 5 x 64 cores. Read by the kind at their ages, the four aged compiles alone are about 70
/// cores at the first two offsets. Catches a CPU term of a new action read from its kind while its
/// target class has runs, and a term that ends with its target's runs, though once that old the
/// job is read by its kind.
#[test]
fn the_sum_60_s_ahead_is_what_the_targets_recorded_runs_used_at_the_jobs_ages() {
    let tables = Tables::new();
    let ages = [10_000, AGED_MS, AGED_MS, AGED_MS, AGED_MS];
    let mut engine = farm(&tables, &ages, KOMIRA_POINTS);
    let now = WNS_START + 4 * WNS_STEADY;
    let ahead = 5 * WNS_STEADY;
    let komira = 64_000;
    assert_eq!(
        totals(&mut engine, &[0, 60_000, 290_000, 310_000]),
        vec![now, ahead, WNS_STEADY + 4 * komira, 5 * komira]
    );
}

/// Asserts what the view says host `a`'s running jobs' CPU terms add up to, by the history each is
/// read from, now and 60 s ahead: a compile of `komira` 100 s old is read by its own class (64
/// cores at both offsets); a compile of a new `wns` test binary 100 s old by its target (2 cores);
/// a compile of a target that has never run, 400 s old, by the kind, past every `wns` compile,
/// where `komira`'s alone runs (64 cores); a job of a class no run has taught, which names no
/// target or kind, by its flat figure for 62 s (its client's median of the runs' means, 2,999
/// millicores: a `json` compile's 60 s of CPU over the wall the rig's record measures, a few
/// milliseconds over its 20 s, at both offsets, 60 s being within the 62); and a job whose record is not read by its flat
/// booking for its life (1.5 cores). Catches a term counted under another history than the one
/// it is read from, and a source left out of the view.
#[test]
fn the_view_adds_up_a_curve_hosts_cpu_terms_by_the_history_each_is_read_from() {
    let tables = Tables::new();
    let mut engine = farm(&tables, &[AGED_MS], KOMIRA_POINTS);
    let own = queued_spec(&tables, "own", spec_of_action(KOMIRA_KEY, (KOMIRA, KIND)));
    live(
        &mut engine,
        "a",
        ("own", 2_000),
        (Some(&own), Some(AGED_MS)),
    );
    let key = "komira//src/new:new mojo_compile tests/first/first";
    let stranger = spec_of_action(key, ("new.mojo-compile.build", KIND));
    let stranger = queued_spec(&tables, "stranger", stranger);
    live(
        &mut engine,
        "a",
        ("stranger", 2_000),
        (Some(&stranger), Some(400_000)),
    );
    let cold = queued_of(&tables, "cold", "cold");
    live(
        &mut engine,
        "a",
        ("cold", 2_000),
        (Some(&cold), Some(AGED_MS)),
    );
    live(&mut engine, "a", ("unread", 1_500), (None, Some(AGED_MS)));
    let (placed, waiting) = walk(&mut engine, &[], (&["a"], NOW_MS));
    assert_eq!((placed, waiting), (BTreeMap::new(), Vec::new()));
    let expected = BTreeMap::from([
        (TermSource::Class, [64_000, 64_000]),
        (TermSource::Target, [WNS_STEADY, WNS_STEADY]),
        (TermSource::Kind, [64_000, 64_000]),
        (TermSource::Flat, [2_999, 2_999]),
        (TermSource::Named, [1_500, 1_500]),
    ]);
    let view = engine.curve_view().unwrap();
    assert_eq!(view.host_terms, BTreeMap::from([(host("a"), expected)]));
}

/// A run of an index step that ended inside a second: 1.3 s at one core, as its agent sends it (two
/// points of one second, the last the mean over the 0.3 s it covers) with its exact CPU time.
fn index_run(tables: &Tables, id: &str) -> JobRecord {
    let spec = spec_of_action(INDEX_KEY, (INDEX, INDEX_KIND));
    let mut job = series_run_of(tables, (id, spec), (&[16, 16], 1));
    let result = job.result.as_mut().unwrap();
    result.cpu_series.as_mut().unwrap().run_usec = 1_300_000;
    result.usage.as_mut().unwrap().cpu_time = Duration::from_micros(1_300_000);
    job
}

/// Asserts that jobs of a class whose every run lasted 1.3 s are in their host's sum for as long as
/// those runs lasted: twenty of them placed and not started are 20 cores now and nothing 10 s
/// ahead, though another index step, of a kind of its own, used 4 cores for a minute.
#[test]
fn a_class_of_runs_that_end_inside_a_second_fills_its_host_no_longer_than_they_ran() {
    let tables = Tables::new();
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    let long = spec_of_action("other index", ("other.index.build", "other.index.kind"));
    teach_run(&mut engine, &tables, ("long", long), (&[64; 60], 1));
    for n in 0..3 {
        let job = index_run(&tables, &format!("index-{n}"));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
    for n in 0..20 {
        let name = format!("placed-{n}");
        let spec = spec_of_action(INDEX_KEY, (INDEX, INDEX_KIND));
        let record = queued_spec(&tables, &name, spec);
        live(&mut engine, "a", (&name, 1_000), (Some(&record), None));
    }
    let bounds = crate::sizes::bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    assert_eq!(totals(&mut engine, &[0, 10_000]), vec![20_000, 0]);
}
