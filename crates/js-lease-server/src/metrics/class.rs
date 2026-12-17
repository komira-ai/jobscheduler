//! The queue waits of placed jobs by their priority class ([`js_jobs::JobClass`],
//! `docs/design/queue-place.md`): `js_queue_wait_release_seconds`,
//! `js_queue_wait_pr_check_seconds` and `js_queue_wait_merge_queue_seconds`, each a part of
//! `js_queue_wait_seconds`.

use std::time::Duration;

use js_jobs::JobClass;

use super::{Histogram, QUEUE_WAIT};

/// The queue waits of the placed jobs of the classes `release`, `pr-check` and `merge-queue`.
#[derive(Debug)]
pub(super) struct ClassWaits {
    /// The waits of the jobs of the class `release`.
    pub(super) release: Histogram,
    /// The waits of the jobs of the class `pr-check`.
    pub(super) pr_check: Histogram,
    /// The waits of the jobs of the class `merge-queue`.
    pub(super) merge_queue: Histogram,
}

impl Default for ClassWaits {
    fn default() -> Self {
        Self {
            release: Histogram::new(QUEUE_WAIT),
            pr_check: Histogram::new(QUEUE_WAIT),
            merge_queue: Histogram::new(QUEUE_WAIT),
        }
    }
}

impl ClassWaits {
    /// Counts `waited`, the wait of a placed job of `class`, in its class's family; a job of the
    /// default class or of the class `target` in none (the target class has no family: its
    /// waits are part of `js_queue_wait_seconds` alone).
    pub(super) fn observe(&self, waited: Duration, class: JobClass) {
        match class {
            JobClass::Release => self.release.observe(waited),
            JobClass::PrCheck => self.pr_check.observe(waited),
            JobClass::MergeQueue => self.merge_queue.observe(waited),
            JobClass::Default | JobClass::Target => {}
        }
    }
}

#[cfg(test)]
#[path = "class_tests.rs"]
mod tests;
