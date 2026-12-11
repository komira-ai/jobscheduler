//! The open files a job that asks for none is charged from its class's runs
//! ([`LearnedOpenFiles`]): the job tables on the in-memory fake, every clock the test's.

use std::collections::BTreeMap;

use js_caps::HostOpenFiles;
use js_jobs::{
    Booked, EndReason, JobEnd, JobId, JobRecord, JobState, Needs, NewJob, Output, ResourceUsage,
};
use js_types::{Labels, MAX_OPEN_FILES, MIN_OPEN_FILES, Resources};

use super::{LearnedOpenFiles, RUNS_KEPT, bounds_of};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, host, spec_of};
use crate::sizes::SIZE_CLASS_LABEL;

/// A share of a core and 64 MiB of the class `class` that asks for `open_files` open files.
fn of_class(class: &str, open_files: u64) -> js_jobs::JobSpec {
    let resources = Resources::new(1000, 64 << 20, 0, None).unwrap();
    let mut spec = spec_of(Needs::Shape(resources.with_open_files(open_files)), 600);
    let labels = BTreeMap::from([(SIZE_CLASS_LABEL.to_owned(), class.to_owned())]);
    spec.labels = Labels::from_caller(&labels).unwrap();
    spec
}

/// A run `id` of `class` that ended reporting `peak` open files at most (none for `None`): its
/// ended record.
fn ran(tables: &Tables, id: &str, class: &str, peak: Option<u64>) -> JobRecord {
    let id = JobId::parse(id).unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: of_class(class, 0),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
    let booked = Booked::Shape {
        cpu_millis: 1000,
        memory_bytes: 64 << 20,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 2_457,
    };
    tables.jobs.place(&id, host("a"), booked).unwrap();
    let jobs = &tables.jobs;
    jobs.transition(&id, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(&id, JobState::Starting, JobState::Running)
        .unwrap();
    let usage = ResourceUsage {
        cpu_time: std::time::Duration::from_secs(1),
        peak_memory_bytes: 1 << 20,
        cpu_throttle: None,
        cpu_pressure_some: None,
        cpu_peak: None,
        peak_swap_bytes: None,
        peak_open_files: peak,
    };
    let end = JobEnd::Exited {
        exit_code: 0,
        output: Output {
            usage: Some(usage),
            ..Output::default()
        },
    };
    jobs.end_and_free(&id, end, EndReason::Exited).unwrap().0
}

/// A queued job of `class` that asks for `open_files`, recorded in fresh tables.
fn queued(class: &str, open_files: u64) -> JobRecord {
    let new = NewJob {
        id: Some(JobId::parse("next").unwrap()),
        spec: of_class(class, open_files),
        priority: 0,
        client: None,
    };
    Tables::new().jobs.insert_queued(new).unwrap().record
}

/// The open files `job`'s needs ask for.
fn asked(job: &JobRecord) -> u64 {
    match &job.spec.needs {
        Needs::Shape(resources) => resources.open_files(),
        Needs::WholeHost => panic!("a share is sized as a share"),
    }
}

/// Asserts that a job that asks for no open files is walked asking for its class's largest
/// peak plus a quarter (8000 and 6000 kept: 10000), that a job of another class and a class
/// with no peak kept (a run that reported none, or a peak of zero, which a sample of no process
/// gives) ask for none (their host charges its default), and that a job that asks
/// for its own number keeps it. Catches a learned charge taken from the last run and not the
/// largest, one shared across classes, an ask overridden by what the class learned, and a zero
/// peak taken for a class that needs nothing, which would hold its next run to 256.
#[test]
fn a_job_that_asks_for_none_is_charged_its_class_largest_peak_and_a_quarter() {
    let tables = Tables::new();
    let mut learned = LearnedOpenFiles::default();
    learned.learn(&ran(&tables, "r1", "tests", Some(8_000)));
    learned.learn(&ran(&tables, "r2", "tests", Some(6_000)));
    learned.learn(&ran(&tables, "r3", "quiet", None));
    learned.learn(&ran(&tables, "r4", "quiet", Some(0)));
    assert_eq!(asked(&learned.sized(queued("tests", 0), None)), 10_000);
    assert_eq!(asked(&learned.sized(queued("other", 0), None)), 0);
    assert_eq!(asked(&learned.sized(queued("quiet", 0), None)), 0);
    assert_eq!(asked(&learned.sized(queued("tests", 4_096), None)), 4_096);
}

/// Asserts that a whole-host job is walked as it is, whatever its class learned. Catches a
/// whole host turned into a share by the sizing.
#[test]
fn a_whole_host_job_is_not_charged_open_files() {
    let tables = Tables::new();
    let mut learned = LearnedOpenFiles::default();
    learned.learn(&ran(&tables, "r1", "tests", Some(8_000)));
    let mut whole = queued("tests", 0);
    whole.spec.needs = Needs::WholeHost;
    assert_eq!(learned.sized(whole.clone(), None), whole);
}

/// Asserts the bounds of a learned charge: a class whose runs held 10 files is charged 256 with
/// no host's bounds and the hosts' default of 2457 with them, one whose run held `u64::MAX` is
/// charged 2^30, and a charge above the most one job may be charged on any host offered is held
/// to it (60000 below a ceiling of 65536 stays, 80000 is held to 65536), as is a ceiling below
/// 256 held to 256, the ceiling winning over the floor. Catches a learned charge below what a
/// job that asks for nothing gets, an overflow on a huge peak, and a class that came near its
/// host's ceiling left capable of no host.
#[test]
fn a_learned_charge_is_held_to_its_floor_and_to_the_ceiling_of_the_hosts_offered() {
    let tables = Tables::new();
    let mut learned = LearnedOpenFiles::default();
    learned.learn(&ran(&tables, "r1", "tiny", Some(10)));
    learned.learn(&ran(&tables, "r2", "huge", Some(u64::MAX)));
    learned.learn(&ran(&tables, "r3", "near", Some(48_000)));
    learned.learn(&ran(&tables, "r4", "over", Some(64_000)));
    let charge = |class: &str, bounds| learned.charge(&queued(class, 0), bounds);
    let mac = Some((2_457, 65_536));
    assert_eq!(charge("tiny", None), Some(MIN_OPEN_FILES));
    assert_eq!(charge("tiny", mac), Some(2_457));
    assert_eq!(charge("huge", None), Some(MAX_OPEN_FILES));
    assert_eq!(charge("near", mac), Some(60_000));
    assert_eq!(charge("over", mac), Some(65_536));
    assert_eq!(charge("over", Some((2_457, 100))), Some(MIN_OPEN_FILES));
    assert_eq!(charge("none", mac), None);
}

/// Asserts that a class keeps its last [`RUNS_KEPT`] peaks: a large peak followed by that many
/// small ones is dropped, and the charge comes down to the small ones'. Catches a class held
/// at one old peak for good.
#[test]
fn a_class_keeps_its_last_runs_and_forgets_an_older_peak() {
    let tables = Tables::new();
    let mut learned = LearnedOpenFiles::default();
    learned.learn(&ran(&tables, "big", "tests", Some(40_000)));
    for n in 0..RUNS_KEPT - 1 {
        learned.learn(&ran(&tables, &format!("s{n}"), "tests", Some(4_000)));
    }
    assert_eq!(learned.charge(&queued("tests", 0), None), Some(50_000));
    learned.learn(&ran(&tables, "last", "tests", Some(4_000)));
    assert_eq!(learned.charge(&queued("tests", 0), None), Some(5_000));
}

/// Asserts that the bounds of a pass are the largest default and the largest per-job ceiling
/// of the hosts offered that report an open-file table, and none when no host does. Catches
/// bounds taken from a host with no table, which would hold a class to zero.
#[test]
fn the_bounds_are_the_largest_default_and_per_job_ceiling_offered() {
    let mac = |per_job, default| OpenHost {
        open_files: HostOpenFiles::new(245_760, per_job, default),
        ..OpenHost::default()
    };
    let none = OpenHost::default();
    assert_eq!(bounds_of([&none]), None);
    let offered = [&mac(10_000, 4_000), &none, &mac(65_536, 2_457)];
    assert_eq!(bounds_of(offered), Some((4_000, 65_536)));
}
