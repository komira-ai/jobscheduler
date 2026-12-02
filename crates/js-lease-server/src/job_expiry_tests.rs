//! The time rules alone, over the job tables on a manual clock.

use std::sync::Arc;
use std::time::Duration;

use js_jobs::{
    Booked, JobEnd, JobId, JobRecord, JobSpec, JobState, JobStoreError, MarkRecord, Needs, NewJob,
    Placement, Retention, StartFailure,
};
use js_state::{ManualClock, Store, StoreError, StoreTime};
use js_types::RetryPolicy;

use super::{JobLimits, deadline, due, expire};
use crate::agent_api::job_rig::{BOOKED, spec, tables_on};
use crate::file::PoolSettings;
use crate::job_store::ServerJobs;
use crate::metrics::NoMetrics;

const SECOND: Duration = Duration::from_secs(1);

/// The limits of these tests: a queue wait of 30 minutes, a start timeout of 10.
const LIMITS: JobLimits = JobLimits {
    max_queue_wait: Duration::from_secs(1800),
    start_timeout: Duration::from_secs(600),
    ..JobLimits::DEFAULT
};

/// Job tables on a clock at an hour past its origin.
fn tables() -> (
    Arc<ManualClock>,
    Arc<js_jobs::interfere::Interfere<js_state::fake::Fake>>,
    Arc<ServerJobs>,
) {
    let clock = Arc::new(ManualClock::default());
    clock.advance(Duration::from_secs(3600));
    let (store, jobs) = tables_on(Arc::clone(&clock), Retention::DEFAULT);
    (clock, store, Arc::new(jobs))
}

fn queue(jobs: &ServerJobs, text: &str) -> JobId {
    queue_under(jobs, text, None)
}

/// The job `text`, queued, under the retry policy `retry`.
fn queue_under(jobs: &ServerJobs, text: &str, retry: Option<RetryPolicy>) -> JobId {
    let id = JobId::parse(text).unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: JobSpec { retry, ..spec() },
        priority: 0,
        client: None,
    };
    jobs.insert_queued(new).unwrap();
    id
}

fn record(jobs: &ServerJobs, id: &JobId) -> JobRecord {
    jobs.get_job(id).unwrap().unwrap()
}

fn host() -> js_types::HostId {
    js_types::HostId::new("host-a").unwrap()
}

/// `at` less `by`.
fn before(at: StoreTime, by: Duration) -> StoreTime {
    StoreTime::from_duration(at.as_duration() - by)
}

// Catches a limit counted from the wrong instant (the boot, the pass, the submit of a placed
// job), the wrong limit for a state, a limit applied to a running or ended job, and a floor
// that lowers or replaces a later deadline.
#[test]
fn each_deadline_counts_from_its_stored_instant_and_is_held_to_the_floor() {
    let (clock, _, jobs) = tables();
    let queued = queue(&jobs, "job-q");
    let submitted = record(&jobs, &queued).submitted_at;
    clock.advance(Duration::from_secs(100));
    let placed = queue(&jobs, "job-p");
    jobs.place(&placed, host(), BOOKED).unwrap();
    let starting = queue(&jobs, "job-s");
    jobs.place(&starting, host(), BOOKED).unwrap();
    jobs.transition(&starting, JobState::Placed, JobState::Starting)
        .unwrap();
    let running = queue(&jobs, "job-r");
    jobs.place(&running, host(), BOOKED).unwrap();
    jobs.transition(&running, JobState::Placed, JobState::Starting)
        .unwrap();
    jobs.transition(&running, JobState::Starting, JobState::Running)
        .unwrap();
    let ended = queue(&jobs, "job-e");
    jobs.end_job(&ended, JobEnd::FailedToStart(StartFailure::NoCapacity))
        .unwrap();

    let queue_end = submitted.saturating_add(LIMITS.max_queue_wait);
    // The store stamps each commit at its own instant: each start counts from its placement.
    let start_end = |id| {
        let placed_at = record(&jobs, id).placed_at.unwrap();
        placed_at.saturating_add(LIMITS.start_timeout)
    };
    let of = |id| deadline(&record(&jobs, id), None, LIMITS);
    assert_eq!(of(&queued), Some((queue_end, StartFailure::NoCapacity)));
    assert_eq!(
        of(&placed),
        Some((start_end(&placed), StartFailure::StartTimeout))
    );
    assert_eq!(
        of(&starting),
        Some((start_end(&starting), StartFailure::StartTimeout))
    );
    assert_eq!((of(&running), of(&ended)), (None, None));

    let job = record(&jobs, &queued);
    assert_eq!(due(&job, None, LIMITS, before(queue_end, SECOND)), None);
    assert_eq!(
        due(&job, None, LIMITS, queue_end),
        Some(StartFailure::NoCapacity)
    );
    assert_eq!(
        due(
            &record(&jobs, &running),
            None,
            LIMITS,
            StoreTime::from_duration(Duration::MAX)
        ),
        None
    );

    // A boot past both deadlines raises the floor: each deadline moves to it.
    let boot = submitted.saturating_add(Duration::from_secs(3000));
    jobs.raise_at_boot(boot).unwrap();
    let floor = boot.saturating_add(js_jobs::BOOT_GRACE);
    assert_eq!(of(&queued), Some((floor, StartFailure::NoCapacity)));
    assert_eq!(of(&placed), Some((floor, StartFailure::StartTimeout)));
    // A boot long before a deadline: the floor is below it, and the deadline stays.
    let early = StoreTime::from_duration(Duration::from_secs(1));
    let (_, _, other) = tables();
    let late = queue(&other, "job-late");
    other.raise_at_boot(early).unwrap();
    let job = record(&other, &late);
    assert_eq!(
        deadline(&job, None, LIMITS),
        Some((
            job.submitted_at.saturating_add(LIMITS.max_queue_wait),
            StartFailure::NoCapacity
        )),
        "a floor before the deadline replaced it"
    );
}

