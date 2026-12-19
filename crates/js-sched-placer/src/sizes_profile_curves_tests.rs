//! The series a class keeps beside its profiles ([`ClassProfile`]'s `cpu_curves` and
//! `memory_curves`): learned with each run the profile learns, as the profile learns it, and
//! counted in the class's bytes. The job tables on the in-memory fake, every clock the test's.

use std::collections::BTreeMap;

use js_sizing::{ClassCurve, Key, RunCurves, StoredRunCurves, TailSpans};
use js_types::sched::usage::NodeLoad;

use super::tests::{bk, class, cpu_series, run_with, sizes_with};
use super::{ClassProfile, Curves, Profiles};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::JobSizes;
use crate::sizes::curve_rig::{memory_run_at, queued_of, series_run, teach_both};

/// The cores of the host of the tests, in millicores.
const CORES: u64 = 88_000;

/// The curve of `class`'s CPU runs at age 0, as the host sum reads it: its period in seconds and
/// its points in millicores.
fn cpu_curve_of(class: &ClassProfile) -> (u16, Vec<u64>) {
    let spans = TailSpans::default();
    let curve = ClassCurve::of(&class.cpu, &class.cpu_curves, &spans, 0).expect("a kept run");
    (curve.period_secs(), curve.at(0).unwrap().values().to_vec())
}

/// Asserts that a class keeps the series of each run its profiles learn, for both resources, in
/// step with them: three runs of 20 s that used a core and 1 GiB leave three CPU series and three
/// memory series beside three runs of each profile, and the class's curves read them as the agent
/// sent them: CPU in two-second points (the agent's granularity) of 1000 millicores, ten of them,
/// and memory in one-second points of 1 GiB, twenty. Catches a class that keeps no series, one
/// that keeps them for one resource only, and a curve read at another period than its runs'.
#[test]
fn a_class_keeps_the_series_of_each_run_its_profiles_learn() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    teach_both(&mut sizes, &tables, ("both", 3), (16, 1024, 20));
    let class = class(&sizes, &queued_of(&tables, "next", "both"));
    assert_eq!(
        (
            class.cpu.runs(),
            class.cpu_curves.len(),
            class.memory.runs(),
            class.memory_curves.len()
        ),
        (3, 3, 3, 3)
    );
    assert_eq!(cpu_curve_of(class), (2, vec![1_000; 10]));
    let spans = &class.memory_spans;
    let memory = ClassCurve::of(&class.memory, &class.memory_curves, spans, 0).unwrap();
    let gib = 1 << 30;
    assert_eq!(memory.period_secs(), 1);
    assert_eq!(memory.at(0).unwrap().values(), vec![gib; 20]);
}

/// Asserts that a run the CPU profile does not learn leaves no series either, and one it learns
/// leaves its own: three steady runs of a core, then a run slowed by contention that used less
/// (not learned: a slowed run may only raise its class), then one that used more (learned). The
/// class has three, three, then four series, as many as its profile has runs. Catches a series
/// kept for a run the profile dropped, which would put a run in the class's curve that its
/// profile does not weigh.
#[test]
fn a_run_the_profile_does_not_learn_leaves_no_series() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    let contended = |output: &mut js_jobs::Output| {
        output.usage.as_mut().unwrap().cpu_pressure_some = Some(std::time::Duration::from_secs(5));
    };
    let cpu = |points: &[u16]| (Some(cpu_series(points, false)), None);
    let steady: Vec<_> = (0..3)
        .map(|at| run_with(&tables, (&format!("c{at}"), "c"), 0, cpu(&[16; 10]), |_| {}))
        .collect();
    steady
        .iter()
        .for_each(|job| sizes.freed_run(job.clone(), bk()));
    let counts = |sizes: &JobSizes| {
        let class = class(sizes, &steady[0]);
        (class.cpu.runs(), class.cpu_curves.len())
    };
    assert_eq!(counts(&sizes), (3, 3));
    let slow = run_with(&tables, ("c3", "c"), 0, cpu(&[8; 10]), contended);
    sizes.freed_run(slow, bk());
    assert_eq!(counts(&sizes), (3, 3));
    let high = run_with(&tables, ("c4", "c"), 0, cpu(&[32; 10]), contended);
    sizes.freed_run(high, bk());
    assert_eq!(counts(&sizes), (4, 4));
}

