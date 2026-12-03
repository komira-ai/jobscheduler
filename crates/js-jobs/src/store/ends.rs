//! Who a job store tells of the jobs its commits end ([`JobStore::tell_ends`]): the server's
//! metrics count each end by its state and reason, at the one place every end commits, so no
//! path that ends a job is missed and none is counted twice.

use std::sync::Arc;

use super::JobStore;
use crate::record::JobRecord;

/// What a job store calls with each job one of its commits ended, as the commit wrote it
/// ([`JobStore::tell_ends`]). It is called on the thread that committed, after the commit, so
/// it neither blocks nor calls back into the job store.
pub type EndTold = dyn Fn(&JobRecord) + Send + Sync;

impl<S, I> JobStore<S, I> {
    /// From now on, calls `told` with each job a commit of this job store, or of a view of it
    /// ([`JobStore::guarded`]), ends: once per end, after the commit that wrote it, with the
    /// record as written. The ends are those of [`JobStore::end_job`],
    /// [`JobStore::end_and_unmark`], [`JobStore::end_and_free_with`] (and so
    /// [`JobStore::end_and_free`]), the cancel of a queued job ([`JobStore::request_cancel`])
    /// and the last failed prepare of a whole-host job ([`JobStore::fail_prepare_with`]), the
    /// only calls that end a job. A call that finds the job
    /// already ended, or whose commit fails, tells nothing. Set once, and shared with every
    /// view: a second `told` is ignored.
    pub fn tell_ends(&self, told: Arc<EndTold>) {
        let _ = self.ends.set(told);
    }

    /// Tells the end of `job` to whom [`JobStore::tell_ends`] named, when `fresh` says the
    /// commit just made ended it; nothing otherwise, or when no one was named.
    pub(super) fn told_end(&self, fresh: bool, job: &JobRecord) {
        let told = self.ends.get().filter(|_| fresh);
        told.into_iter().for_each(|told| told(job));
    }
}

#[cfg(test)]
#[path = "ends_tests.rs"]
mod tests;
