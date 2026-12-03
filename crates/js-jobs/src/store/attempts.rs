//! A job's next attempt ([`JobStore::retry_txn`]) and the row of an attempt that ran
//! ([`JobStore::attempt_row`]) (`docs/design/job-retry-and-completion-callback.md`, sections
//! 3.2, 3.5, 3.7 and 3.8).
//!
//! The retry is the one move of a live job back to queued after it was placed for a run, an
//! operation of its own beside [`JobStore::end_job`] and outside the moves a job's state
//! allows, as the requeues before a run are: nothing else moves a job that ran back to the
//! queue, and only a job whose retry policy has attempts left ([`JobStore::retry_txn`]), or whose
//! attempt the kernel ended for its host's memory (whatever its policy and however often, as
//! booked, [`JobStore::retry_txn`], or with more memory, [`JobStore::retry_for_host_memory`]), or
//! whose attempt the kernel killed at its own memory limit ([`JobStore::retry_for_memory`]) can
//! take it. The decision of whether an attempt retries is the caller's (`js_types::decide`,
//! [`crate::memory_retry()`], [`crate::host_memory_retry()`]); the store carries it out in one
//! commit, so the job never reads as ended between two attempts.

use std::collections::BTreeMap;

use js_state::{Cond, Store, StoreTime, Txn, Version};
use js_types::{HostId, QueueNote};