/// Asserts that a class keeps the series its profile learned, the one of the run as it would
/// have run with room for it, when its host squeezed the run: a run of 600 s at 8 cores (128
/// sixteenths, 75 points of 8 s) on a host whose readings show 110 cores demanded of its 88 (88
/// busy, some task waiting a quarter of the time) is kept as 10 cores for 480 s (60 points of
/// 8 s), and the same run on a host the server never heard as it recorded: 75 points of 8 cores.
/// Catches a series kept as the host recorded it beside a profile that learned another, and a
/// squeeze taken out of the profile alone.
#[test]
fn a_run_its_host_squeezed_leaves_the_series_its_profile_learned() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    let squeezed = series_run(&tables, ("r", "squeezed"), (&[128; 75], 8));
    let end = crate::sizes::millis(
        squeezed
            .result
            .as_ref()
            .unwrap()
            .timing
            .ended_at
            .as_duration(),
    );
    let load = |seq: u64, mono_usec: u64, cpu_usage_usec: u64, waited: u64| NodeLoad {
        seq,
        mono_usec,
        cpu_usage_usec,
        cpu_pressure_some_total_usec: waited,
        ..NodeLoad::default()
    };
    let over_ms = 600_000;
    sizes.host_read(
        &host("a"),
        &load(1, 1_000_000, 0, 1_000),
        CORES,
        at(end - over_ms),
    );
    let busy = CORES * over_ms;
    let after = load(2, 1_000_000 + over_ms * 1_000, busy, 1_000 + over_ms * 250);
    sizes.host_read(&host("a"), &after, CORES, at(end));
    sizes.freed_run(squeezed.clone(), bk());
    let unheard = series_run(&tables, ("q", "unheard"), (&[128; 75], 8));
    sizes.freed_run(unheard.clone(), bk());
    assert_eq!(
        cpu_curve_of(class(&sizes, &squeezed)),
        (8, vec![10_000; 60])
    );
    assert_eq!(cpu_curve_of(class(&sizes, &unheard)), (8, vec![8_000; 75]));
}

/// Asserts that the bytes a class counts include its series: a class that learned the same runs
/// counts more bytes with their series than a class with the series dropped, by the series' own
/// buffers (the runs' points by their capacity and the buffers of the runs), and a class's bytes
/// are what its two profiles' and series' buffers sum to beside the rest. Catches a bound that
/// leaves the series out, which would let the classes hold more than their bound.
#[test]
fn a_class_counts_the_bytes_of_its_series() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    teach_both(&mut sizes, &tables, ("both", 3), (16, 1024, 20));
    let job = queued_of(&tables, "next", "both");
    let held = class(&sizes, &job).clone();
    let key = JobSizes::key_of(&job);
    let bare = ClassProfile {
        cpu_curves: Default::default(),
        memory_curves: Default::default(),
        ..held.clone()
    };
    let series = held.cpu_curves.heap_bytes() + held.memory_curves.heap_bytes();
    assert!(series >= 3 * (10 + 20) * 4, "{series}");
    let counted = |class: &ClassProfile| super::bound::class_bytes(&key, class);
    assert_eq!(counted(&held) - counted(&bare), series);
}

/// Asserts that a load of the series a server kept completes each class from its profiles, once
/// every row is read: a class given the series it kept keeps them; a class given none has its
/// series converted from its profiles (its CPU as the agent sent it, its memory as the two-second
/// slots its profile keeps: ten points of 1 GiB where the run recorded twenty); a row of a key that
/// is no class's is left out and named. Catches a class left with no series, a row given to a class
/// it is not of, and a conversion of a class that kept its series.
#[test]
fn settling_the_series_completes_each_class_and_names_the_rows_of_none() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    for name in ["kept", "bare"] {
        teach_both(&mut sizes, &tables, (name, 3), (16, 1024, 20));
    }
    let kept_key = JobSizes::key_of(&queued_of(&tables, "k", "kept"));
    let bare_key = JobSizes::key_of(&queued_of(&tables, "b", "bare"));
    let held = class(&sizes, &queued_of(&tables, "n", "kept")).stored_curves();
    // The profiles as a server loads them: no series kept yet.
    let mut profiles = sizes.profiles.clone().unwrap();
    for key in [&kept_key, &bare_key] {
        let mut class = profiles.classes.take(key).unwrap();
        class.cpu_curves = RunCurves::default();
        class.memory_curves = RunCurves::default();
        profiles.classes.put(key.clone(), class);
    }
    let orphan = JobSizes::key_of(&queued_of(&tables, "o", "orphan"));
    let rows = BTreeMap::from([
        (kept_key.clone(), held.clone()),
        (orphan.clone(), StoredRunCurves::default()),
    ]);
    let settled = profiles.settle_curves(rows);
    assert_eq!(settled.kept, [kept_key.clone()].into());
    assert_eq!(settled.converted, [bare_key.clone()].into());
    assert_eq!(settled.orphans, [orphan].into());
    assert_eq!(profiles.get(&kept_key).unwrap().stored_curves(), held);
    let bare = profiles.get(&bare_key).unwrap();
    assert_eq!(cpu_curve_of(bare), (2, vec![1_000; 10]));
    assert_eq!(bare.cpu_curves.len(), 3);
    let spans = &bare.memory_spans;
    let memory = ClassCurve::of(&bare.memory, &bare.memory_curves, spans, 0).unwrap();
    assert_eq!(memory.period_secs(), 2);
    assert_eq!(memory.at(0).unwrap().values(), vec![1 << 30; 10]);
}

