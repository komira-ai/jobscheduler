//! What a pass tells the server's metrics ([`PassMetrics`]).

use std::time::Duration;

use js_types::HostId;

use crate::engine::TablesFrom;

/// What a pass tells the server's metrics: each committed placement, with how long its job
/// waited since its submit, each write whose commit failed, and where it took the job tables.
pub trait PassMetrics {
    /// A queued job was placed, `waited` after it was submitted.
    fn job_placed(&self, waited: Duration);
    /// [`PassMetrics::job_placed`] for a job of `class`; by default the class is not told.
    fn job_placed_as(&self, waited: Duration, _class: js_jobs::JobClass) {
        self.job_placed(waited);
    }
    /// A write of the pass (a placement's commit, or a whole-host job's mark) did not land.
    fn store_write_failed(&self);
    /// The pass examined `count` queued jobs, all its job tables hold; by default, nothing.
    fn jobs_examined(&self, _count: usize) {}
    /// The pass took the job tables `from` there ([`TablesFrom`]); by default, nothing is told.
    fn job_tables(&self, _from: TablesFrom) {}
    /// A host refused a queued job for the predicate named `reason` (`cpu`, `cpu-curve`,
    /// `predicted-memory`, `booked-memory`, `cold-cap`, `unread-cpu`, `booked-open-files`); by
    /// default, nothing.
    fn refused(&self, _host: &HostId, _reason: &'static str) {}
    /// The queue status of a job the pass did not place was written, its own commit, because the
    /// pass's notes changed it ([`js_jobs::JobStore::note_queue`]); by default, nothing is told.
    fn queue_status_written(&self) {}
    /// The oldest job of the queue the pass read, before it placed any; by default, nothing.
    fn oldest_queued(&self, _oldest: crate::engine::jobs_oldest::OldestQueued) {}
}
