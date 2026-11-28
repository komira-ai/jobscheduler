//! The memory of a job the job service ran again after a kill at its own memory limit: the job
//! books at least what the kill asked for, held at the host; the kill teaches its class from the
//! attempt history once, while the attempt is the job's current one; a kill that ends the job
//! raises its class by what it held.

use std::time::Duration;

use js_jobs::{
    AttemptRecord, Booked, EndReason, JobEnd, JobId, JobRecord, JobState, NewJob, StartFailure,
};
use js_sizing::Day;

use super::super::tests::{GIB, booked, needs, of_class, output, ran};
use super::super::{ColdSize, JobSizes, bounds_of};
use crate::engine::rig::{Tables, host};

/// The cold size of these tests: two cores and 4 GiB.
const COLD: ColdSize = ColdSize {
    cpu_millis: 2000,
    memory_bytes: 4 * GIB,
};

/// Sizes with [`COLD`] on one host of 32 cores and 16 GiB.
fn sizes() -> JobSizes {
    let mut sizes = JobSizes::with_cold(COLD);
    sizes.set_bounds(bounds_of([js_types::sched::Resources::new(
        32_000,
        16 * GIB,
    )]));
    sizes
}

/// The CPU and memory `sizes` books for `job` on day 0.
fn size(sizes: &JobSizes, job: &JobRecord) -> (u64, u64) {
    match &sizes.sized(job, Day(0)).spec.needs {
        js_jobs::Needs::Shape(resources) => (resources.cpu_millis(), resources.memory_bytes()),
        js_jobs::Needs::WholeHost => panic!("a share is sized as a share"),
    }
}

/// The end of an attempt the kernel killed at its own memory limit.
fn killed() -> AttemptRecord {
    AttemptRecord::of_end(&JobEnd::Memory {
        exit_code: Some(137),
        output: js_jobs::Output::default(),
    })
}

/// The job `id` of the class `class`, which leaves its memory and CPU to the history, placed on
/// host `a` booked as `booking`, running when `run`; the record as it is then.
fn placed(tables: &Tables, id: &str, class: &str, booking: Booked, run: bool) -> JobRecord {
    let id = JobId::parse(id).unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: of_class(class, needs(0, 0)),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
    let (job, _) = tables.jobs.place(&id, host("a"), booking).unwrap();
    if !run {
        return job;
    }
    tables
        .jobs
        .transition(&id, JobState::Placed, JobState::Starting)
        .unwrap();
    tables
        .jobs
        .transition(&id, JobState::Starting, JobState::Running)
        .unwrap()
}

/// Asserts that a job the service ran again for memory books at least what the kill asked for
/// when the history would book less (the cold 4 GiB here), its class's booking when that is more,
/// and all of the largest host when the kill asked for more than it has; a job that names its
/// memory is booked as named, its CPU sized as before. Catches a retry booked by the class alone
/// (killed again at the same size), one booked past the largest host (placed nowhere), and a
/// named memory changed.
#[test]
fn a_job_run_again_for_memory_books_at_least_what_its_kill_asked_for_held_at_the_host() {
    let sizes = sizes();
    let tables = Tables::new();
    let job = placed(&tables, "job", "c", booked(1000, GIB), false);
    let floored = |floor: Option<u64>, needs: js_jobs::Needs| {
        let mut job = job.clone();
        job.retry_memory_bytes = floor;
        job.spec.needs = needs;
        size(&sizes, &job)
    };
    let sized = needs(0, 0);
    assert_eq!(floored(None, sized.clone()), (2000, 4 * GIB));
    assert_eq!(floored(Some(6 * GIB), sized.clone()), (2000, 6 * GIB));
    assert_eq!(floored(Some(2 * GIB), sized.clone()), (2000, 4 * GIB));
    assert_eq!(floored(Some(20 * GIB), sized), (2000, 16 * GIB));
    assert_eq!(floored(Some(6 * GIB), needs(1500, 0)), (1500, 6 * GIB));
    assert_eq!(floored(Some(6 * GIB), needs(0, 2 * GIB)), (2000, 2 * GIB));
}

/// Asserts that the freed allocation of an attempt the service ran again for memory teaches its
/// class a kill at its booking raised to what the kill asked for: the next job of the class books
/// that (6 GiB), where it booked the cold 4 GiB before. Catches a kill that teaches nothing because
/// the retry cleared the job's result, so the class books the size that killed it again.
#[test]
fn a_kill_run_again_for_memory_raises_the_next_job_of_its_class() {
    let tables = Tables::new();
    let booking = booked(1000, 2 * GIB);
    let job = placed(&tables, "killed", "c", booking, true);
    let queued = tables
        .jobs
        .retry_for_memory(&job.id, killed(), 2 * GIB, 6 * GIB)
        .unwrap();
    let next = placed(&tables, "next", "c", booking, false);
    let mut sizes = sizes();
    assert_eq!(size(&sizes, &next), (2000, 4 * GIB), "cold before the kill");
    assert!(sizes.observe(&queued, booking), "the kill taught nothing");
    assert_eq!(size(&sizes, &next), (2000, 6 * GIB));
}