/// Asserts that settling the series skips a class the bound drops while the others are put back:
/// two classes that fill their bound, whose first in key order ended later than the second;
/// settling gives the first its converted series, which no longer fit the bound, so the second,
/// which ended earlier, is dropped before its turn. Catches a settle that fails on a class that is
/// no longer held.
#[test]
fn settling_the_series_skips_a_class_the_bound_dropped() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    for name in ["a", "b"] {
        teach_both(&mut sizes, &tables, (name, 1), (16, 1024, 20));
    }
    let mut profiles = sizes.profiles.clone().unwrap();
    let keys: Vec<Key> = profiles.keys().cloned().collect();
    assert_eq!(keys.len(), 2);
    for (key, ended_ms) in keys.iter().zip([2, 1]) {
        let mut class = profiles.classes.take(key).unwrap();
        class.cpu_curves = RunCurves::default();
        class.memory_curves = RunCurves::default();
        class.last_ended_ms = ended_ms;
        profiles.classes.put(key.clone(), class);
    }
    profiles.classes.set_bound(profiles.classes.bytes());
    let settled = profiles.settle_curves(BTreeMap::new());
    assert_eq!(settled.converted, [keys[0].clone()].into());
    assert_eq!(
        profiles.keys().cloned().collect::<Vec<_>>(),
        [keys[0].clone()]
    );
}

/// Teaches `sizes` the runs `runs` of the class `tail`, each of 200 s at two seconds a point: 1,024
/// MiB to the 128th second, 2,048 MiB to the 168th, then 4,096 MiB.
fn teach_tail(sizes: &mut JobSizes, tables: &Tables, runs: std::ops::Range<usize>) {
    let points = [vec![1_024; 64], vec![2_048; 20], vec![4_096; 16]].concat();
    for at in runs {
        let id = format!("tail-{at}");
        let job = memory_run_at(tables, (&id, "tail"), (2, &points));
        assert!(sizes.observe(&job, bk()), "{id}");
    }
}

/// Asserts that a row's series are completed run by run when it holds not the runs the profiles
/// keep: a class of three memory runs of 200 s whose row holds the first two (as the agent
/// recorded them, to the second) keeps those two, has the third converted (its part after 128 s
/// read from the class's spans, not as the agent recorded it) and is named converted, and the
/// series settle as they are when the row holds the three; and a row of three runs of a class whose
/// profiles keep two has the third dropped, which is named converted too. Catches a run the row
/// lacks that is left out of the class, every run of the class converted though the row held two,
/// and a run the profiles dropped that stays in its series.
#[test]
fn settling_the_series_converts_only_the_runs_a_row_lacks_and_drops_those_the_profiles_lost() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    teach_tail(&mut sizes, &tables, 0..2);
    let next = queued_of(&tables, "next", "tail");
    let key = JobSizes::key_of(&next);
    let two = class(&sizes, &next).stored_curves();
    let of_two = sizes.profiles.clone().unwrap();
    teach_tail(&mut sizes, &tables, 2..3);
    let full = class(&sizes, &next).stored_curves();
    assert_eq!((two.memory.len(), full.memory.len()), (2, 3));
    let mut bare = sizes.profiles.clone().unwrap();
    assert_eq!(bare.settle_curves(BTreeMap::new()).converted.len(), 1);
    let all_converted = bare.get(&key).unwrap().stored_curves();
    let mut profiles = sizes.profiles.clone().unwrap();
    let settled = profiles.settle_curves(BTreeMap::from([(key.clone(), two)]));
    assert_eq!(settled.kept, [key.clone()].into());
    assert_eq!(settled.converted, [key.clone()].into());
    let completed = profiles.get(&key).unwrap().stored_curves();
    assert_eq!(completed.memory.len(), 3);
    assert_ne!(completed.memory, full.memory, "the third is converted");
    assert_ne!(
        completed.memory, all_converted.memory,
        "the first two are kept"
    );
    let rows = BTreeMap::from([(key.clone(), completed)]);
    let again = profiles.settle_curves(rows);
    assert_eq!((again.kept.len(), again.converted.len()), (1, 0));
    let mut fewer = of_two.clone();
    let settled = fewer.settle_curves(BTreeMap::from([(key.clone(), full)]));
    assert_eq!(settled.converted, [key.clone()].into());
    let first_two = class_of(&of_two, &key).stored_curves();
    assert_eq!(fewer.get(&key).unwrap().stored_curves(), first_two);
}

/// The class `key` of `profiles`.
fn class_of<'p>(profiles: &'p Profiles, key: &Key) -> &'p ClassProfile {
    profiles.get(key).expect("the class is held")
}
