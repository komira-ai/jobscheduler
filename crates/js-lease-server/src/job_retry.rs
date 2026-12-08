//! Whether an attempt that ended is followed by another
//! (`docs/design/job-retry-and-completion-callback.md`, sections 3.2 to 3.4).
//!
//! An attempt is one placement of a job. Every path that ends a placed, starting or running
//! job for its host's sake asks here first ([`next`]): a result its host listed (a refused
//! start, [`crate::per_job`]), a start that timed out ([`crate::job_expiry`]), and both ways a
//! host is lost ([`crate::job_loss`]). The answer is [`js_types::decide`]'s, given the
//! job's retry policy, how the attempt ended ([`attempt_end`]), the attempt's number and the
//! job's id: only a start failure for a cause of the host and a lost host retry, and only
//! while the policy leaves an attempt after the current one. A job with no policy of its own is
//! requeued so too, under [`js_jobs::JobSpec::requeue_policy`]: at once, up to
//! [`js_jobs::FARM_REQUEUES`] times (Slurm's requeue on a node failure,
//! `docs/design/queue-place.md`, section 4). A job with a cancel asked for (a cancel wins), and
//! one that is not placed, starting or running (a late report of an attempt already retried),
//! has none, and ends as it did before.
//!
//! A retry ([`retry`]) is [`js_jobs::JobStore::retry_txn`]: in one commit the attempt goes into
//! the job's history, its host is barred for 15 minutes, its allocation moves to releasing, and
//! the job is queued again, placeable once the wait [`js_types::decide`] gave has passed
//! from the store's clock now. The job has not ended: it keeps its files, gets no retention end
//! and its callback stays armed. The placement that follows waits for the wait and for the
//! previous allocation to be freed (`js_sched_placer`'s `jobs_retry`).
//!
//! An attempt the kernel killed at its own memory limit runs the job again outside its retry
//! policy ([`end_or_retry`], `docs/design/job-retry-and-completion-callback.md`,
//! section 3.3): when [`js_jobs::memory_retry()`] says the booking was at fault and a larger one
//! can be booked, the job is queued again at once, booking at least twice what the attempt was
//! killed at ([`js_jobs::JobStore::retry_for_memory`]), whatever its policy, and the policy
//! counts its attempts without it ([`js_jobs::AttemptTrail::policy_number`]). Otherwise the job
//! ends as before: failed, for memory.
//!
//! One more end retries outside the policy (`docs/design/memory-over-time.md`, build step 1a):
//! an attempt the kernel ended for its host's memory ([`JobEnd::HostMemory`]), which was not the
//! job's fault. It is retried at once on another host ([`retry_host_memory`]), whatever the job's
//! policy and with none, under the same gates and however often, a job whose memory the service
//! sizes booking at least twice the larger of what the attempt booked and held
//! ([`js_jobs::host_memory_retry()`], [`js_jobs::JobStore::retry_for_host_memory`]). A host-memory
//! end ends the job only when a cancel was asked for (a cancel wins, and the job ends for its host's
//! memory as before) or when the attempt alone held all a booking that could not grow, which ends
//! it failed for memory (`Memory`), its own. The policy does not count those attempts either.
//!
//! Each retry is counted by how its attempt ended (`js_job_retries_total`: a start failure, a
//! lost host, memory or host memory), and each end that would have retried under the policy with
//! an attempt left (`js_job_attempts_exhausted_total`).

use std::time::Duration;

use js_jobs::{
    AttemptRecord, Booked, HostMemoryRetry, JobEnd, JobId, JobRecord, JobState, JobStoreError,
    MemoryRetry, StartFailure, host_memory_retry, memory_retry,
};
use js_types::{AttemptEnd, Decision, RetryPolicy, decide};
use tracing::info;

use crate::job_store::ServerJobs;
use crate::metrics::{MetricsSink, RetryOutcome};

/// What follows an attempt that ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Next {
    /// Another attempt, placeable `wait` after the retry.
    Retry {
        /// The wait before the next attempt may be placed.
        wait: Duration,
    },
    /// The job ends. `exhausted`: the end is one that retries, but the job's retry policy left
    /// no attempt after this one.
    End {
        /// Whether the policy's attempts ran out.
        exhausted: bool,
    },
}

