//! A retry for memory ([`crate::JobStore::retry_for_memory`]): what it writes (the next attempt
//! queued at once with no policy, the least memory it books, its host not barred, no stop for an
//! end the host reported), what it is refused for (a job not live, a cancel asked for, an end
//! that is no kill for memory, a booking that does not grow), and that the policy's attempts are
//! counted without it. And a retry for its host's memory with more memory
//! ([`crate::JobStore::retry_for_host_memory`]): what it writes (its host barred, the larger least
//! kept) and what it is refused for.

use std::time::Duration;

use js_state::conformance::Backend;
use js_state::{Store, StoreTime};
use js_types::QueueCode;

use super::{Rig, full_spec, host, policy, rig, share};
use crate::{
    AllocationStep, AttemptOutcome, AttemptRecord, EndReason, Exclusion, JobEnd, JobId, JobRecord,
    JobSpec, JobState, JobStoreError, Output, RETRY_HOST_BAR, ResultReason, StartFailure,
};

/// The end of an attempt the kernel killed at its own memory limit, as the job service ends it.
fn killed() -> AttemptRecord {
    AttemptRecord::of_end(&JobEnd::Memory {
        exit_code: Some(137),
        output: Output::default(),
    })
}

/// Runs every check of this module against `backend`, one after another, as
/// [`super::run_job_store_suite`] runs the suite's.
pub(crate) fn run_memory_retry_checks<B: Backend>(backend: &B) {
    a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least(backend);
    a_retry_for_memory_is_refused_unless_its_booking_grows(backend);
    a_retry_for_memory_leaves_the_policy_its_whole_budget(backend);
    a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking(backend);
}

/// The end of an attempt the kernel ended for its host's memory, as the job service ends it.
fn host_killed() -> AttemptRecord {
    AttemptRecord::of_end(&JobEnd::HostMemory {
        exit_code: Some(137),
        output: Output::default(),
    })
}

/// The end of an attempt that failed to start for a cause of its host.
fn timed_out() -> AttemptRecord {
    AttemptRecord::of_end(&JobEnd::FailedToStart(StartFailure::StartTimeout))
}

/// The full spec with the retry policy `retry`.
fn spec_with(retry: Option<js_types::RetryPolicy>) -> JobSpec {
    JobSpec {
        retry,
        ..full_spec()
    }
}

/// Places the queued job `id` on `host-a` and moves it to running.
fn place_and_run<S: Store>(rig: &Rig<S>, id: &JobId) {
    rig.jobs
        .place(id, host("host-a"), share())
        .expect("a queued job is placed");
    rig.jobs
        .transition(id, JobState::Placed, JobState::Starting)
        .expect("placed to starting");
    rig.jobs
        .transition(id, JobState::Starting, JobState::Running)
        .expect("starting to running");
    rig.tick();
}

/// Records the job `text` with `spec`, places it and moves it to running.
fn running<S: Store>(rig: &Rig<S>, text: &str, spec: JobSpec) -> JobId {
    let id = rig.queue_spec(text, spec);
    place_and_run(rig, &id);
    id
}

/// The job `id` as stored.
fn job_of<S: Store>(rig: &Rig<S>, id: &JobId) -> JobRecord {
    rig.jobs
        .get_job(id)
        .expect("reads")
        .expect("the job is recorded")
}

/// A retry for memory of a running job with no retry policy queues its next attempt at once: the
/// attempt in its history as a failed, retried kill for memory, the least memory its later
/// attempts book kept on the job and read back, its queue status waiting for the retry with a
/// detail naming both bookings in MiB, its host not barred, its allocation releasing with no stop
/// queued (the host reported the end), and the policy's count of the attempt that follows still 1.
/// Catches a retry for memory that needs a policy, bars the host, waits out a backoff, loses the
/// memory its next attempt books, or charges the policy for it.
pub fn a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking<B: Backend>(
    backend: &B,
) {
    let name = "a_retry_for_memory_needs_no_policy_keeps_its_host_and_raises_the_booking";
    let rig = rig(backend);
    let id = running(&rig, "mr-taken", spec_with(None));
    let now = rig.store.now().expect("the store's clock");
    let queued = rig
        .jobs
        .retry_for_memory(&id, killed(), 1 << 30, 3 << 30)
        .expect("a kill for memory is run again with no policy");
    assert_eq!(
        job_of(&rig, &id),
        queued,
        "{name}: what it answered is stored"
    );
    assert_eq!(queued.state, JobState::Queued, "{name}");
    assert_eq!(queued.retry_memory_bytes, Some(3 << 30), "{name}");
    assert_eq!(queued.result, None, "{name}");
    assert!(
        queued.prepare_bars.is_empty(),
        "{name}: its host was barred"
    );
    assert_eq!(
        queued.attempt.retry_not_before(),
        Some(now),
        "{name}: at once"
    );
    let attempt = queued
        .attempt
        .history()
        .last()
        .expect("the attempt is kept");
    assert_eq!(
        (attempt.number, attempt.retried, attempt.end.outcome),
        (1, true, AttemptOutcome::Failed),
        "{name}"
    );
    assert_eq!(attempt.end.reason, Some(ResultReason::Memory), "{name}");
    assert_eq!(queued.queue.code(), QueueCode::WaitingForRetry, "{name}");
    assert_eq!(
        queued.queue.detail(),
        "attempt 1 on host host-a ended: the kernel killed it at its own memory limit, booked \
         1024 MiB; attempt 2 books at least 3072 MiB and may be placed now",
        "{name}"
    );
    let allocation = rig.jobs.get_allocation(&id).expect("reads").expect("kept");
    assert_eq!(allocation.step, AllocationStep::Releasing, "{name}");
    let queue = rig.jobs.dispatch_queue(&host("host-a")).expect("reads");
    assert!(
        queue.is_empty(),
        "{name}: a stop was queued for an end its host reported: {queue:?}"
    );
    rig.jobs
        .free(&id, EndReason::Memory)
        .expect("frees the attempt's allocation");
    place_and_run(&rig, &id);
    let placed = job_of(&rig, &id);
    assert_eq!(
        (placed.attempt.number(), placed.attempt.policy_number()),
        (2, 1),
        "{name}: the policy counted the retry for memory"
    );
    assert_eq!(placed.retry_memory_bytes, Some(3 << 30), "{name}: kept");
}

