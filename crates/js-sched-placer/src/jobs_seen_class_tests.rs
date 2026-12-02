//! A pass tells its metrics the class of each job it placed ([`PassMetrics::job_placed_as`]),
//! through the wrapper every pass reports through ([`super::Watched`]), on job tables over the
//! in-memory fake.

use std::cell::Cell;
use std::collections::{BTreeMap, BTreeSet};
use std::sync::Mutex;
use std::time::Duration;

use js_jobs::{JobClass, JobId, Needs, NewJob};
use js_registry::Placer;
use js_types::{HostId, ManualClock, Resources, Timestamp};

use crate::engine::Settings;
use crate::engine::jobs::{JobHosts, JobStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, candidate, host, spec_of};
use crate::place::SchedPlacer;

use super::Watched;

/// What a pass told its metrics: the class of each job told with one, and how many were told
/// without.
#[derive(Default)]
struct Told {
    classes: Mutex<Vec<JobClass>>,
    plain: Mutex<usize>,
}

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration) {
        *self.plain.lock().expect("the lock is not poisoned") += 1;
    }

    fn job_placed_as(&self, _: Duration, class: JobClass) {
        let mut classes = self.classes.lock().expect("the lock is not poisoned");
        classes.push(class);
    }

    fn store_write_failed(&self) {}
}

impl JobStarts for Told {
    fn placed(&self, _: &JobId, _: &HostId) {}

    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// Records the job `name` of `class`, booking one core, in `tables`.
fn submit(tables: &Tables, name: &str, class: JobClass) {
    let resources = Resources::new(1000, 1 << 30, 0, None).expect("a valid shape");
    let new = NewJob {
        id: Some(JobId::parse(name).expect("a valid job id")),
        spec: spec_of(Needs::Shape(resources), 600),
        priority: 0,
        client: None,
    };
    tables
        .jobs
        .insert_queued_classed(new, class, None)
        .expect("the job is recorded");
}

/// Asserts that a pass that places a job of each class tells its metrics each job's class, and
/// tells none of them without one. Catches a pass, or the wrapper it reports through, that
/// drops the class (each job then counted as of no class), and one that tells another job's.
#[test]
fn a_pass_tells_its_metrics_the_class_of_each_job_it_placed() {
    let clock = ManualClock::new(Timestamp::from_millis(0));
    let placer = SchedPlacer::new(Settings::default(), clock.clone());
    placer.host_up(&host("a"), &candidate("a", &[]).shape);
    let tables = Tables::new();
    tables.set_ms(1_000);
    submit(&tables, "one-plain", JobClass::Default);
    submit(&tables, "two-check", JobClass::PrCheck);
    submit(&tables, "three-release", JobClass::Release);
    clock.set(Timestamp::from_millis(2_000));
    tables.set_ms(2_000);
    placer.heard(&host("a"), None);
    let offered: BTreeMap<_, _> = [(host("a"), OpenHost::default())].into();
    let hello: BTreeSet<_> = offered.keys().cloned().collect();
    let tainted = BTreeSet::new();
    let hosts = JobHosts {
        open: &offered,
        hello: &hello,
        tainted: &tainted,
        whole: None,
    };
    let told = Told::default();
    let sinks = (&told as &dyn JobStarts, &told as &dyn PassMetrics);
    let placed = placer
        .place_jobs_with(&tables.jobs, &hosts, sinks)
        .expect("the pass reads the tables");
    assert_eq!(placed.len(), 3, "the three jobs were not placed");
    let mut classes = told.classes.into_inner().expect("the lock is not poisoned");
    classes.sort();
    assert_eq!(
        classes,
        [JobClass::Default, JobClass::PrCheck, JobClass::Release]
    );
    assert_eq!(*told.plain.lock().expect("the lock is not poisoned"), 0);
}

/// Asserts that the wrapper a pass reports through passes each placement on to the metrics it
/// wraps as it was told: without a class as such, and with one with that class. Catches a
/// wrapper that drops either kind of call, or turns one into the other.
#[test]
fn the_pass_wrapper_passes_each_placement_on_as_it_was_told() {
    let told = Told::default();
    let watched = Watched {
        metrics: &told,
        failed: Cell::new(false),
    };
    watched.job_placed(Duration::from_secs(1));
    watched.job_placed_as(Duration::from_secs(1), JobClass::PrCheck);
    assert_eq!(*told.plain.lock().expect("the lock is not poisoned"), 1);
    let classes = told.classes.into_inner().expect("the lock is not poisoned");
    assert_eq!(classes, [JobClass::PrCheck]);
}