// A job that asks for one attempt (the opt-out of the farm's requeue) is the one whose start
// timeout ends it here. Catches an expiry that ends a job at the wrong limit, frees or leaves
// booked the allocation of a start that timed out, or ends a job that is not out of time.
#[test]
fn expire_ends_the_jobs_out_of_time_and_releases_their_allocations() {
    let (clock, _, jobs) = tables();
    let queued = queue(&jobs, "job-q");
    let one = RetryPolicy {
        max_attempts: 1,
        initial_backoff: None,
        max_backoff: None,
    };
    let placed = queue_under(&jobs, "job-p", Some(one));
    jobs.place(&placed, host(), BOOKED).unwrap();
    clock.advance(LIMITS.start_timeout);
    let fresh = queue(&jobs, "job-fresh");
    let now = jobs_now(&clock);
    let ended = expire(&jobs, LIMITS, now, &NoMetrics).unwrap();
    assert_eq!(ended, [(placed.clone(), StartFailure::StartTimeout)]);
    let allocation = jobs.get_allocation(&placed).unwrap().unwrap();
    assert_eq!(allocation.step, js_jobs::AllocationStep::Releasing);
    clock.advance(LIMITS.max_queue_wait - LIMITS.start_timeout);
    let ended = expire(&jobs, LIMITS, jobs_now(&clock), &NoMetrics).unwrap();
    assert_eq!(ended, [(queued.clone(), StartFailure::NoCapacity)]);
    assert_eq!(record(&jobs, &fresh).state, JobState::Queued);
    assert_eq!(
        expire(&jobs, LIMITS, jobs_now(&clock), &NoMetrics).unwrap(),
        Vec::new()
    );
}

fn jobs_now(clock: &ManualClock) -> StoreTime {
    js_state::Clock::now(clock)
}

// Catches a start timeout that ends a job with no retry policy: the farm requeues it as the same
// job, at once, and its allocation is released, and no end is returned or counted; and a job that
// timed out on its fourth attempt, which ends failed to start.
#[test]
fn a_start_that_times_out_for_a_job_with_no_policy_is_requeued_until_its_fourth_attempt() {
    let (clock, _, jobs) = tables();
    let id = queue(&jobs, "job-p");
    for round in 1..=js_jobs::FARM_REQUEUES {
        let on = js_types::HostId::new(&format!("host-{round}")).unwrap();
        jobs.place(&id, on, BOOKED).unwrap();
        clock.advance(LIMITS.start_timeout + SECOND);
        let ended = expire(&jobs, LIMITS, jobs_now(&clock), &NoMetrics).unwrap();
        assert_eq!(ended, Vec::new(), "round {round}");
        let job = record(&jobs, &id);
        assert_eq!(job.state, JobState::Queued, "round {round}");
        assert_eq!(
            job.attempt.history().len(),
            usize::try_from(round).unwrap(),
            "round {round}"
        );
        let allocation = jobs.get_allocation(&id).unwrap().unwrap();
        assert_eq!(allocation.step, js_jobs::AllocationStep::Releasing);
        jobs.free(&id, js_jobs::EndReason::Exited).unwrap();
    }
    jobs.place(&id, js_types::HostId::new("host-last").unwrap(), BOOKED)
        .unwrap();
    clock.advance(LIMITS.start_timeout + SECOND);
    let ended = expire(&jobs, LIMITS, jobs_now(&clock), &NoMetrics).unwrap();
    assert_eq!(ended, [(id.clone(), StartFailure::StartTimeout)]);
    assert_eq!(
        record(&jobs, &id).state,
        JobState::FailedToStart(StartFailure::StartTimeout)
    );
}

// Catches a pass that fails, or ends a job anyway, when a heartbeat moved the job between the
// pass's read and its commit: the job keeps the move, and the next pass reads it again.
#[test]
fn a_job_that_moved_since_the_read_is_left_for_the_next_pass() {
    let (clock, store, jobs) = tables();
    let id = queue(&jobs, "job-q");
    clock.advance(LIMITS.max_queue_wait);
    let racing = Arc::clone(&jobs);
    let raced = id.clone();
    store.before_next(move || {
        racing.place(&raced, host(), BOOKED).unwrap();
    });
    assert_eq!(
        expire(&jobs, LIMITS, jobs_now(&clock), &NoMetrics),
        Ok(Vec::new())
    );
    assert_eq!(record(&jobs, &id).state, JobState::Placed);
}

