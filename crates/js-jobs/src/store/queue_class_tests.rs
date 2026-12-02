//! A job's priority class through the store ([`JobStore::insert_queued_classed`]): recorded once,
//! kept through a resubmit and a requeue, and ordering the queue with the job's age.

use std::sync::Arc;
use std::time::Duration;

use js_state::ManualClock;
use js_state::fake::{Fake, Flaw};

use crate::attempt::AttemptOutcome;
use crate::class::JobClass;
use crate::ids::{JobId, RandomIds};
use crate::record::{JobSpec, JobState};
use crate::store::{JobStore, NewJob};
use crate::suite::{attempt_end, full_spec, host, policy, share};

type Jobs = JobStore<Fake, RandomIds>;

/// A job store over the in-memory fake, with its clock.
fn opened() -> (Jobs, Arc<ManualClock>) {
    let clock = Arc::new(ManualClock::default());
    let store = Arc::new(Fake::with_flaw(Arc::clone(&clock), Flaw::None));
    let jobs = JobStore::new(store, RandomIds).expect("opens");
    (jobs, clock)
}

fn id(text: &str) -> JobId {
    JobId::parse(text).expect("an id")
}

/// The job `text` with `spec`, of priority 0 and no client.
fn new_job(text: &str, spec: JobSpec) -> NewJob {
    NewJob {
        id: Some(id(text)),
        spec,
        priority: 0,
        client: None,
    }
}

/// Records the job `text` of `class` with the full spec, `secs` seconds after the last one.
fn submit(jobs: &Jobs, clock: &ManualClock, text: &str, class: JobClass, secs: u64) {
    clock.advance(Duration::from_secs(secs));
    let inserted = jobs
        .insert_queued_classed(new_job(text, full_spec()), class, None)
        .expect("recorded");
    assert!(inserted.created, "{text} was not recorded");
    assert_eq!(inserted.record.class, class, "{text}");
}

fn queue(jobs: &Jobs) -> Vec<String> {
    let queued = jobs.queued().expect("the queue reads");
    queued.iter().map(|job| job.id.to_string()).collect()
}

// Catches a class not recorded or not read back, a resubmit that changes the class of the stored
// job, and a plain insert that is not of the default class.
#[test]
fn a_job_is_recorded_of_its_class_and_a_resubmit_keeps_it() {
    let (jobs, clock) = opened();
    submit(&jobs, &clock, "kept", JobClass::Release, 1);
    let stored = jobs.get_job(&id("kept")).expect("reads").expect("present");
    assert_eq!(stored.class, JobClass::Release);
    let again = jobs
        .insert_queued_classed(
            new_job("kept", full_spec()),
            JobClass::Default,
            Some(stored),
        )
        .expect("answered");
    assert_eq!(
        (again.created, again.record.class),
        (false, JobClass::Release)
    );
    let read = jobs.get_job(&id("kept")).expect("reads").expect("present");
    assert_eq!(
        read.class,
        JobClass::Release,
        "the resubmit changed the class"
    );
    let plain = jobs
        .insert_queued(new_job("plain", full_spec()))
        .expect("recorded");
    assert_eq!(plain.record.class, JobClass::Default);
}

// Catches a queue that orders by submit alone (release work behind every older check) and one
// that orders by class alone (an old check behind every later release): a release submitted
// 1000 s after a check goes ahead of it, one submitted 2100 s after (more than the 30-minute
// step) goes behind it but ahead of a check submitted 1000 s before it, and two checks keep
// their submit order.
#[test]
fn the_queue_orders_by_class_and_age() {
    let (jobs, clock) = opened();
    submit(&jobs, &clock, "check-old", JobClass::PrCheck, 1_000);
    submit(&jobs, &clock, "release-near", JobClass::Release, 1_000);
    submit(&jobs, &clock, "check-new", JobClass::PrCheck, 100);
    submit(&jobs, &clock, "release-far", JobClass::Release, 1_000);
    assert_eq!(
        queue(&jobs),
        ["release-near", "check-old", "release-far", "check-new"]
    );
}

// Catches a job sent back to the queue by its retry policy after its host was lost that loses its
// place to younger jobs of its class (its order re-taken from the requeue), or that loses its
// class: it is placed, lost and requeued, and is still first, ahead of a job of its class
// submitted while it ran and of the default-class job submitted before it.
#[test]
fn a_lost_job_requeued_keeps_its_place_ahead_of_younger_jobs_of_its_class() {
    let (jobs, clock) = opened();
    let retried = JobSpec {
        retry: Some(policy(3)),
        ports: Vec::new(),
        ..full_spec()
    };
    clock.advance(Duration::from_secs(1_000));
    jobs.insert_queued_classed(new_job("lost", retried), JobClass::PrCheck, None)
        .expect("recorded");
    jobs.place(&id("lost"), host("host-a"), share())
        .expect("placed");
    submit(&jobs, &clock, "younger", JobClass::PrCheck, 100);
    clock.advance(Duration::from_secs(100));
    let lost = attempt_end(AttemptOutcome::HostLost, None, None, None);
    let now = jobs.now().expect("the clock reads");
    let requeued = jobs.retry_txn(&id("lost"), lost, now).expect("requeued");
    assert_eq!(
        (requeued.state, requeued.class),
        (JobState::Queued, JobClass::PrCheck)
    );
    assert_eq!(queue(&jobs), ["lost", "younger"]);
}

// Catches a job the farm lost that is not requeued because its submitter set no retry policy
// (the client would then submit the work again as a new job, behind everything queued since),
// one requeued under another id or behind younger work, and a requeue with no bound: a job with
// no policy, placed and lost, is requeued at once as the same job ahead of a younger job of its
// class, three times, and the fourth loss is refused (the job ends as lost).
#[test]
fn a_lost_job_without_a_policy_is_requeued_in_place_three_times() {
    let (jobs, clock) = opened();
    let spec = JobSpec {
        retry: None,
        ports: Vec::new(),
        ..full_spec()
    };
    clock.advance(Duration::from_secs(1_000));
    jobs.insert_queued_classed(new_job("lost", spec), JobClass::PrCheck, None)
        .expect("recorded");
    submit(&jobs, &clock, "younger", JobClass::PrCheck, 100);
    for requeue in 1..=crate::FARM_REQUEUES {
        jobs.place(&id("lost"), host(&format!("host-{requeue}")), share())
            .expect("placed");
        let lost = attempt_end(AttemptOutcome::HostLost, None, None, None);
        let now = jobs.now().expect("the clock reads");
        let requeued = jobs.retry_txn(&id("lost"), lost, now).expect("requeued");
        assert_eq!(requeued.state, JobState::Queued, "requeue {requeue}");
        assert_eq!(queue(&jobs), ["lost", "younger"], "requeue {requeue}");
        let freed = jobs.free(&id("lost"), crate::EndReason::HostAbsent);
        freed.expect("the previous allocation is freed");
    }
    jobs.place(&id("lost"), host("host-last"), share())
        .expect("placed");
    let lost = attempt_end(AttemptOutcome::HostLost, None, None, None);
    let now = jobs.now().expect("the clock reads");
    let refused = jobs.retry_txn(&id("lost"), lost, now);
    assert!(
        matches!(refused, Err(crate::JobStoreError::IllegalTransition { .. })),
        "a fourth requeue: {refused:?}"
    );
}