/// How an attempt that ended as `end` ended, as the retry decision classes it: an agent's
/// refusal by its code, the part of the job's detail before its first `:` (a refusal that sent
/// a job back too often names its hosts after the code); a refusal without a code is the
/// host's, as a code this server does not know is.
pub(crate) fn attempt_end(end: &JobEnd) -> AttemptEnd {
    match end {
        JobEnd::Exited { exit_code: 0, .. } => AttemptEnd::Succeeded,
        JobEnd::Exited { .. } => AttemptEnd::Exited,
        JobEnd::WallLimit { .. } => AttemptEnd::WallLimit,
        JobEnd::Memory { .. } => AttemptEnd::Memory,
        JobEnd::HostMemory { .. } => AttemptEnd::HostMemory,
        JobEnd::InputFailed { .. } => AttemptEnd::InputFailed,
        JobEnd::Cancelled { .. } => AttemptEnd::Cancelled,
        // A silent host's loss is never offered for a retry ([`crate::job_loss::lose_silent`]
        // ends it without asking); classed with the other losses of a host.
        JobEnd::Lost | JobEnd::HostSilent => AttemptEnd::HostLost,
        JobEnd::FailedToStart(failure) => start_failed(*failure, ""),
        JobEnd::Refused { failure, detail } => {
            let code = detail.split(':').next().unwrap_or_default();
            start_failed(*failure, code)
        }
    }
}

/// How a start that failed for `failure`, refused with the agent's `code` (empty for none),
/// ended.
fn start_failed(failure: StartFailure, code: &str) -> AttemptEnd {
    match failure {
        StartFailure::NoCapacity => AttemptEnd::NoCapacity,
        StartFailure::StartTimeout => AttemptEnd::StartTimeout,
        StartFailure::ExclusiveNotReady => AttemptEnd::ExclusiveNotReady,
        StartFailure::InputUnavailable => AttemptEnd::InputUnavailable,
        StartFailure::AgentRefused => AttemptEnd::AgentRefused {
            code: code.to_owned(),
        },
    }
}

/// Whether `end` is a start its host refused for a cause of the host ([`crate::host_starts`]):
/// a start failure that a policy of every attempt would retry. A start refused for the job's own
/// fault, which every host would refuse, is not; nor is a start refused for capacity, nor one of
/// the refusals that send a job back to the queue by design, even when it ends the job (its
/// bound spent, or a cancel asked for, [`crate::job_held::requeues_by_design`]), nor any end of a
/// job that started (`job` is the job's id, which the decision reads).
pub(crate) fn host_refused(end: &JobEnd, job: &JobId) -> bool {
    let start = match end {
        JobEnd::FailedToStart(_) => true,
        JobEnd::Refused { detail, .. } => !crate::job_held::requeues_by_design(detail),
        _ => false,
    };
    let every = RetryPolicy {
        max_attempts: u32::MAX,
        initial_backoff: None,
        max_backoff: None,
    };
    start & (decide(&every, &attempt_end(end), 1, job) != Decision::End)
}

/// What follows the current attempt of `job` when it ends as `end` (see the module docs):
/// [`Next::Retry`] when the job is placed, starting or running with no cancel asked for and
/// either `end` is a kill for its host's memory (no wait, however many such attempts were
/// retried before), or its policy (its own, else the farm's requeue,
/// [`js_jobs::JobSpec::requeue_policy`]) retries the end and leaves an attempt after this one
/// (its attempts counted by [`js_jobs::AttemptTrail::policy_number`], without those run again
/// outside it; the wait the policy gives); [`Next::End`] otherwise, `exhausted` when only the
/// policy's attempts ran out.
pub(crate) fn next(job: &JobRecord, end: &JobEnd) -> Next {
    if let JobEnd::HostMemory { .. } = end {
        return match open(job) {
            true => Next::Retry {
                wait: Duration::ZERO,
            },
            false => Next::End { exhausted: false },
        };
    }
    if !open(job) {
        return Next::End { exhausted: false };
    }
    let policy = job.spec.requeue_policy();
    let (end, number) = (attempt_end(end), job.attempt.policy_number());
    match decide(&policy, &end, number, &job.id) {
        Decision::Retry { wait } => Next::Retry { wait },
        Decision::End => {
            // The same end under a policy with every attempt left: whether the end retries.
            let more = RetryPolicy {
                max_attempts: u32::MAX,
                ..policy
            };
            let retries = decide(&more, &end, number, &job.id) != Decision::End;
            Next::End { exhausted: retries }
        }
    }
}

