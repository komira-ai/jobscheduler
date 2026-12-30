//! The bound on the bytes the profiles hold: what a class counts, which classes go once the
//! profiles pass it, and that a flood of classes of one run inside it evicts nothing.
//! `sizes_profile_budget_tests.rs` holds the tests of the budget a server sets and of the
//! background release.

use std::collections::BTreeSet;

use js_jobs::JobRecord;
use js_sizing::{Basis, CHECK_RUNS, Instance, Key, MAX_RUNS, PlatformClass, RunSeries, Shape};
use js_types::MemorySeries;

use super::super::tests::{bk, class, cpu_series, memory_series, run_with, sizes_with};
use super::super::{ClassProfile, Profiles};
use super::{Classes, ProfileBudget, class_bytes};
use crate::engine::rig::Tables;
use crate::sizes::{Curves, JobSizes};

/// The key of the class of hash `n`.
fn key(n: u64) -> Key {
    Key::new(
        Instance::new("kbf"),
        PlatformClass::new("linux/x86_64"),
        Basis::Cgroup,
        Shape(n),
        None,
    )
}

/// A class that has learned nothing and whose last run ended at `ended_ms`.
fn ended(ended_ms: u64) -> ClassProfile {
    let mut class = ClassProfile::new();
    class.last_ended_ms = ended_ms;
    class
}

/// The hashes of the classes `classes` holds, in key order.
fn held(classes: &Classes) -> Vec<u64> {
    classes.map.keys().map(|key| key.shape().0).collect()
}

/// Asserts that `classes` counts the sum of its classes' bytes, holds no more than its bound,
/// and indexes each class it holds once, by the end of its last run.
fn assert_counted(classes: &Classes, at: &str) {
    let sum: usize = classes
        .map
        .iter()
        .map(|(key, class)| class_bytes(key, class))
        .sum();
    assert_eq!(classes.bytes(), sum, "{at}");
    assert!(classes.bytes() <= classes.bound, "{at}");
    let indexed: BTreeSet<(u64, Key)> = classes
        .map
        .iter()
        .map(|(key, class)| (class.last_ended_ms, key.clone()))
        .collect();
    assert_eq!(classes.by_end, indexed, "{at}");
}

/// Asserts the order classes go in once the bytes pass the bound, for a bound of three classes:
/// a fourth drops the class whose last run ended earliest, the smaller key of two that ended at
/// once; a class whose own last run ended before every other's is dropped as it is put; a class
/// taught a later run is no longer the earliest; and a bound below one class holds none.
/// Catches an eviction by key or by the order classes were made, one that spares the class
/// being put whatever its end, and one that reads a stale end from the index.
#[test]
fn the_classes_whose_last_run_ended_earliest_go_once_past_the_bound() {
    let one = class_bytes(&key(0), &ended(0));
    let mut classes = Classes::with_bound(3 * one);
    for (n, end) in [(5, 10), (1, 10), (7, 20)] {
        classes.put(key(n), ended(end));
        assert_counted(&classes, "filling");
    }
    assert_eq!(held(&classes), [1, 5, 7]);
    classes.put(key(9), ended(30));
    assert_eq!(held(&classes), [5, 7, 9], "the tie at 10: the smaller key");
    classes.put(key(2), ended(5));
    assert_eq!(
        held(&classes),
        [5, 7, 9],
        "the class put, its run the earliest"
    );
    let mut five = classes.take(&key(5)).expect("held");
    five.last_ended_ms = 40;
    classes.put(key(5), five);
    classes.put(key(3), ended(35));
    assert_eq!(
        held(&classes),
        [3, 5, 9],
        "7 ended earliest once 5 ran again"
    );
    assert_counted(&classes, "after the evictions");
    assert!(classes.take(&key(7)).is_none());
    let mut none = Classes::with_bound(one - 1);
    none.put(key(1), ended(1));
    assert_eq!((none.len(), none.bytes()), (0, 0));
}

/// Asserts that, as the history learns, the profiles' bytes are the sum of their classes' bytes
/// and stay under their bound after every run: forty classes whose runs carry CPU and memory
/// series of 10 s to 128 s (so from 5 slots to all 64), some failed, under a bound of 256 KiB
/// that holds only part of them. Catches a class whose growth is not counted (a run learned
/// after its bytes were counted), a failed run that changes a window uncounted, and a bound
/// passed by the class just taught; and that a copy of the profiles (a teaching starts from one)
/// counts its own bytes, so taking every class out of it leaves none. Catches a copy that keeps
/// the original's count while its buffers hold less, which then evicts classes early.
#[test]
fn the_bound_holds_after_every_run_and_counts_every_class() {
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    let bound = 256 << 10;
    sizes.profiles.as_mut().expect("kept").classes = Classes::with_bound(bound);
    let mut dropped = false;
    for at in 0..1200u32 {
        let n = at * 7 % 40;
        let before = held(&sizes.profiles.as_ref().expect("kept").classes);
        let secs = 10 + (at * 37 % 119) as usize;
        let cpu = vec![16 + (at % 5) as u16; secs];
        let memory = vec![512 + at % 100; secs];
        let code = i32::from(at % 9 == 0);
        let series = (
            Some(cpu_series(&cpu, false)),
            Some(memory_series(&memory, false)),
        );
        let job = run_with(
            &tables,
            (&format!("j{at:04}"), &format!("c{n}")),
            code,
            series,
            |_| {},
        );
        let _ = sizes.observe(&job, bk());
        let classes = &sizes.profiles.as_ref().expect("kept").classes;
        assert_counted(classes, &format!("run {at}"));
        let after = held(classes);
        dropped |= before.iter().any(|class| !after.contains(class));
    }
    assert!(dropped, "the bound dropped classes");
    let classes = &sizes.profiles.as_ref().expect("kept").classes;
    assert!(classes.bytes() > bound / 2, "{}", classes.bytes());
    let copy = classes.clone();
    assert_counted(&copy, "a copy");
    let mut emptied = copy.clone();
    for key in copy.map.keys() {
        emptied.take(key);
    }
    assert_eq!((emptied.len(), emptied.bytes()), (0, 0));
}