use super::index::put_job;
use super::{JobStore, ensure};
use crate::attempt::{
    AttemptRecord, AttemptRow, AttemptTrail, RETRY_HOST_BAR, host_memory_retry_note,
    memory_retry_note, retry_barred, retry_note,
};
use crate::codec::decode_attempt_row;
use crate::error::JobStoreError;
use crate::ids::{IdSource, JobId};
use crate::keys;
use crate::record::{Exclusion, JobRecord, JobState};
use crate::result::ResultReason;

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// Ends the current attempt of the job `id` as `end` says and queues its next attempt,
    /// placeable from `not_before`, in one commit beside [`JobStore::end_job`]'s, and answers
    /// the job as queued. In that commit:
    ///
    /// - the attempt goes into the job's history as retried, its host into the hosts that held
    ///   an attempt, and its row is written (`attempt/<id>/<n>`); the job's host, placement and
    ///   start times, result and refusal code, which were the attempt's, are cleared;
    /// - the counts a requeue before a run keeps (the failed prepares, the held and the
    ///   capacity refusals) start again from none, so the next attempt has its own bounds, and
    ///   the attempt's host is kept off the job until the store's clock now plus
    ///   [`RETRY_HOST_BAR`], unless a bar it already has keeps it off at least as long
    ///   ([`retry_barred`]);
    /// - the job is queued again with `not_before` as its
    ///   [`AttemptTrail::retry_not_before`], keeping its priority and its submit time, so its
    ///   place in the queue, and its queue status says it waits for its retry
    ///   (`WAITING_FOR_RETRY`), with a `RETRY_SCHEDULED` event that names the attempt's host and
    ///   says how the attempt ended and how long the wait is (from now to `not_before`);
    /// - its allocation moves to releasing and its start leaves its host's dispatch queue, with
    ///   a stop queued where the start may have reached the host for an end the server decided
    ///   (a start that timed out, a host lost), exactly as [`JobStore::end_job`] does.
    ///
    /// The job keeps its files' contents and gets no retention end: it has not ended. The
    /// attempt number stays the one that ended until the next placement counts the next.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`] when there is no job `id`;
    /// [`JobStoreError::IllegalTransition`] from the job's state to queued when the job is not
    /// placed, starting or running, a cancel was asked for (a cancel wins: the job never starts
    /// another attempt), or no attempt is left after the current one: an attempt the kernel
    /// ended for its host's memory ([`ResultReason::HostMemory`]) always leaves one, whatever
    /// the job's retry policy; any other, while its retry policy leaves one after the current one
    /// as it counts them ([`AttemptTrail::policy_number`], the host-memory attempts left out; a
    /// job without a policy has [`crate::JobSpec::requeue_policy`]: `1 +`
    /// [`crate::FARM_REQUEUES`] attempts); [`JobStoreError::Stale`] when the job or its
    /// allocation changed before the commit; as for any read and write.
    pub fn retry_txn(
        &self,
        id: &JobId,
        end: AttemptRecord,
        not_before: StoreTime,
    ) -> Result<JobRecord, JobStoreError> {
        let (job, version) = self.job_row(id)?;
        let live = matches!(
            job.state,
            JobState::Placed | JobState::Starting | JobState::Running
        );
        let left = match end.reason {
            // Run again outside the policy, however often: the kill was the host's.
            Some(ResultReason::HostMemory) => true,
            _ => {
                let counted = job.attempt.policy_number();
                job.spec.requeue_policy().max_attempts > counted
            }
        };
        let host = retryable_host(&job, live & left)?;
        let now = self.store.now()?;
        let until = now.saturating_add(RETRY_HOST_BAR);
        let prepare_bars = retry_barred(job.prepare_bars.clone(), &host, until);
        let note = retry_note(&host, &end, job.attempt.number(), not_before.since(now));
        let retry = Requeue {
            end,
            not_before,
            note,
            prepare_bars,
            retry_memory_bytes: job.retry_memory_bytes,
        };
        self.requeue(job, version, retry, now)
    }

    /// Ends the current attempt of the job `id`, which the kernel killed at its own memory limit
    /// while it booked `booked` bytes, as `end` says, and queues its next attempt, placeable at
    /// once and booking at least `at_least` bytes ([`JobRecord::retry_memory_bytes`]): what
    /// [`crate::memory_retry()`] decided. The commit is [`JobStore::retry_txn`]'s, except that
    /// the retry needs no retry policy and leaves it every attempt (a later
    /// [`AttemptTrail::policy_number`] does not count this one), the attempt's host is not barred
    /// (the kill was the booking's, not the host's) and the queue note says what the attempt
    /// booked and what the next books ([`memory_retry_note`]).
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`] when there is no job `id`;
    /// [`JobStoreError::IllegalTransition`] from the job's state to queued when the job is not
    /// placed, starting or running, a cancel was asked for, `end` is not a kill at the job's own
    /// memory limit (its reason is not `Memory`), or `at_least` is not above what an earlier
    /// retry for memory asked for (the booking of each retry for memory grows, which bounds them);
    /// [`JobStoreError::Stale`] when the job or its allocation changed before the commit; as for
    /// any read and write.
    pub fn retry_for_memory(
        &self,
        id: &JobId,
        end: AttemptRecord,
        booked: u64,
        at_least: u64,
    ) -> Result<JobRecord, JobStoreError> {
        let (job, version) = self.job_row(id)?;
        let live = matches!(
            job.state,
            JobState::Placed | JobState::Starting | JobState::Running
        );
        let memory = end.reason == Some(ResultReason::Memory);
        let grows = job.retry_memory_bytes.is_none_or(|asked| at_least > asked);
        let host = retryable_host(&job, live & memory & grows)?;
        let now = self.store.now()?;
        let note = memory_retry_note(&host, job.attempt.number(), booked, at_least);
        let retry = Requeue {
            end,
            not_before: now,
            note,
            prepare_bars: job.prepare_bars.clone(),
            retry_memory_bytes: Some(at_least),
        };
        self.requeue(job, version, retry, now)
    }

    /// Ends the current attempt of the job `id`, which the kernel ended for its host's memory
    /// while it booked `booked` bytes, as `end` says, and queues its next attempt, placeable at
    /// once and booking at least `at_least` bytes ([`JobRecord::retry_memory_bytes`], never
    /// lowered by it): what [`crate::host_memory_retry()`] decided. The commit is
    /// [`JobStore::retry_txn`]'s for such an attempt (no retry policy needed, the attempt left out
    /// of the policy's count, the attempt's host barred for [`RETRY_HOST_BAR`]), except that the
    /// job keeps the larger least and the queue note says what the attempt booked and what the
    /// next books ([`host_memory_retry_note`]).
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`] when there is no job `id`;
    /// [`JobStoreError::IllegalTransition`] from the job's state to queued when the job is not
    /// placed, starting or running, a cancel was asked for, or `end` is not a kill for its host's
    /// memory (its reason is not `HostMemory`); [`JobStoreError::Stale`] when the job or its
    /// allocation changed before the commit; as for any read and write.
    pub fn retry_for_host_memory(
        &self,
        id: &JobId,
        end: AttemptRecord,
        booked: u64,
        at_least: u64,
    ) -> Result<JobRecord, JobStoreError> {
        let (job, version) = self.job_row(id)?;
        let live = matches!(
            job.state,
            JobState::Placed | JobState::Starting | JobState::Running
        );
        let host_memory = end.reason == Some(ResultReason::HostMemory);
        let host = retryable_host(&job, live & host_memory)?;
        let now = self.store.now()?;
        let until = now.saturating_add(RETRY_HOST_BAR);
        let prepare_bars = retry_barred(job.prepare_bars.clone(), &host, until);
        let at_least = job.retry_memory_bytes.unwrap_or(0).max(at_least);
        let note = host_memory_retry_note(&host, job.attempt.number(), booked, at_least);
        let retry = Requeue {
            end,
            not_before: now,
            note,
            prepare_bars,
            retry_memory_bytes: Some(at_least),
        };
        self.requeue(job, version, retry, now)
    }

    /// The commit of a retry of `job`, read at `version`, as `retry` says at `now` (the list of
    /// [`JobStore::retry_txn`]): the job queued again with its attempt closed as retried and its
    /// allocation released, a stop queued where the start may have reached the host for an end
    /// the server decided.
    fn requeue(
        &self,
        job: JobRecord,
        version: Version,
        retry: Requeue,
        now: StoreTime,
    ) -> Result<JobRecord, JobStoreError> {
        let stop = !retry.end.told_by_host();
        let mut queue = job.queue.clone();
        queue.apply(&retry.note, now);
        let attempt = AttemptTrail::closed(&job, retry.end, now, true).waiting(retry.not_before);
        let queued = JobRecord {
            state: JobState::Queued,
            host: None,
            placed_at: None,
            started_at: None,
            result: None,
            start_failure_detail: None,
            failed_prepares: 0,
            prepare_bars: retry.prepare_bars,
            held_refusals: Vec::new(),
            capacity_refusals: Vec::new(),
            input_refusals: Vec::new(),
            attempt,
            queue,
            retry_memory_bytes: retry.retry_memory_bytes,
            ..job.clone()
        };
        let txn = put_job(Txn::new(), Some(&job), &queued, Cond::Version(version))?;
        let txn = self.released(txn, &job, stop, now)?;
        self.commit(&job.id, txn)?;
        Ok(queued)
    }

    /// The row of attempt `attempt` (counted from 1) of the job `id`: its host and when it
    /// was placed and ended. `None` for an attempt that never ran, or has not ended: 0, one
    /// past the job's current attempt, the current attempt while it runs, and an attempt the
    /// job ended while it waited for. A row an earlier job of the same id left (placed before
    /// this job was submitted) is none of this job's, and is `None` too.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`] when there is no job `id`; [`JobStoreError::UnknownRow`]
    /// or [`JobStoreError::Corrupt`] when the job's row or the attempt's cannot be read (an
    /// attempt's row that names another job or number is corrupt); a store error when a row
    /// cannot be read.
    pub fn attempt_row(
        &self,
        id: &JobId,
        attempt: u32,
    ) -> Result<Option<AttemptRow>, JobStoreError> {
        let (job, _) = self.job_row(id)?;
        if (attempt == 0) | (attempt > job.attempt.number()) {
            return Ok(None);
        }
        let key = keys::attempt(id, attempt);
        let Some(row) = self.store.get(&key)? else {
            return Ok(None);
        };
        let (named, number, found) =
            decode_attempt_row(&row.value).map_err(|why| JobStoreError::row(&key, why))?;
        let corrupt = JobStoreError::Corrupt {
            key,
            why: crate::DecodeError::WrongKey,
        };
        ensure((named == *id) & (number == attempt), corrupt)?;
        Ok((found.placed_at >= job.submitted_at).then_some(found))
    }
}

/// What a retry writes beside the job's move to queued ([`JobStore::requeue`]).
struct Requeue {
    /// How the attempt ended.
    end: AttemptRecord,
    /// When the next attempt may be placed.
    not_before: StoreTime,
    /// The queue note the retry records.
    note: QueueNote,
    /// The hosts the job is kept off from now on.
    prepare_bars: BTreeMap<HostId, Exclusion>,
    /// The least memory the job's later attempts book.
    retry_memory_bytes: Option<u64>,
}

/// The host of `job`'s current attempt when `retryable` and no cancel was asked for (a cancel
/// wins: the job never starts another attempt).
///
/// # Errors
/// [`JobStoreError::IllegalTransition`] from the job's state to queued otherwise, or when the job
/// holds no host.
fn retryable_host(job: &JobRecord, retryable: bool) -> Result<HostId, JobStoreError> {
    job.host
        .clone()
        .filter(|_| retryable & !job.cancel_requested)
        .ok_or_else(|| JobStoreError::IllegalTransition {
            id: job.id.clone(),
            from: job.state,
            to: JobState::Queued,
        })
}
