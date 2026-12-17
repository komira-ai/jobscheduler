//! A job's priority class, and how it orders the queue with the job's age
//! (`docs/design/queue-place.md`). The model is Slurm's multifactor priority with two of its
//! factors, the QOS and the age: a job's priority at a time is its class's weight plus the age it
//! has waited, the age counted up to [`MAX_AGE`] (Slurm's `PriorityMaxAge`). So a job of a higher
//! class goes ahead of the jobs of a lower one submitted up to [`CLASS_STEP`] per class between
//! them before it, and a job of a lower class that has waited longer than that goes ahead of it,
//! until both have waited [`MAX_AGE`]. No class waits for ever behind another: the waiting ages
//! every job alike, so a job ages past every job submitted after it, save a default-class job
//! behind merge-queue work: its capped age is worth less than the three steps between them. The
//! classes are the default, the pull-request check and the build target (one step over the
//! default each), release work (two steps) and merge-queue work (three); the target class orders
//! the queue as the check does and differs from it in what a start of it may reach, not in its
//! place.
//!
//! Below [`MAX_AGE`] the order is the same at every time, and is [`crate::queue_order`]'s; the
//! placer orders a queue holding a job older than that at each pass ([`queue_order_at`]).
//!
//! The class is not a field a submitter sets: the server takes it from the client the caller's
//! token names (its `[[client]]` entry's `class`), and records it on the job's row once
//! ([`crate::JobRecord::class`]). A job of a client with no class, and every job recorded before
//! classes, is of [`JobClass::Default`].

use std::cmp::Ordering;
use std::time::Duration;

use js_state::StoreTime;

use crate::record::JobRecord;

/// The age one class is worth over the class below it: a job of a class goes ahead of every job of
/// the class below submitted less than this before it, and behind every one submitted longer
/// before. Slurm's `PriorityWeightQOS` over `PriorityWeightAge`, as a time. Thirty minutes puts
/// release work ahead of the checks queued in the 12 to 19 minutes release waited on a busy day.
pub const CLASS_STEP: Duration = Duration::from_secs(30 * 60);

/// The most age a job's priority counts (Slurm's `PriorityMaxAge`): a job that has waited longer
/// ranks as one that has waited this long. Twice [`CLASS_STEP`], so a check that waited the
/// whole of it still ranks ahead of release work submitted now.
pub const MAX_AGE: Duration = Duration::from_secs(60 * 60);

/// The highest rank a class has, [`JobClass::MergeQueue`]'s: the queue key counts the steps a
/// class is below it, so no class's key is taken off its submit.
const MAX_RANK: u32 = 3;

/// The priority class of a job, by its rank: the [`CLASS_STEP`]s it is over the default (see the
/// module documentation). The variants are in the order of their ranks, and [`JobClass::Target`]
/// ranks with [`JobClass::PrCheck`], so the order the type derives puts it after it though the
/// queue does not.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum JobClass {
    /// Work of a client with no class: the lowest.
    #[default]
    Default,
    /// A pull-request check: one [`CLASS_STEP`] over [`JobClass::Default`].
    PrCheck,
    /// The work of one build target: the check work of the build's own graph, so it ranks as
    /// [`JobClass::PrCheck`] does, one [`CLASS_STEP`] over [`JobClass::Default`]. What sets it
    /// apart from a check is not its place in the queue but where it may reach: a start of this
    /// class in a container at the allow-list level carries the agent's target egress class
    /// (`docs/design/agent-egress.md`).
    Target,
    /// Release work: one [`CLASS_STEP`] over [`JobClass::PrCheck`].
    Release,
    /// The work of a merge queue's runs, which hold every pull request queued behind them: one
    /// [`CLASS_STEP`] over [`JobClass::Release`], the highest.
    MergeQueue,
}

/// Every class, in the order of the variants: by rank, [`JobClass::Target`] with
/// [`JobClass::PrCheck`].
pub const JOB_CLASSES: [JobClass; 5] = [
    JobClass::Default,
    JobClass::PrCheck,
    JobClass::Target,
    JobClass::Release,
    JobClass::MergeQueue,
];

