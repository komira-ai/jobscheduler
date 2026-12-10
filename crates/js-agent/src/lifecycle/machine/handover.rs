//! Whether the jobs are at a point where the agent's process may end and leave them to the
//! next one (see [`crate::lifecycle::handover`]).

use super::Lifecycle;
use super::job::Stage;

impl Lifecycle {
    /// Whether the next process of the agent can take every job over as it stands (see
    /// [`crate::lifecycle::handover`]): each one is running with no stop asked of it, in a run
    /// the next process adopts, blocked by the taint, or freed and kept only for its result. No
    /// start is under way (a job that waits for its images or providers, or whose container is
    /// being made, would be lost at the next start: nothing of it is recorded as running), no
    /// stop is (a stop the next process does not know of would not be finished), no run is one
    /// the next process does not adopt (a VM's, which it destroys at its start: see
    /// [`Lifecycle::holds_unadopted`]), and no finished job's cleanup has begun (its checks are
    /// owed from its first step until they have run, and a record left owed is a check the
    /// next process must run at its start, which taints the host when it cannot run it or the
    /// check finds something; see `owed`).
    pub fn quiet_for_handover(&self) -> bool {
        self.jobs.iter().all(|job| match &job.stage {
            Stage::Running(id) => job.cause.is_none() && self.runtime.adopted_by_next(id),
            // The checks of both have run: the record went with them, or, for a blocked
            // job whose taint could not be written, stays beside a taint the next start reads.
            Stage::Blocked | Stage::Freed => true,
            Stage::Preparing(_) | Stage::Removing(_) | Stage::Scratch | Stage::Checks => false,
        })
    }

    /// Whether a job runs in a run the next process of the agent does not adopt
    /// ([`Runtime::adopted_by_next`](crate::lifecycle::Runtime::adopted_by_next): a VM's). A
    /// hand-over waits for such a run to end, however long that takes, rather than leave it to
    /// be destroyed: the run ends by itself, or at its wall-time limit, which the worker still
    /// enforces while it is closed.
    pub fn holds_unadopted(&self) -> bool {
        self.jobs.iter().any(|job| match &job.stage {
            Stage::Running(id) => !self.runtime.adopted_by_next(id),
            _ => false,
        })
    }
}
