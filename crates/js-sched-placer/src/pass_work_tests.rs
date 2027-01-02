//! The work of a pass over the queued jobs, counted on a fixed input ([`super::take`]): two passes
//! at one farm time over runs of two classes that each kept CPU and memory runs, waiting for host
//! `a`, which is offered too little memory for any of them, so both passes walk every run and
//! place none. The second pass is offered 1 MiB less than the first, so it walks the whole queue
//! again rather than resuming the first (`crate::engine`'s `jobs_resume`).

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_jobs::{Capacity, JobId};
use js_types::{HostId, ManualClock, Timestamp};

use super::PassWork;
use crate::engine::Settings;
use crate::engine::jobs::{JobHosts, JobStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{queued_of, teach_both};

/// The farm time of the passes, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// A sink that ignores whatever a pass tells it.
struct Silent;

impl PassMetrics for Silent {
    fn job_placed(&self, _: Duration) {}
    fn store_write_failed(&self) {}
}

impl JobStarts for Silent {
    fn placed(&self, _: &JobId, _: &HostId) {}
    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// One pass of `placer` over `tables`, with host `a` open and offered 88 cores and `memory_mib`
/// MiB of memory: the jobs it placed.
fn pass(placer: &SchedPlacer, tables: &Tables, memory_mib: u64) -> Vec<JobId> {
    let capacity = Capacity {
        cpu_millis: 88_000,
        memory_bytes: memory_mib * MIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(host("a"), offer)]);
    let none = BTreeSet::new();
    let hosts = JobHosts {
        open: &open,
        hello: &none,
        tainted: &none,
        whole: None,
    };
    placer
        .place_jobs_with(&tables.jobs, &hosts, (&Silent, &Silent))
        .unwrap()
}

/// What the first and the second of two passes did at [`NOW_MS`] over `waiting` runs of each of
/// the classes `fall` and `rise`, each taught 24 runs of 60 s with both series (`fall` at a core
/// and 512 MiB, `rise` at two cores and 1 GiB).
fn two_passes(waiting: usize) -> (PassWork, PassWork) {
    let tables = Tables::new();
    tables.set_ms(NOW_MS);
    let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
    let settings = Settings {
        curves: Curves::On,
        ..Settings::default()
    };
    let placer = SchedPlacer::new(settings, clock);
    let shape = capped_shape(88_000, 256 * GIB);
    placer.engine().host_up(&host("a"), &shape, at(NOW_MS));
    let taught = [("fall", 16, 512), ("rise", 32, 1_024)];
    for (class, cpu, memory) in taught {
        teach_both(
            placer.engine().sizes(),
            &tables,
            (class, 24),
            (cpu, memory, 60),
        );
    }
    for at in 1..=waiting {
        queued_of(&tables, &format!("fall-next-{at}"), "fall");
        queued_of(&tables, &format!("rise-next-{at}"), "rise");
    }
    let _ = super::take();
    assert_eq!(pass(&placer, &tables, 64), Vec::<JobId>::new());
    let first = super::take();
    assert_eq!(pass(&placer, &tables, 63), Vec::<JobId>::new());
    (first, super::take())
}

/// How many of `what` `work` counts, 0 when it counts none.
fn count(work: &PassWork, what: &str) -> u64 {
    work.counts.get(what).copied().unwrap_or(0)
}

/// Asserts that a pass over the same waiting runs at the same farm time makes none of their
/// classes' curves again: the first pass makes each class's curves, the second sizes every run
/// again and reads each curve the first made, their classes' profiles and their runs' weights
/// being as they were.
/// Catches a pass that makes every class's curves again at each walk.
#[test]
fn a_second_pass_at_one_time_makes_no_class_curve_again() {
    let (first, second) = two_passes(8);
    assert_eq!(count(&first, "walk.size.shaped"), 16);
    assert_eq!(count(&second, "walk.size.shaped"), 16);
    assert!(count(&first, "class_curve.made") > 0);
    assert_eq!(count(&second, "class_curve.made"), 0);
}

/// Asserts that the readings of class curves a pass makes do not grow with the runs waiting in a
/// class: a pass over 4 runs of each of two classes and one over 32 of each read as many, each
/// run of a class reading its class's curves as every other one does.
/// Catches a pass that reads the curves again for each waiting run.
#[test]
fn the_curve_readings_of_a_pass_do_not_grow_with_the_runs_waiting_in_a_class() {
    let (few_first, few) = two_passes(4);
    let (many_first, many) = two_passes(32);
    assert_eq!(count(&many, "walk.size.shaped"), 64);
    assert!(count(&few, "ahead.read") > 0);
    assert_eq!(count(&many, "ahead.read"), count(&few, "ahead.read"));
    assert_eq!(
        count(&many_first, "ahead.read"),
        count(&few_first, "ahead.read")
    );
}

/// Asserts what a breakdown reads of a phase: each run of a timed phase is counted and timed, and a
/// count of items is counted and has no time; what was taken is gone from the thread's work.
/// Catches a count that reads as a timed phase, and work that stays after it is taken.
#[test]
fn a_timed_phase_has_a_time_and_a_count_of_items_has_none() {
    let _ = super::take();
    let out = timed!("phase", 7);
    let mut ran = 0;
    timed!("phase"; ran += 1);
    counted!("items", 5);
    let work = super::take();
    assert_eq!((out, ran), (7, 1));
    assert_eq!(count(&work, "phase"), 2);
    assert!(work.nanos.contains_key("phase"));
    assert_eq!(count(&work, "items"), 5);
    assert!(!work.nanos.contains_key("items"));
    assert_eq!(super::take(), PassWork::default());
}
