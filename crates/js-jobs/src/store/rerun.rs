//! The rerun that takes an earlier job's place in the queue ([`crate::QueueHint::rerun_of`]):
//! the commit that records it marks the earlier job's place taken, at the version read, so one
//! earlier job hands its place to one rerun.

use js_state::{Cond, Store, StoreTime, Txn, Version};

use super::{Inserted, JobStore, index};
use crate::error::JobStoreError;
use crate::ids::{ClientName, IdSource, JobId};
use crate::queue_place::Entry;
use crate::record::{JobRecord, JobSpec};

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// Records `job` under `id`, or a minted id when `id` is `None`, taking the place of
    /// `earlier` (the job its hint names, at the version read) when its entry takes it.
    pub(super) fn insert_entered(
        &self,
        id: Option<JobId>,
        job: &(JobSpec, i32, Entry),
        client: Option<ClientName>,
        stored: Option<JobRecord>,
        earlier: Option<&(JobRecord, Version)>,
    ) -> Result<Inserted, JobStoreError> {
        match id {
            Some(id) => self.insert_with_id(id, job, client, stored, earlier),
            None => self.insert_minted(job, client.as_ref(), earlier),
        }
    }

    /// The transaction that records `record` at `now` ([`JobStore::recorded`]), and, when its
    /// entry takes the place of `earlier` (the job its hint names, at the version read), puts
    /// that job with its place taken at that version in the same commit: no later rerun takes
    /// the place again, and a change of the earlier row since the read makes the commit stale.
    pub(super) fn recorded_taking(
        &self,
        record: JobRecord,
        entry: Entry,
        earlier: Option<&(JobRecord, Version)>,
        now: StoreTime,
    ) -> Result<(Txn, JobRecord), JobStoreError> {
        let (txn, record) = self.recorded(record)?;
        let Some((before, version)) = earlier.filter(|_| entry.taken(now).is_some()) else {
            return Ok((txn, record));
        };
        let taken = JobRecord {
            rerun_taken: true,
            ..before.clone()
        };
        let txn = index::put_job(txn, Some(before), &taken, Cond::Version(*version))?;
        Ok((txn, record))
    }
}
