//! What the placement engine reads of the tables on a pass (design sections 5.3, step 5,
//! and 6.2): the queued jobs in queue order ([`JobStore::queued`]), and every live
//! allocation ([`JobStore::live_allocations`]); and every job that has not ended
//! ([`JobStore::unended`]), which the server's metrics count by state.

use std::cmp::Ordering;

use js_state::Store;

use super::index::Span;
use super::{JobStore, allocation_at, same_key};
use crate::codec::{DecodeError, decode_job};
use crate::error::JobStoreError;
use crate::ids::IdSource;
use crate::keys;
use crate::record::{AllocationRecord, AllocationStep, JobRecord, JobState};

/// The queue order of two jobs: the higher priority first; then, of one priority, the one whose
/// class and age rank it first ([`JobRecord::queue_key`]: its submit by the store's clock, plus
/// [`crate::CLASS_STEP`] for each rank its class is below the highest), so a job of a higher class goes
/// ahead of a lower one submitted less than the steps between them before it; then the earlier
/// submit; then the lower job id, so no two jobs tie. Two jobs of one class are in submit order.
/// It is the order of [`crate::queue_order_at`] at any time when no job is older than
/// [`crate::MAX_AGE`], and is the same at every time: the placer orders a queue holding an older
/// job at each pass.
#[must_use]
pub fn queue_order(a: &JobRecord, b: &JobRecord) -> Ordering {
    b.priority
        .cmp(&a.priority)
        .then(a.queue_key().cmp(&b.queue_key()))
        .then(a.submitted_at.cmp(&b.submitted_at))
        .then(a.id.cmp(&b.id))
}

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// Every queued job, in queue order ([`queue_order`]). It reads the rows of the queued
    /// jobs, through their `queued` entries, and the rows this build cannot read; the row is
    /// judged, not the entry, so a row an entry names that is no longer queued is left out. A
    /// row a later build wrote is left out and logged, as [`JobStore::list_jobs`] leaves it out.
    ///
    /// # Errors
    /// [`JobStoreError::Corrupt`] when a row it reads does not parse; [`JobStoreError::Store`].
    pub fn queued(&self) -> Result<Vec<JobRecord>, JobStoreError> {
        let mut queued = self.jobs_under(keys::QUEUED, |state| state == JobState::Queued)?;
        queued.sort_by(queue_order);
        Ok(queued)
    }

    /// Every job that has not ended (queued, placed, starting or running), in job id order. It
    /// reads the rows of those jobs, through their `active` entries, and the rows this build
    /// cannot read, and no row of an ended job: what it costs grows with the work in hand, not
    /// with the history the store keeps. The row is judged, not the entry, and a row a later
    /// build wrote is left out and logged, as for [`JobStore::queued`].
    ///
    /// # Errors
    /// [`JobStoreError::Corrupt`] when a row it reads does not parse; [`JobStoreError::Store`].
    pub fn unended(&self) -> Result<Vec<JobRecord>, JobStoreError> {
        self.jobs_under(keys::ACTIVE, |state| !state.is_ended())
    }

    /// The jobs whose rows the entries under `space` and the rows this build cannot read point
    /// at, in the order of their entries, each kept when `keep` holds of its state.
    fn jobs_under(
        &self,
        space: &str,
        keep: fn(JobState) -> bool,
    ) -> Result<Vec<JobRecord>, JobStoreError> {
        let mut jobs = Vec::new();
        let spans = [Span::all(space), Span::all(keys::UNREAD_JOB)];
        for (key, row) in self.indexed_rows(&spans)? {
            match decode_job(&row.value).and_then(|job| same_key(&key, keys::job(&job.id), job)) {
                Ok(job) => jobs.extend(keep(job.state).then_some(job)),
                Err(DecodeError::Newer) => {
                    tracing::warn!(%key, space, "a job row a later build wrote is left out of the read");
                }
                Err(why) => return Err(JobStoreError::Corrupt { key, why }),
            }
        }
        Ok(jobs)
    }

    /// Every live (booked or releasing) allocation, of every host, in job id order. It reads
    /// the rows of the live allocations, through their on-host entries, and the allocation
    /// rows this build cannot read; no freed row.
    ///
    /// # Errors
    /// [`JobStoreError::UnknownRow`] or [`JobStoreError::Corrupt`] when an allocation row
    /// cannot be read (a booking that cannot be counted is not taken as none);
    /// [`JobStoreError::Store`].
    pub fn live_allocations(&self) -> Result<Vec<AllocationRecord>, JobStoreError> {
        let mut live = Vec::new();
        let spans = [Span::all(keys::ON_HOST), Span::all(keys::UNREAD_ALLOCATION)];
        for (key, row) in self.indexed_rows(&spans)? {
            let allocation = allocation_at(&key, &row.value)?;
            live.extend((allocation.step != AllocationStep::Freed).then_some(allocation));
        }
        Ok(live)
    }
}

#[cfg(test)]
#[path = "queue_reads_tests.rs"]
mod reads_tests;

#[cfg(test)]
#[path = "queue_class_tests.rs"]
mod class_tests;
