//! The ends a job store tells ([`JobStore::tell_ends`]): each call that ends a job tells the
//! record it committed, once, and a call that ends nothing, or whose commit fails, tells nothing.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, PoisonError};
use std::time::Duration;

use js_state::fake::{FakeBackend, Flaw};
use js_state::{Store, StoreError};

use crate::interfere::INJECTED;
use crate::suite::{Rig, exited, host, rig, whole_host_spec};
use crate::{
    Booked, EndReason, FailedPrepare, JobEnd, JobId, JobRecord, JobState, JobStoreError, Placement,
    StartFailure,
};

/// The records a job store told, in the order told.
type Told = Arc<Mutex<Vec<JobRecord>>>;

fn fake() -> FakeBackend {
    FakeBackend::new(Flaw::None)
}

/// What `rig`'s job store tells of its ends from now on, as it tells them.
fn told<S>(rig: &Rig<S>) -> Told {
    let told: Told = Arc::default();
    let into = Arc::clone(&told);
    rig.jobs.tell_ends(Arc::new(move |job: &JobRecord| {
        let mut held = into.lock().unwrap_or_else(PoisonError::into_inner);
        held.push(job.clone());
    }));
    told
}

/// The records told since the last call, taken.
fn taken(told: &Told) -> Vec<JobRecord> {
    std::mem::take(&mut *told.lock().unwrap_or_else(PoisonError::into_inner))
}

/// The job `id` as the store holds it.
fn stored<S: Store>(rig: &Rig<S>, id: &JobId) -> JobRecord {
    rig.jobs
        .get_job(id)
        .expect("the job reads")
        .expect("the job is held")
}

/// A failed prepare of a job's first prepare, terminal or not.
fn failed(terminal: bool) -> FailedPrepare {
    FailedPrepare {
        failed_prepares: 1,
        prepare_bars: BTreeMap::new(),
        terminal,
        queue: None,
    }
}

/// Records the whole-host job `text` and places it on `on`.
fn whole_placed<S: Store>(rig: &Rig<S>, text: &str, on: &str) -> JobId {
    let id = rig.queue_spec(text, whole_host_spec());
    let placement = Placement {
        prepare_timeout: Some(Duration::from_secs(60)),
        ..Placement::default()
    };
    rig.jobs
        .place_with(&id, host(on), Booked::WholeHost, placement)
        .expect("a queued whole-host job is placed");
    id
}

/// Asserts that every call that ends a job tells the record it committed, once and in the order
/// of the commits: an exit through `end_job`, a queued job failed to start through
/// `end_and_unmark`, the cancel of a queued job, a loss through `end_and_free`, the last failed
/// prepare of a whole-host job, and a loss through a guarded view of the job store, which tells
/// whom its job store names. Each told record is the one the store holds. Catches a path that
/// ends a job without telling (its end would be missing from `js_jobs_ended_total`), a record
/// told before its end was written, and a view that drops the listener.
#[test]
fn each_call_that_ends_a_job_tells_the_record_it_committed_once() {
    let rig = rig(&fake());
    let told = told(&rig);

    let ran = rig.running("ran");
    let exit = rig.jobs.end_job(&ran, exited(0)).expect("ends");
    let waits = rig.queue("waits");
    let no_capacity = JobEnd::FailedToStart(StartFailure::NoCapacity);
    let refused = rig.jobs.end_and_unmark(&waits, no_capacity).expect("ends");
    let asked = rig.queue("asked");
    let cancelled = rig.jobs.request_cancel(&asked).expect("cancels");
    let gone = rig.running("gone");
    let (lost, _) = rig
        .jobs
        .end_and_free(&gone, JobEnd::Lost, EndReason::HostAbsent)
        .expect("ends");
    let whole = whole_placed(&rig, "whole", "host-b");
    let (over, _) = rig
        .jobs
        .fail_prepare_with(&whole, failed(true), &|_| Vec::new())
        .expect("fails the prepare");
    let viewed = rig.running("viewed");
    let view = rig.jobs.guarded_absent(&host("host-a"));
    let silent = view.end_job(&viewed, JobEnd::HostSilent).expect("ends");

    let states: Vec<JobState> = [&exit, &refused, &cancelled, &lost, &over, &silent]
        .iter()
        .map(|job| job.state)
        .collect();
    assert_eq!(
        states,
        [
            JobState::Succeeded,
            JobState::FailedToStart(StartFailure::NoCapacity),
            JobState::Cancelled,
            JobState::Lost,
            JobState::FailedToStart(StartFailure::ExclusiveNotReady),
            JobState::Lost,
        ]
    );
    let held: Vec<JobRecord> = [&ran, &waits, &asked, &gone, &whole, &viewed]
        .iter()
        .map(|id| stored(&rig, id))
        .collect();
    assert_eq!(held, [exit, refused, cancelled, lost, over, silent]);
    assert_eq!(taken(&told), held);
}