/// Whether `job` may start another attempt: it is placed, starting or running (a report of an
/// attempt already retried finds it queued), and no cancel was asked for (a cancel wins).
fn open(job: &JobRecord) -> bool {
    let live = matches!(
        job.state,
        JobState::Placed | JobState::Starting | JobState::Running
    );
    live & !job.cancel_requested
}

/// Runs `job` again with more memory when the kernel killed its current attempt at its own memory
/// limit holding at most `held` bytes and [`js_jobs::memory_retry()`] says the booking was at
/// fault and a larger one follows: the job is queued again at once, booking at least what the
/// rule says ([`js_jobs::JobStore::retry_for_memory`]), the retry is counted (`memory`) and the
/// job is answered as queued. `None` when the job is not open to another attempt, holds no
/// allocation, or the rule ends it (logged with why): the end is then the policy's, which never
/// retries a kill for memory.
///
/// # Errors
/// As [`js_jobs::JobStore::get_allocation`] and [`js_jobs::JobStore::retry_for_memory`].
fn retry_memory(
    jobs: &ServerJobs,
    job: &JobRecord,
    end: &JobEnd,
    held: Option<u64>,
    metrics: &dyn MetricsSink,
) -> Result<Option<JobRecord>, JobStoreError> {
    if !open(job) {
        return Ok(None);
    }
    let Some(allocation) = jobs.get_allocation(&job.id)? else {
        return Ok(None);
    };
    let attempt = job.attempt.number();
    match memory_retry(job, allocation.booked, held) {
        MemoryRetry::Retry { booked, at_least } => {
            let record = AttemptRecord::of_end(end);
            let queued = jobs.retry_for_memory(&job.id, record, booked, at_least)?;
            metrics.job_retried(RetryOutcome::Memory);
            info!(job = %job.id, attempt, booked, at_least, "the kernel killed an attempt at its own memory limit; the job's next attempt is queued with more memory");
            Ok(Some(queued))
        }
        MemoryRetry::End(why) => {
            info!(job = %job.id, attempt, ?why, "the kernel killed an attempt at its own memory limit; the job is not run again");
            Ok(None)
        }
    }
}

/// Runs `job` again when the kernel ended its current attempt, booked as its allocation says, for
/// its host's memory holding at most `held` bytes: [`js_jobs::host_memory_retry()`] decides. A
/// retry with more memory is [`js_jobs::JobStore::retry_for_host_memory`]; one as booked (a job
/// its client sized, or one holding no allocation to step up from) is [`retry`]'s. Either is
/// counted (`host-memory`) and answers the job as queued. `None` when the job is not open to
/// another attempt: the end is then [`next`]'s, as before. [`HostMemorySettled::EndForMemory`]
/// (logged with why) when the rule ends the job: the attempt alone held all it could be booked.
///
/// # Errors
/// As [`js_jobs::JobStore::get_allocation`], [`js_jobs::JobStore::retry_for_host_memory`] and
/// [`retry`].
fn retry_host_memory(
    jobs: &ServerJobs,
    job: &JobRecord,
    end: &JobEnd,
    held: Option<u64>,
    metrics: &dyn MetricsSink,
) -> Result<Option<HostMemorySettled>, JobStoreError> {
    if !open(job) {
        return Ok(None);
    }
    let attempt = job.attempt.number();
    let booked = jobs
        .get_allocation(&job.id)?
        .map(|allocation| allocation.booked);
    let rule = booked.map_or(HostMemoryRetry::Retry { at_least: None }, |booked| {
        host_memory_retry(job, booked, held)
    });
    let raise = match (rule, booked) {
        (HostMemoryRetry::End(why), _) => {
            info!(job = %job.id, attempt, ?why, ?held, "the kernel ended an attempt for its host's memory, and the attempt alone held all it could be booked; the job ends for memory");
            return Ok(Some(HostMemorySettled::EndForMemory));
        }
        (
            HostMemoryRetry::Retry {
                at_least: Some(at_least),
            },
            Some(Booked::Shape { memory_bytes, .. }),
        ) => Some((memory_bytes, at_least)),
        (HostMemoryRetry::Retry { .. }, _) => None,
    };
    let Some((booked, at_least)) = raise else {
        let queued = retry(jobs, job, end, Duration::ZERO, metrics)?;
        return Ok(Some(HostMemorySettled::Retried(Box::new(queued))));
    };
    let record = AttemptRecord::of_end(end);
    let queued = jobs.retry_for_host_memory(&job.id, record, booked, at_least)?;
    metrics.job_retried(RetryOutcome::HostMemory);
    info!(job = %job.id, attempt, booked, at_least, "the kernel ended an attempt for its host's memory; the job's next attempt is queued on another host with more memory");
    Ok(Some(HostMemorySettled::Retried(Box::new(queued))))
}

