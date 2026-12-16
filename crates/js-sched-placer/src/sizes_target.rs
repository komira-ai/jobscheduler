//! A job's target class (`docs/design/memory-host-charge.md`, section 3.4): the class its
//! `size-class` label names when its client also sends a history key, which is then its class.
//! A build farm sends each action's history key as its target, its kind and its output path, and
//! its `size-class` label as its target and kind, so a job's target class holds the runs of every
//! action of its target and kind: its sibling actions'. A new action, whose key has kept no run,
//! is charged by that history (`crate::engine`'s `memory_mean`) before the kind's, which mixes
//! every target. Every run is taught to it, as to the job's class and its fallback class.

use js_jobs::JobRecord;
use js_sizing::{Key, Outcome, Run};
use js_types::SIZE_CLASS_LABEL;

use super::{JobSizes, key_under, label_hash};

impl JobSizes {
    /// The estimator's key of `job`'s target class: the class its `size-class` label names, under
    /// its client and platform, when it also sends a history key; `None` when it sends no history
    /// key (the label is then its class), names no label, or names its own class or its fallback
    /// class (a class is taught each run once).
    pub(crate) fn target_key_of(job: &JobRecord) -> Option<Key> {
        job.spec.history_key.as_ref()?;
        let class = job.spec.labels.get(SIZE_CLASS_LABEL)?;
        let key = Some(key_under(job, label_hash(class)));
        let taken = [Some(Self::key_of(job)), Self::fallback_key_of(job)];
        key.filter(|key| !taken.contains(&Some(key.clone())))
    }
}

/// The keys a run of `job` is taught to, in order: its client's whole history on its platform
/// unless the run is a memory kill (a kill raises the floor of its class, its target class and
/// its fallback, never of every class of the client), its fallback class when it names one, its
/// target class when it has one, and its class.
pub(super) fn keys_of_run(job: &JobRecord, run: &Run) -> Vec<Key> {
    let killed = run.outcome == Outcome::OwnLimitKill;
    let client = (!killed).then(|| JobSizes::client_key_of(job));
    [
        client,
        JobSizes::fallback_key_of(job),
        JobSizes::target_key_of(job),
        Some(JobSizes::key_of(job)),
    ]
    .into_iter()
    .flatten()
    .collect()
}

#[cfg(test)]
#[path = "sizes_target_tests.rs"]
mod tests;
