//! Q1, the queue's order by class: what the order the server placed jobs in must show.
//!
//! The server orders its queue by priority class ([`docs/design/queue-place.md`], section 2): a
//! job's priority is 30 minutes for each step of its submitter's class (pr-check 1, release 2)
//! plus its age, so a release job goes ahead of every pr-check job submitted less than
//! [`CLASS_STEP`] before it, and jobs of one class keep the order they were submitted in
//! (earlier first, then the lower job id). The driver reads the order from the job service's
//! API, one placement at a time on a host with room for one job, and the times from the jobs'
//! `queuedAtMs`, the server's own clock; this judge takes them as given, so its tests set the
//! times they need (an injected clock) where the driver cannot wait half an hour.
//!
//! [`docs/design/queue-place.md`]: https://github.com/komira-ai/jobscheduler/blob/main/docs/design/queue-place.md

/// One class step: a release job goes ahead of every pr-check job submitted less than this
/// before it, in milliseconds (30 minutes).
pub const CLASS_STEP_MS: u64 = 30 * 60 * 1000;

/// The class of a job's submitter, of the two the scenario submits under.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Class {
    /// `release`: rank 2.
    Release,
    /// `pr-check`: rank 1.
    PrCheck,
}

impl Class {
    /// The class's name in the server's configuration (`[[client]]`'s `class`).
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Class::Release => "release",
            Class::PrCheck => "pr-check",
        }
    }
}

/// One job, in the order the server placed it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Placement {
    /// The job's id.
    pub job: String,
    /// Its submitter's class.
    pub class: Class,
    /// When the server queued it (`Job.times.queuedAtMs`), in milliseconds since the epoch.
    pub queued_at_ms: u64,
}

/// Every way `placed`, the jobs in the order the server placed them, breaks the order: a job
/// placed before one of its own class that was submitted before it, and a pr-check job placed
/// before a release job submitted less than [`CLASS_STEP_MS`] after it (or before it). Empty
/// when the order holds.
#[must_use]
pub fn order_breaks(placed: &[Placement]) -> Vec<String> {
    let mut breaks = Vec::new();
    for (at, early) in placed.iter().enumerate() {
        for late in &placed[at + 1..] {
            let early_key = (early.queued_at_ms, early.job.as_str());
            let late_key = (late.queued_at_ms, late.job.as_str());
            if early.class == late.class && late_key < early_key {
                breaks.push(format!(
                    "{} ({}) was placed before {}, which was submitted before it in the same class",
                    early.job,
                    early.class.name(),
                    late.job
                ));
            }
            let ahead_by = late.queued_at_ms.saturating_sub(early.queued_at_ms);
            if early.class == Class::PrCheck
                && late.class == Class::Release
                && ahead_by < CLASS_STEP_MS
            {
                breaks.push(format!(
                    "the pr-check job {} was placed before the release job {}, submitted {ahead_by} ms after it: a release job goes ahead of every pr-check job submitted less than 30 min before it",
                    early.job, late.job
                ));
            }
        }
    }
    breaks
}