/// What [`retry_host_memory`] made of an attempt the kernel ended for its host's memory.
enum HostMemorySettled {
    /// The job's next attempt was queued.
    Retried(Box<JobRecord>),
    /// The job is to end failed for memory: the attempt alone held all it could be booked.
    EndForMemory,
}

/// Queues the next attempt of `job`, whose current attempt ended as `end`, placeable `wait`
/// from the store's clock now ([`js_jobs::JobStore::retry_txn`]), counts the retry by how the
/// attempt ended and answers the job as queued.
///
/// # Errors
/// As [`js_jobs::JobStore::retry_txn`]: [`JobStoreError::IllegalTransition`] when the job moved
/// on (it ended, or a cancel was asked for) since it was read, [`JobStoreError::Stale`] when it
/// changed before the commit; nothing is written or counted.
pub(crate) fn retry(
    jobs: &ServerJobs,
    job: &JobRecord,
    end: &JobEnd,
    wait: Duration,
    metrics: &dyn MetricsSink,
) -> Result<JobRecord, JobStoreError> {
    let not_before = jobs.now()?.saturating_add(wait);
    let queued = jobs.retry_txn(&job.id, AttemptRecord::of_end(end), not_before)?;
    let outcome = match end {
        JobEnd::Lost | JobEnd::HostSilent => RetryOutcome::HostLost,
        JobEnd::HostMemory { .. } => RetryOutcome::HostMemory,
        _ => RetryOutcome::StartFailed,
    };
    metrics.job_retried(outcome);
    let attempt = job.attempt.number();
    info!(job = %job.id, attempt, ?outcome, ?wait, "an attempt ended in a way that retries; the job's next attempt is queued");
    Ok(queued)
}

/// What [`end_or_retry`] made of an attempt.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Settled {
    /// The job ended: the record [`js_jobs::JobStore::end_job`] answered (a job another writer
    /// ended first keeps that end).
    Ended(JobRecord),
    /// The job's next attempt was queued.
    Retried(JobRecord),
}

/// Ends the current attempt of `job` as `end`: for a kill at the job's own memory limit, the
/// job run again with more memory when the rule allows it ([`retry_memory`]); for a kill for its
/// host's memory, the job run again ([`retry_host_memory`]), or ended for memory when the attempt
/// alone held all it could be booked; else a retry when
/// [`next`] says one follows ([`retry`]), else the job's end ([`js_jobs::JobStore::end_job`], in
/// one commit with its allocation's move to releasing), an end whose policy's attempts ran out
/// counted when it is the one the commit made.
///
/// # Errors
/// As [`retry_memory`], [`retry_host_memory`], [`retry`] or [`js_jobs::JobStore::end_job`].
pub(crate) fn end_or_retry(
    jobs: &ServerJobs,
    job: &JobRecord,
    end: JobEnd,
    metrics: &dyn MetricsSink,
) -> Result<Settled, JobStoreError> {
    if let JobEnd::Memory { output, .. } = &end {
        let held = output.most_memory_bytes();
        if let Some(queued) = retry_memory(jobs, job, &end, held, metrics)? {
            return Ok(Settled::Retried(queued));
        }
    }
    let mut end = end;
    if let JobEnd::HostMemory { exit_code, output } = &end {
        let held = output.most_memory_bytes();
        match retry_host_memory(jobs, job, &end, held, metrics)? {
            Some(HostMemorySettled::Retried(queued)) => return Ok(Settled::Retried(*queued)),
            Some(HostMemorySettled::EndForMemory) => {
                end = JobEnd::Memory {
                    exit_code: *exit_code,
                    output: output.clone(),
                };
            }
            None => {}
        }
    }
    match next(job, &end) {
        Next::Retry { wait } => retry(jobs, job, &end, wait, metrics).map(Settled::Retried),
        Next::End { exhausted } => {
            let state = end.state();
            let ended = jobs.end_job(&job.id, end)?;
            if exhausted & (ended.state == state) {
                metrics.attempts_exhausted();
            }
            Ok(Settled::Ended(ended))
        }
    }
}

#[cfg(test)]
#[path = "job_retry_tests.rs"]
mod tests;