/// A retry for memory is refused as the move from the job's state to queued, writing nothing, for
/// a job that is queued, one with a cancel asked for, an end that is not a kill for memory, and a
/// booking no larger than an earlier retry for memory asked for; a booking larger than that is
/// taken. Catches a retry that loops at one booking, one that ignores a cancel, one that takes
/// another end outside the policy, and one that writes before it refuses.
pub fn a_retry_for_memory_is_refused_unless_its_booking_grows<B: Backend>(backend: &B) {
    let name = "a_retry_for_memory_is_refused_unless_its_booking_grows";
    let rig = rig(backend);
    let queued = rig.queue("mr-queued");
    let asked = running(&rig, "mr-asked", spec_with(None));
    rig.jobs
        .request_cancel(&asked)
        .expect("a running job's cancel");
    let other = running(&rig, "mr-other", spec_with(None));
    let again = running(&rig, "mr-again", spec_with(None));
    rig.jobs
        .retry_for_memory(&again, killed(), 1 << 30, 2 << 30)
        .expect("the first retry for memory");
    rig.jobs.free(&again, EndReason::Memory).expect("frees");
    place_and_run(&rig, &again);
    rig.tick();
    let cases = [
        (&queued, killed(), 2u64 << 30, JobState::Queued),
        (&asked, killed(), 2 << 30, JobState::Running),
        (&other, timed_out(), 2 << 30, JobState::Running),
        (&again, killed(), 2 << 30, JobState::Running),
        (&again, killed(), 1 << 30, JobState::Running),
    ];
    for (id, end, at_least, from) in cases {
        let before = rig.snapshot();
        assert_eq!(
            rig.jobs
                .retry_for_memory(id, end.clone(), 2 << 30, at_least),
            Err(JobStoreError::IllegalTransition {
                id: id.clone(),
                from,
                to: JobState::Queued,
            }),
            "{name}: {id} {end:?} {at_least}"
        );
        assert_eq!(rig.snapshot(), before, "{name}: {id} changed the store");
    }
    let grown = rig
        .jobs
        .retry_for_memory(&again, killed(), 2 << 30, 4 << 30)
        .expect("a booking larger than the last asked for");
    assert_eq!(grown.retry_memory_bytes, Some(4 << 30), "{name}");
    assert_eq!(grown.attempt.history().len(), 2, "{name}");
}

/// A job whose retry policy allows two attempts keeps both after a retry for memory: a start that
/// timed out on the attempt after it is retried under the policy, and one on the attempt after
/// that is not, the policy's two attempts spent. Catches a retry for memory counted against
/// `max_attempts`.
pub fn a_retry_for_memory_leaves_the_policy_its_whole_budget<B: Backend>(backend: &B) {
    let name = "a_retry_for_memory_leaves_the_policy_its_whole_budget";
    let rig = rig(backend);
    let id = running(&rig, "mr-budget", spec_with(Some(policy(2))));
    rig.jobs
        .retry_for_memory(&id, killed(), 1 << 30, 2 << 30)
        .expect("a kill for memory");
    rig.jobs.free(&id, EndReason::Memory).expect("frees");
    place_and_run(&rig, &id);
    let not_before = StoreTime::from_duration(Duration::from_secs(1));
    rig.jobs
        .retry_txn(&id, timed_out(), not_before)
        .expect("the policy's first attempt leaves its second");
    rig.jobs.free(&id, EndReason::StartTimeout).expect("frees");
    place_and_run(&rig, &id);
    let job = job_of(&rig, &id);
    assert_eq!(
        (job.attempt.number(), job.attempt.policy_number()),
        (3, 2),
        "{name}"
    );
    assert_eq!(
        rig.jobs.retry_txn(&id, timed_out(), not_before),
        Err(JobStoreError::IllegalTransition {
            id: id.clone(),
            from: JobState::Running,
            to: JobState::Queued,
        }),
        "{name}: the policy's attempts are spent"
    );
}