/// Asserts that a job's record teaches no kill when it holds no attempt run again for memory as
/// its current one: an attempt retried for a start that timed out, a kill for memory retried
/// without the least memory a retry for memory keeps, a job run again for memory and
/// placed again since (its current attempt is the next one; the kill's free was taught before the
/// placement), an attempt that never ran, and an attempt that booked the whole host. Catches a
/// kill taught twice, another retry taught as a kill, and a kill with no run time taught.
#[test]
fn only_the_current_attempt_run_again_for_memory_that_ran_teaches_a_kill() {
    let tables = Tables::new();
    let booking = booked(1000, 2 * GIB);
    let mut sizes = sizes();
    let timed_out = placed(&tables, "timed-out", "c", booking, true);
    let mut spec = timed_out.spec.clone();
    spec.retry = Some(js_types::RetryPolicy {
        max_attempts: 3,
        initial_backoff: None,
        max_backoff: None,
    });
    let policy = JobId::parse("policy").unwrap();
    let new = NewJob {
        id: Some(policy.clone()),
        spec,
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
    tables.jobs.place(&policy, host("a"), booking).unwrap();
    let start_failed = AttemptRecord::of_end(&JobEnd::FailedToStart(StartFailure::StartTimeout));
    let not_before = js_state::StoreTime::from_duration(Duration::from_secs(1));
    let retried = tables
        .jobs
        .retry_txn(&policy, start_failed, not_before)
        .unwrap();
    assert!(!sizes.observe(&retried, booking), "a start that timed out");
    // A kill for memory the policy retried (as no server does) carries no least memory to teach.
    tables.jobs.free(&policy, EndReason::StartTimeout).unwrap();
    tables.jobs.place(&policy, host("a"), booking).unwrap();
    tables
        .jobs
        .transition(&policy, JobState::Placed, JobState::Starting)
        .unwrap();
    tables
        .jobs
        .transition(&policy, JobState::Starting, JobState::Running)
        .unwrap();
    let by_policy = tables
        .jobs
        .retry_txn(&policy, killed(), not_before)
        .unwrap();
    assert_eq!(by_policy.retry_memory_bytes, None);
    assert!(
        !sizes.observe(&by_policy, booking),
        "a kill with no least memory"
    );

    let moved = placed(&tables, "moved", "c", booking, true);
    tables
        .jobs
        .retry_for_memory(&moved.id, killed(), 2 * GIB, 6 * GIB)
        .unwrap();
    tables.jobs.free(&moved.id, EndReason::Memory).unwrap();
    let (again, _) = tables.jobs.place(&moved.id, host("a"), booking).unwrap();
    assert!(!sizes.observe(&again, booking), "an attempt placed since");

    let unstarted = placed(&tables, "unstarted", "c", booking, false);
    let unstarted = tables
        .jobs
        .retry_for_memory(&unstarted.id, killed(), 2 * GIB, 6 * GIB)
        .unwrap();
    assert!(
        !sizes.observe(&unstarted, booking),
        "an attempt that never ran"
    );

    let whole = placed(&tables, "whole", "c", booking, true);
    let whole = tables
        .jobs
        .retry_for_memory(&whole.id, killed(), 2 * GIB, 6 * GIB)
        .unwrap();
    assert!(!sizes.observe(&whole, Booked::WholeHost), "a whole host");
    let next = placed(&tables, "next", "c", booking, false);
    assert_eq!(
        size(&sizes, &next),
        (2000, 4 * GIB),
        "no kill was taught: a taught one books 6 GiB"
    );
}

/// Asserts that a kill that ends the job raises its class to twice the larger of its booking and
/// the most it held: a 2 GiB booking killed holding 3 GiB books the next job of its class 6 GiB,
/// not the 4 GiB its booking alone gives. Catches the peak at the kill read as the job's need.
#[test]
fn a_kill_that_ends_the_job_raises_its_class_by_the_most_it_held() {
    let tables = Tables::new();
    let killed = JobEnd::Memory {
        exit_code: Some(137),
        output: output(3 * GIB, Duration::from_secs(5)),
    };
    let booking = booked(1000, 2 * GIB);
    let job = ran(
        &tables,
        ("killed", None),
        of_class("c", needs(0, 0)),
        booking,
        killed,
    );
    let mut sizes = sizes();
    assert!(sizes.observe(&job, booking));
    let next = placed(&tables, "next", "c", booking, false);
    assert_eq!(size(&sizes, &next), (2000, 6 * GIB));
}