impl JobClass {
    /// The class named `text` as a configuration names it (`default`, `pr-check`, `target`,
    /// `release`, `merge-queue`), `None` for any other text.
    #[must_use]
    pub fn parse(text: &str) -> Option<JobClass> {
        JOB_CLASSES.into_iter().find(|class| class.as_str() == text)
    }

    /// The class's name, as a configuration and a metric label write it.
    #[must_use]
    pub fn as_str(self) -> &'static str {
        match self {
            JobClass::Default => "default",
            JobClass::PrCheck => "pr-check",
            JobClass::Target => "target",
            JobClass::Release => "release",
            JobClass::MergeQueue => "merge-queue",
        }
    }

    /// How many [`CLASS_STEP`]s the class is over [`JobClass::Default`]: one for
    /// [`JobClass::PrCheck`] and for [`JobClass::Target`], two for [`JobClass::Release`], three
    /// ([`MAX_RANK`]) for [`JobClass::MergeQueue`].
    fn rank(self) -> u32 {
        match self {
            JobClass::Default => 0,
            JobClass::PrCheck | JobClass::Target => 1,
            JobClass::Release => 2,
            JobClass::MergeQueue => MAX_RANK,
        }
    }

    /// The byte a job row holds for the class; [`JobClass::Default`] is written as no byte. A
    /// byte is never renumbered: [`JobClass::Target`]'s, 3, was added after
    /// [`JobClass::Release`]'s, 2, and [`JobClass::MergeQueue`]'s, 4, after it.
    pub(crate) fn code(self) -> u8 {
        match self {
            JobClass::Default => 0,
            JobClass::PrCheck => 1,
            JobClass::Release => 2,
            JobClass::Target => 3,
            JobClass::MergeQueue => 4,
        }
    }

    /// The class of the byte `code`, `None` for a byte no class has (a later build's).
    pub(crate) fn of_code(code: u8) -> Option<JobClass> {
        JOB_CLASSES.into_iter().find(|class| class.code() == code)
    }
}

impl JobRecord {
    /// What the queue orders jobs of one priority by, the lower first ([`crate::queue_order`]):
    /// the job's submit, by the store's clock, plus [`CLASS_STEP`] for each rank the job's class
    /// is below the highest ([`JobClass::MergeQueue`]'s). Two jobs compare as their priorities in
    /// Slurm's multifactor model do at any one time, with the age factor never capped. The steps
    /// are added to the submit, never taken off it, so no key is below its submit; and no rank
    /// is above [`MAX_RANK`], so the count of steps does not underflow.
    #[must_use]
    pub fn queue_key(&self) -> StoreTime {
        let below = MAX_RANK.saturating_sub(self.class.rank());
        let behind = CLASS_STEP.saturating_mul(below);
        StoreTime::from_duration(self.submitted_at.as_duration().saturating_add(behind))
    }

    /// The job's priority at `now` in Slurm's multifactor form, as a time: [`CLASS_STEP`] for
    /// each class above [`JobClass::Default`], plus the age since its submit up to [`MAX_AGE`].
    /// The higher goes first ([`queue_order_at`]).
    #[must_use]
    pub fn rank_at(&self, now: StoreTime) -> Duration {
        let class = CLASS_STEP.saturating_mul(self.class.rank());
        let age = now
            .as_duration()
            .saturating_sub(self.submitted_at.as_duration());
        class.saturating_add(age.min(MAX_AGE))
    }
}

/// The queue order of two jobs at `now`: the higher priority first; then, of one priority, the
/// higher [`JobRecord::rank_at`] (class and age, the age capped at [`MAX_AGE`]); then the earlier
/// submit; then the lower job id. While neither job is older than [`MAX_AGE`] it is
/// [`crate::queue_order`].
#[must_use]
pub fn queue_order_at(a: &JobRecord, b: &JobRecord, now: StoreTime) -> Ordering {
    b.priority
        .cmp(&a.priority)
        .then(b.rank_at(now).cmp(&a.rank_at(now)))
        .then(a.submitted_at.cmp(&b.submitted_at))
        .then(a.id.cmp(&b.id))
}

#[cfg(test)]
#[path = "class_tests.rs"]
mod tests;
