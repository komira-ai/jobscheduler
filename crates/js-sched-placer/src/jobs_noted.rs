//! What a pass over the queued jobs records on each queued job's queue status ([`Noted`],
//! `docs/design/queue-status.md`).

use std::collections::BTreeMap;

use js_jobs::JobId;
use js_sched::queue_status::{self, Outcome};
use js_types::{HostId, QueueCode, QueueNote};

/// What a pass records on each queued job's queue status (`docs/design/queue-status.md`): the
/// code each showed when the pass read it, and what pass 2 told of each since the last pass.
pub(super) struct Noted {
    pub(super) codes: BTreeMap<JobId, QueueCode>,
    pub(super) outcomes: BTreeMap<JobId, Vec<Outcome>>,
    /// What pass 2 told of each job whose notes were taken this pass, until its write lands.
    pub(super) taken: BTreeMap<JobId, Vec<Outcome>>,
}

impl Noted {
    /// The notes of `job`: what pass 2 told of it, then `last`, the pass's own outcome.
    fn notes(&mut self, job: &JobId, last: Option<Outcome>) -> Vec<QueueNote> {
        let current = self.codes.get(job).copied().unwrap_or_default();
        let told = self.outcomes.remove(job).unwrap_or_default();
        let mut outcomes = told.clone();
        self.taken.insert(job.clone(), told);
        outcomes.extend(last);
        queue_status::notes(current, &outcomes)
    }

    /// What pass 2 told of `job`, whose write with its notes did not land, given back: to this
    /// pass, for the job's queue status write after a placement that failed.
    pub(super) fn unwritten(&mut self, job: &JobId) {
        let told = self.taken.remove(job).unwrap_or_default();
        self.outcomes.insert(job.clone(), told);
    }

    /// The notes of `job`, placed on `host`, for its placement's commit.
    pub(super) fn placed(&mut self, job: &JobId, host: &HostId) -> Vec<QueueNote> {
        let host = host.clone();
        self.notes(job, Some(Outcome::Placed { host }))
    }

    /// The notes of the queued `job` the pass did not place, which waits as `wait` says (none
    /// for a job the pass does not walk).
    pub(super) fn waiting(&mut self, job: &JobId, wait: Option<Outcome>) -> Vec<QueueNote> {
        self.notes(job, wait)
    }
}
