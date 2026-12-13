//! What one host holds, and the end of a job whose host says it is gone, for the server that
//! serves the host's heartbeats (design sections 5.3, 5.7 and 6.2).

use std::collections::{BTreeMap, BTreeSet};

use js_state::{Cond, Store, Txn, Versioned};
use js_types::HostId;

use super::index::{Span, put_allocation, put_job};
use super::{JobStore, allocation_at, ensure, job_at, with_rows};
use crate::error::JobStoreError;
use crate::ids::{IdSource, JobId};
use crate::keys;
use crate::record::{AllocationRecord, AllocationStep, EndReason, JobRecord, may_move};
use crate::result::{JobEnd, ended};

/// What the store holds of one job ([`JobStore::rows_of_jobs`]): its allocation (a freed one
/// included) and its record, each `None` where the job has no such row, as
/// [`JobStore::get_allocation`] and [`JobStore::get_job`] give them; or the error of the first
/// of the two rows that cannot be read, the allocation's before the job's.
pub type JobRows = Result<(Option<AllocationRecord>, Option<JobRecord>), JobStoreError>;

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// The live (booked and releasing) allocations on `host`, in job id order, each with its
    /// job's record, or `None` for a job whose row was deleted at its retention end (its
    /// allocation is kept as history and may still be releasing). It reads the rows of the
    /// host's on-host entries and the allocation rows this build cannot read, as
    /// [`JobStore::booked_on`] does, and then the live ones' jobs, [`SWEEP_BATCH`] keys to a
    /// read ([`Store::get_many`]), so a host's live jobs cost one read and not one each.
    ///
    /// [`SWEEP_BATCH`]: crate::SWEEP_BATCH
    ///
    /// # Errors
    /// [`JobStoreError::UnknownRow`] or [`JobStoreError::Corrupt`] when a row cannot be read
    /// (a live allocation that cannot be read is not taken as none); the allocations are read
    /// first, so an unreadable allocation row is the error before an unreadable job row;
    /// [`JobStoreError::Store`].
    pub fn live_on(
        &self,
        host: &HostId,
    ) -> Result<Vec<(AllocationRecord, Option<JobRecord>)>, JobStoreError> {
        let mut live = Vec::new();
        let on_host = keys::on_host_prefix(host);
        let spans = [Span::all(&on_host), Span::all(keys::UNREAD_ALLOCATION)];
        for (key, row) in self.indexed_rows(&spans)? {
            let allocation = allocation_at(&key, &row.value)?;
            if allocation.host == *host && allocation.step != AllocationStep::Freed {
                live.push(allocation);
            }
        }
        let wanted: BTreeSet<String> = live.iter().map(|live| keys::job(&live.job)).collect();
        let jobs = self.rows_by_key(wanted)?;
        let with_job = |allocation: AllocationRecord| -> Result<_, JobStoreError> {
            let job = decoded(&jobs, keys::job(&allocation.job), job_at)?;
            Ok((allocation, job))
        };
        live.into_iter().map(with_job).collect()
    }

    /// The allocation and the record of each job of `ids`, in the order of `ids` (an id named
    /// twice is answered twice from one read), as [`JobStore::get_allocation`] and then
    /// [`JobStore::get_job`] read them one job at a time, at a cost that does not grow with the
    /// jobs: every allocation row is read first, then every job row, each [`SWEEP_BATCH`] keys
    /// to a read ([`Store::get_many`]), so a job read here is as new as its allocation or newer.
    /// A row that cannot be read is the error of its job alone ([`JobRows`]), which a caller
    /// meets where it would have read that job by itself.
    ///
    /// [`SWEEP_BATCH`]: crate::SWEEP_BATCH
    ///
    /// # Errors
    /// [`JobStoreError::Store`] when a read fails.
    pub fn rows_of_jobs(&self, ids: &[JobId]) -> Result<Vec<JobRows>, JobStoreError> {
        let allocations = self.rows_by_key(ids.iter().map(keys::allocation).collect())?;
        let jobs = self.rows_by_key(ids.iter().map(keys::job).collect())?;
        let rows_of = |id: &JobId| -> JobRows {
            let allocation = decoded(&allocations, keys::allocation(id), allocation_at)?;
            let job = decoded(&jobs, keys::job(id), job_at)?;
            Ok((allocation, job))
        };
        Ok(ids.iter().map(rows_of).collect())
    }

    /// The rows of `keys` that exist, by key, [`crate::SWEEP_BATCH`] keys to a read.
    fn rows_by_key(
        &self,
        keys: BTreeSet<String>,
    ) -> Result<BTreeMap<String, Versioned>, JobStoreError> {
        let keys: Vec<String> = keys.into_iter().collect();
        Ok(self.rows_at(&keys)?.into_iter().collect())
    }

    /// Ends the job `id` as `end` says and frees its allocation with `reason`, in one
    /// transaction (design section 5.3, the cancel of a job whose host answers that it never
    /// held it, and section 8, row 38): the job takes its end as [`JobStore::end_job`] writes
    /// it, and its booked or releasing allocation becomes freed as [`JobStore::free`] frees
    /// it, so the job and its allocation never disagree and the host is not left booked. A job
    /// that has already ended keeps its first end and only its allocation is freed; an
    /// allocation already freed keeps its first reason; when both are so, nothing is written.
    /// An end this call makes changes the host's dispatch queue as [`JobStore::end_job`]'s does.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`], [`JobStoreError::NoAllocation`];
    /// [`JobStoreError::IllegalTransition`] when the job's state cannot end that way;
    /// [`JobStoreError::Stale`] when either row changed before the commit, or a server handed out
    /// the job's start in between; as for any read and write.
    pub fn end_and_free(
        &self,
        id: &JobId,
        end: JobEnd,
        reason: EndReason,
    ) -> Result<(JobRecord, AllocationRecord), JobStoreError> {
        self.end_and_free_with(id, end, reason, &|_| Vec::new())
    }

    /// [`JobStore::end_and_free`], with the rows `beside` gives for the freed allocation
    /// written in the same transaction when this call frees it, each as `(key, value)`
    /// whatever the key holds, as [`JobStore::free_with`] writes them. For an allocation
    /// already freed `beside` is not called.
    ///
    /// # Errors
    /// As [`JobStore::end_and_free`].
    pub fn end_and_free_with(
        &self,
        id: &JobId,
        end: JobEnd,
        reason: EndReason,
        beside: &super::Beside<'_>,
    ) -> Result<(JobRecord, AllocationRecord), JobStoreError> {
        let (job, job_version) = self.job_row(id)?;
        let (allocation, allocation_version) = self.allocation_row(id)?;
        let now = self.store.now()?;
        let mut txn = Txn::new();
        let fresh = !job.state.is_ended();
        let job = if job.state.is_ended() {
            job
        } else {
            let stop = !super::dispatch::told_by_host(&end);
            txn = self.queue_stop(txn, &job, Some(&allocation), stop, now)?;
            let to = end.state();
            ensure(
                may_move(job.state, to),
                JobStoreError::IllegalTransition {
                    id: id.clone(),
                    from: job.state,
                    to,
                },
            )?;
            let before = job.clone();
            let ended = ended(job, end, now, self.retention);
            txn = put_job(txn, Some(&before), &ended, Cond::Version(job_version))?;
            txn = self.due_callback(txn, &ended, now)?;
            ended
        };
        let allocation = if allocation.step == AllocationStep::Freed {
            allocation
        } else {
            let freed = AllocationRecord {
                step: AllocationStep::Freed,
                freed_at: Some(now),
                end_reason: Some(reason),
                ..allocation.clone()
            };
            txn = put_allocation(
                txn,
                Some(&allocation),
                &freed,
                Cond::Version(allocation_version),
            )?;
            txn = with_rows(txn, beside(&freed));
            freed
        };
        if !txn.ops().is_empty() {
            self.commit(id, txn)?;
        }
        self.told_end(fresh, &job);
        Ok((job, allocation))
    }
}

/// The record `rows` holds under `key`, read by `at`; `None` when `rows` has no row there.
fn decoded<T>(
    rows: &BTreeMap<String, Versioned>,
    key: String,
    at: fn(&str, &[u8]) -> Result<T, JobStoreError>,
) -> Result<Option<T>, JobStoreError> {
    rows.get(&key).map(|row| at(&key, &row.value)).transpose()
}