/// A retry for its host's memory with more memory of a running job with no retry policy queues its
/// next attempt at once: the attempt in its history as a failed, retried kill for host memory, the
/// least memory its later attempts book kept on the job, its host barred for the retry's bar, its
/// queue status waiting for the retry with a detail naming both bookings in MiB, and the policy's
/// count of the attempt that follows still 1. A second such retry asking for less than the first
/// keeps the first's least. Catches a host-memory retry that needs a policy, keeps its host, loses
/// or lowers the memory its next attempt books, or charges the policy for it.
pub fn a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least<B: Backend>(
    backend: &B,
) {
    let name = "a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least";
    let rig = rig(backend);
    let id = running(&rig, "hmr-taken", spec_with(None));
    let now = rig.store.now().expect("the store's clock");
    let queued = rig
        .jobs
        .retry_for_host_memory(&id, host_killed(), 1 << 30, 3 << 30)
        .expect("a kill for host memory is run again with no policy");
    assert_eq!(
        job_of(&rig, &id),
        queued,
        "{name}: what it answered is stored"
    );
    assert_eq!(queued.state, JobState::Queued, "{name}");
    assert_eq!(queued.retry_memory_bytes, Some(3 << 30), "{name}");
    assert_eq!(
        queued.prepare_bars.get(&host("host-a")),
        Some(&Exclusion::Until(now.saturating_add(RETRY_HOST_BAR))),
        "{name}: its host is barred"
    );
    assert_eq!(
        queued.attempt.retry_not_before(),
        Some(now),
        "{name}: at once"
    );
    let attempt = queued
        .attempt
        .history()
        .last()
        .expect("the attempt is kept");
    assert_eq!(
        (attempt.number, attempt.retried, attempt.end.outcome),
        (1, true, AttemptOutcome::Failed),
        "{name}"
    );
    assert_eq!(attempt.end.reason, Some(ResultReason::HostMemory), "{name}");
    assert_eq!(queued.queue.code(), QueueCode::WaitingForRetry, "{name}");
    assert_eq!(
        queued.queue.detail(),
        "attempt 1 on host host-a ended: the kernel ended it for its host's memory, booked \
         1024 MiB; attempt 2 books at least 3072 MiB and may be placed now",
        "{name}"
    );
    rig.jobs
        .free(&id, EndReason::Memory)
        .expect("frees the attempt's allocation");
    place_and_run(&rig, &id);
    let placed = job_of(&rig, &id);
    assert_eq!(
        (placed.attempt.number(), placed.attempt.policy_number()),
        (2, 1),
        "{name}: the policy counted the retry for host memory"
    );
    let again = rig
        .jobs
        .retry_for_host_memory(&id, host_killed(), 3 << 30, 2 << 30)
        .expect("a second kill for host memory");
    assert_eq!(
        again.retry_memory_bytes,
        Some(3 << 30),
        "{name}: the least is never lowered"
    );
    assert_eq!(
        again.queue.detail(),
        "attempt 2 on host host-a ended: the kernel ended it for its host's memory, booked \
         3072 MiB; attempt 3 books at least 3072 MiB and may be placed now",
        "{name}"
    );
    a_host_memory_retry_with_more_memory_is_refused_unless_its_end_is_one(&rig);
}

/// A retry for its host's memory with more memory is refused as the move from the job's state to
/// queued, writing nothing, for a job that is queued, one with a cancel asked for, and an end that
/// is not a kill for host memory (a kill at its own limit, a start that timed out). Catches a
/// retry that ignores a cancel, one that takes another end outside the policy, and one that writes
/// before it refuses. Run by
/// [`a_host_memory_retry_with_more_memory_bars_its_host_and_keeps_the_larger_least`].
fn a_host_memory_retry_with_more_memory_is_refused_unless_its_end_is_one<S: Store>(rig: &Rig<S>) {
    let name = "a_host_memory_retry_with_more_memory_is_refused_unless_its_end_is_one";
    let queued = rig.queue("hmr-queued");
    let asked = running(rig, "hmr-asked", spec_with(None));
    rig.jobs
        .request_cancel(&asked)
        .expect("a running job's cancel");
    let other = running(rig, "hmr-other", spec_with(None));
    rig.tick();
    let cases = [
        (&queued, host_killed(), JobState::Queued),
        (&asked, host_killed(), JobState::Running),
        (&other, killed(), JobState::Running),
        (&other, timed_out(), JobState::Running),
    ];
    for (id, end, from) in cases {
        let before = rig.snapshot();
        assert_eq!(
            rig.jobs
                .retry_for_host_memory(id, end.clone(), 1 << 30, 2 << 30),
            Err(JobStoreError::IllegalTransition {
                id: id.clone(),
                from,
                to: JobState::Queued,
            }),
            "{name}: {id} {end:?}"
        );
        assert_eq!(rig.snapshot(), before, "{name}: {id} changed the store");
    }
}