/// Asserts that a mature class keeps its profiles while a flood of classes of one run each comes
/// after it, as long as they all fit the bound (the 256 MiB budget of a server of a 1 GiB memory
/// limit): a class taught 70 runs of 128 s (CPU and
/// memory), then 17,000 other classes taught one run of 10 s (more than the 16,384 classes the
/// profiles were once held to), through the path a run's check takes ([`Profiles::learn`]), and
/// the mature class still keeps its 64 runs, with every class kept and the bytes under the
/// bound. Catches a bound by the number of classes, which drops the mature class, whose last run
/// is the earliest.
#[test]
fn a_mature_class_outlives_a_flood_of_one_run_classes_that_fits_the_bound() {
    let mut profiles = Profiles::default();
    profiles.set_budget(ProfileBudget::of_memory_limit(1 << 30, 90));
    let teach = |profiles: &mut Profiles, n: u64, ended_ms: u64, points: &[u32]| {
        let series = RunSeries {
            granularity_secs: 1,
            points,
            run_usec: points.len() as u64 * 1_000_000,
        };
        profiles.learn(key(n), ended_ms, |class| {
            class.cpu.check_and_learn(series, ended_ms, true);
            class.memory.check_and_learn(series, ended_ms, true);
        });
    };
    for at in 0..70 {
        teach(&mut profiles, 0, at, &[16; 128]);
    }
    for at in 0..17_000 {
        teach(&mut profiles, at + 1, 1_000 + at, &[16; 10]);
    }
    let classes = &profiles.classes;
    assert_eq!(classes.len(), 17_001);
    assert!(classes.bytes() <= 256 << 20);
    assert_eq!(classes.bound, 256 << 20);
    assert_counted(classes, "after the flood");
    let mature = classes.get(&key(0)).expect("the mature class is kept");
    assert_eq!(
        (mature.cpu.runs(), mature.memory.runs()),
        (MAX_RUNS, MAX_RUNS)
    );
}

/// A budget of 256 MiB (a quarter of a server's 1 GiB memory limit) and what a class holds against
/// it: a class whose CPU and memory
/// profiles each keep 64 runs of 128 s or more holds under 117 KB (116,114 bytes), the 128-point
/// series of its 64 runs of each resource (65,536 bytes of points and 6,144 of runs) included, where
/// its profiles alone held under 45 KB; one whose 64 runs last past 1888 s, so that its memory spans
/// hold all 56 spans of each run, holds under 132 KB (131,730 bytes), so the budget holds at least
/// 2,000 such classes; a class of one run of 42 s holds under 2.3 KB. The class sizes and the count are
/// what the series raise them to: before a class kept its runs' series they were 45 KB, 61 KB, 4,400
/// classes and 1.5 KB. Catches a class size that no longer matches the numbers the docs give for
/// it, memory spans left out of what a class holds, and series left out of it.
#[test]
fn a_budget_of_256_mib_holds_2000_classes_at_the_most_a_class_holds() {
    let budget = ProfileBudget::of_memory_limit(1 << 30, 90).bytes();
    assert_eq!(budget, Some(256 << 20));
    let budget = 256usize << 20;
    let tables = Tables::new();
    let mut sizes = sizes_with(Curves::Shadow);
    let both = |id: &str, class: &str, secs: usize| {
        let series = (
            Some(cpu_series(&vec![16; secs], false)),
            Some(memory_series(&vec![512; secs], false)),
        );
        run_with(&tables, (id, class), 0, series, |_| {})
    };
    let jobs: Vec<JobRecord> = (0..100)
        .map(|at| both(&format!("f{at:03}"), "full", 128))
        .collect();
    let longest_run = |id: &str| {
        let memory = MemorySeries::new(16, vec![512; 125], 2_000_000_000, false);
        let series = (Some(cpu_series(&[16; 128], false)), memory);
        run_with(&tables, (id, "longest"), 0, series, |_| {})
    };
    let longest: Vec<JobRecord> = (0..100)
        .map(|at| longest_run(&format!("l{at:03}")))
        .collect();
    for job in jobs.iter().chain(&longest) {
        let _ = sizes.observe(job, bk());
    }
    let one = both("one", "one", 42);
    let _ = sizes.observe(&one, bk());
    let full = class(&sizes, &jobs[0]);
    assert_eq!((full.cpu.runs(), full.memory.runs()), (MAX_RUNS, MAX_RUNS));
    assert_eq!(full.series.runs(), CHECK_RUNS);
    let most = class(&sizes, &longest[0]);
    assert_eq!(most.memory_spans.len(), MAX_RUNS);
    let bytes = |job: &JobRecord| class_bytes(&JobSizes::key_of(job), class(&sizes, job));
    assert!(bytes(&jobs[0]) < 117_000, "{}", bytes(&jobs[0]));
    assert!(bytes(&longest[0]) < 132_000, "{}", bytes(&longest[0]));
    // Its spans' 64 runs of 56 spans of 4 bytes are 14,336 bytes more than the 128 s class's, less
    // the 768 its memory series hold fewer (125 points of 4 bytes a run, not 128).
    assert!(bytes(&longest[0]) > bytes(&jobs[0]) + 13_000);
    assert!(budget / bytes(&longest[0]) >= 2_000);
    assert!(bytes(&one) < 2_300, "{}", bytes(&one));
}

#[path = "sizes_profile_use_tests.rs"]
mod in_use;
