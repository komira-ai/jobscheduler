//! A job's target class (`docs/design/memory-host-charge.md`, section 3.4): the class its
//! `size-class` label names when its client also sends a history key, which is then its class.
//! A build farm sends each action's history key as its target, its kind and its output path, and
//! its `size-class` label as its target and kind, so a job's target class holds the runs of every
//! action of its target and kind: its sibling actions'. A new action, whose key has kept no run and
//! measured no memory, is charged by that history (`crate::engine`'s `memory_sum`) before the
//! kind's, which mixes every target. Every run is taught to it, as to the job's class and its
//! fallback class.
//!
//! A job's target kind class ([`JobSizes::target_kind_key_of`]) is the next nearest: every action
//! of its target that its kind's program ran, whatever directory it writes under, named by the
//! first two words of its history key, its target and its program, before its output path. A
//! build farm's coverage compile of a test (`cov/`) has the test's own compile (`tests/`) there,
//! the same source files compiled by the same program, where its target class holds only the
//! target's coverage compiles. A new action whose target class has kept no run and measured no
//! memory figure is charged by it
//! before its kind, and every run is taught to it too.

use js_jobs::JobRecord;
use js_sizing::{Key, Outcome, Run};
use js_types::SIZE_CLASS_LABEL;

use super::{JobSizes, fallback_under, key_under, label_hash, text_hash};

impl JobSizes {
    /// The estimator's key of `job`'s target class: the class its `size-class` label names, under
    /// its client and platform, when it also sends a history key; `None` when it sends no history
    /// key (the label is then its class), names no label, or names its own class or its fallback
    /// class (a class is taught each run once).
    pub(crate) fn target_key_of(job: &JobRecord) -> Option<Key> {
        let own = Self::key_of(job);
        target_under(job, [Some(&own), fallback_under(job, &own).as_ref()])
    }

    /// The estimator's key of `job`'s target kind class: the class of the first two words of its
    /// history key (its target and its program) when a third follows them (its output path), under
    /// its client and platform; `None` when it sends no history key or one of fewer words. Its
    /// hash is of `target-kind`, NUL and those two words, so no history key or label names it.
    pub(crate) fn target_kind_key_of(job: &JobRecord) -> Option<Key> {
        let mut words = job.spec.history_key.as_ref()?.as_str().splitn(3, ' ');
        let mut word = || words.next().filter(|word| !word.is_empty());
        let (target, kind, _path) = (word()?, word()?, word()?);
        let text = format!("target-kind\0{target} {kind}");
        Some(key_under(job, text_hash(&text)))
    }
}

/// [`JobSizes::target_key_of`] `job`, whose own key and fallback key are `taken`.
pub(super) fn target_under(job: &JobRecord, taken: [Option<&Key>; 2]) -> Option<Key> {
    job.spec.history_key.as_ref()?;
    let class = job.spec.labels.get(SIZE_CLASS_LABEL)?;
    let key = key_under(job, label_hash(class));
    (!taken.contains(&Some(&key))).then_some(key)
}

/// The keys a run of `job` is taught to, in order: its client's whole history on its platform
/// unless the run is a memory kill (a kill raises the floor of its class, its target class, its
/// target kind class and its fallback, never of every class of the client), its fallback class
/// when it names one, its target class and its target kind class when it has them, and its class.
pub(super) fn keys_of_run(job: &JobRecord, run: &Run) -> Vec<Key> {
    let killed = run.outcome == Outcome::OwnLimitKill;
    let client = (!killed).then(|| JobSizes::client_key_of(job));
    [
        client,
        JobSizes::fallback_key_of(job),
        JobSizes::target_key_of(job),
        JobSizes::target_kind_key_of(job),
        Some(JobSizes::key_of(job)),
    ]
    .into_iter()
    .flatten()
    .collect()
}

#[cfg(test)]
#[path = "sizes_target_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "sizes_target_kind_tests.rs"]
mod kind_tests;