// Catches a failed commit taken for an end, or swallowed: the pass answers the store's error
// and the job is as it was.
#[test]
fn a_failed_commit_ends_the_expiry_with_its_error() {
    let (clock, store, jobs) = tables();
    let id = queue(&jobs, "job-q");
    clock.advance(LIMITS.max_queue_wait);
    store.fail_next();
    let failed = expire(&jobs, LIMITS, jobs_now(&clock), &NoMetrics);
    assert!(
        matches!(failed, Err(JobStoreError::Store(StoreError::Failed(_)))),
        "{failed:?}"
    );
    assert_eq!(record(&jobs, &id).state, JobState::Queued);
}

// Catches limits read from the wrong setting, or defaults that differ from the pool file's.
#[test]
fn the_limits_are_the_pools_settings() {
    let settings = PoolSettings {
        max_queue_wait: Duration::from_secs(1800),
        start_timeout: Duration::from_secs(90),
        path_grace: Duration::from_secs(5),
        capacity_requeues: 8,
        capacity_refusal_bar: Duration::from_secs(60),
    };
    let limits = JobLimits::of(&settings);
    assert_eq!(
        (limits.max_queue_wait, limits.start_timeout),
        (Duration::from_secs(1800), Duration::from_secs(90))
    );
    assert_eq!(JobLimits::default(), JobLimits::DEFAULT);
    assert_eq!(
        JobLimits::DEFAULT,
        JobLimits {
            max_queue_wait: Duration::from_secs(3600),
            start_timeout: Duration::from_secs(900),
            ..JobLimits::DEFAULT
        }
    );
}

/// Records the whole-host job `text`, queued.
fn queue_whole(jobs: &ServerJobs, text: &str) -> JobId {
    let id = JobId::parse(text).unwrap();
    let new = NewJob {
        id: Some(id.clone()),
        spec: JobSpec {
            needs: Needs::WholeHost,
            ..spec()
        },
        priority: 0,
        client: None,
    };
    jobs.insert_queued(new).unwrap();
    id
}

// Catches a start timeout that ends a whole-host job while its host prepares (its prepare
// deadline governs it), and a starting whole-host job whose start counts from the placement
// instead of the allocation's prepare deadline.
#[test]
fn a_whole_host_job_has_no_start_timeout_while_placed_and_counts_from_its_prepare_deadline() {
    let (clock, _, jobs) = tables();
    let id = queue_whole(&jobs, "job-w");
    let placement = Placement {
        prepare_timeout: Some(Duration::from_secs(600)),
        wall_limit_secs: None,
        ..Placement::default()
    };
    let (_, allocation) = jobs
        .place_with(&id, host(), Booked::WholeHost, placement)
        .unwrap();
    let prepared = allocation.prepare_deadline;
    let far = StoreTime::from_duration(Duration::MAX);
    let job = record(&jobs, &id);
    assert_eq!(deadline(&job, prepared, LIMITS), None);
    assert_eq!(due(&job, prepared, LIMITS, far), None);

    clock.advance(Duration::from_secs(100));
    jobs.transition(&id, JobState::Placed, JobState::Starting)
        .unwrap();
    let job = record(&jobs, &id);
    let counted = prepared.unwrap().saturating_add(LIMITS.start_timeout);
    assert_eq!(
        deadline(&job, prepared, LIMITS),
        Some((counted, StartFailure::StartTimeout))
    );
    let from_placement = job.placed_at.unwrap().saturating_add(LIMITS.start_timeout);
    assert_ne!(counted, from_placement);
    assert_eq!(
        deadline(&job, None, LIMITS),
        Some((from_placement, StartFailure::StartTimeout))
    );
}

// Catches a queued whole-host job that ends and leaves its mark behind (or deletes it in a
// commit of its own), and a queued job that is not a whole-host job ended with the mark's
// delete or not ended with its own commit.
#[test]
fn a_queued_whole_host_job_past_its_queue_wait_ends_with_its_mark_in_one_commit() {
    let (clock, store, jobs) = tables();
    let id = queue_whole(&jobs, "job-w");
    let plain = queue(&jobs, "job-q");
    let made = jobs_now(&clock);
    let give_up = made.saturating_add(Duration::from_secs(600));
    jobs.put_mark(MarkRecord::new(id.clone(), host(), made, give_up))
        .unwrap();
    clock.advance(LIMITS.max_queue_wait);
    let before = store.commit_stats().txns;

    let ended = expire(&jobs, LIMITS, jobs_now(&clock), &NoMetrics).unwrap();
    assert_eq!(ended.len(), 2);
    assert!(ended.contains(&(id.clone(), StartFailure::NoCapacity)));
    assert!(ended.contains(&(plain, StartFailure::NoCapacity)));
    assert_eq!(store.commit_stats().txns, before + 2);
    assert_eq!(jobs.get_mark(&id).unwrap(), None);
    assert_eq!(
        record(&jobs, &id).state,
        JobState::FailedToStart(StartFailure::NoCapacity)
    );
}