/// Asserts that a call that ends no job tells nothing: an end of a job that has ended (through
/// `end_job`, `end_and_unmark`, `end_and_free`, which still frees its allocation, and a cancel),
/// a cancel of a running job, which asks for the cancel and ends nothing yet, a failed prepare
/// that sends its job back to the queue, and an end whose commit fails. Catches an end counted
/// twice (a resend of a result the store already holds), a cancel counted before the host stops
/// the job, and an end counted that never committed.
#[test]
fn a_call_that_ends_no_job_tells_nothing() {
    let rig = rig(&fake());
    let told = told(&rig);

    let ran = rig.running("ran");
    rig.jobs.end_job(&ran, exited(3)).expect("ends");
    assert_eq!(taken(&told).len(), 1, "the end itself is told");
    rig.jobs.end_job(&ran, exited(0)).expect("answers the end");
    rig.jobs
        .end_and_unmark(&ran, JobEnd::Lost)
        .expect("answers the end");
    let (_, freed) = rig
        .jobs
        .end_and_free(&ran, JobEnd::Lost, EndReason::Exited)
        .expect("frees");
    assert_eq!(freed.end_reason, Some(EndReason::Exited));
    rig.jobs.request_cancel(&ran).expect("answers the end");

    let running = rig.running("running");
    let asked = rig.jobs.request_cancel(&running).expect("asks");
    assert_eq!(
        (asked.state, asked.cancel_requested),
        (JobState::Running, true)
    );

    let whole = whole_placed(&rig, "whole", "host-b");
    let (again, _) = rig
        .jobs
        .fail_prepare_with(&whole, failed(false), &|_| Vec::new())
        .expect("fails the prepare");
    assert_eq!(again.state, JobState::Queued);

    let failing = rig.running("failing");
    rig.store.fail_next();
    assert_eq!(
        rig.jobs.end_job(&failing, exited(0)),
        Err(JobStoreError::Store(StoreError::Failed(
            INJECTED.to_owned()
        )))
    );
    assert_eq!(stored(&rig, &failing).state, JobState::Running);
    assert_eq!(taken(&told), Vec::<JobRecord>::new());
}

/// Asserts that the listener is set once: a second one, given to the job store or to a view of
/// it, is ignored, and the first is told of the ends of both. Catches a second listener that
/// replaces the first (a test's recorder taking the server's counts) or that a view keeps apart.
#[test]
fn a_second_listener_is_ignored_by_the_job_store_and_its_views() {
    let rig = rig(&fake());
    let first = told(&rig);
    let second: Told = Arc::default();
    let into = Arc::clone(&second);
    let view = rig.jobs.guarded_absent(&host("host-a"));
    view.tell_ends(Arc::new(move |job: &JobRecord| {
        let mut held = into.lock().unwrap_or_else(PoisonError::into_inner);
        held.push(job.clone());
    }));

    let here = rig.running("here");
    rig.jobs.end_job(&here, exited(0)).expect("ends");
    let there = rig.running("there");
    view.end_job(&there, exited(1)).expect("ends");

    let ids: Vec<JobId> = taken(&first).into_iter().map(|job| job.id).collect();
    assert_eq!(ids, [here, there]);
    assert_eq!(taken(&second), Vec::<JobRecord>::new());
}
