//! Where a new job enters the queue ([`crate::queue_order`]). By default that is the moment
//! the store recorded it, behind every job of its priority recorded before. A submit can ask
//! for an earlier place in two ways ([`QueueHint`]):
//!
//! - A **queue lead**: the job is queued as though it had been submitted that much earlier, at
//!   most [`MAX_QUEUE_LEAD`]. A release build asks for one so that its jobs go ahead of
//!   pull-request checks of the same priority. The cap bounds what a lead costs the other work:
//!   a job with a lead never goes ahead of a job of its priority submitted more than
//!   [`MAX_QUEUE_LEAD`] before it, so no stream of led jobs keeps a job without a lead waiting
//!   for ever, as a higher priority can.
//! - A **rerun**: the job does again the work of an earlier job of the same client that the farm
//!   lost (it ended lost, or failed to start). It takes the earlier job's place, so work sent
//!   back by the farm's fault is not queued behind work submitted after it. A job that names an
//!   earlier job that is not such a job (unknown, deleted, unreadable, another client's, still
//!   live, or ended by its own run or a cancel) is queued as though it named none: the hint only
//!   moves a job forward, and never refuses one. Jobs recorded with no client (none the server
//!   records through `SubmitJob`, which names each job's client) hand over only to each other.
//!
//! The place is decided once, when the job is recorded, and kept in its row
//! ([`crate::JobRecord::queue_from`]): every later return to the queue keeps it.

use std::time::Duration;

use js_state::StoreTime;

use crate::ids::{ClientName, JobId};
use crate::record::{JobRecord, JobState};

/// The longest queue lead a job is given: a longer one asked for is cut to it.
pub const MAX_QUEUE_LEAD: Duration = Duration::from_secs(600);

/// What a submit asks of the job's place in the queue (see the module documentation). The
/// default asks for nothing: the job is queued when it is recorded.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct QueueHint {
    /// How much earlier than its submit the job is queued; cut to [`MAX_QUEUE_LEAD`].
    pub lead: Duration,
    /// The earlier job, lost by the farm, whose work this job does again.
    pub rerun_of: Option<JobId>,
}

/// Where a job enters the queue, as decided when it is recorded: its lead, already cut to
/// [`MAX_QUEUE_LEAD`] and to whole seconds, and the place of the earlier job it takes over.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(crate) struct Entry {
    /// The lead, in whole seconds, at most [`MAX_QUEUE_LEAD`].
    pub(crate) lead_secs: u32,
    /// The queue time of the earlier job it reruns, when that job may hand it over.
    pub(crate) inherited: Option<StoreTime>,
}

impl Entry {
    /// The entry `hint` asks for, with `earlier` the job its `rerun_of` names as the store holds
    /// it, for a job of `client`.
    pub(crate) fn of(
        hint: &QueueHint,
        earlier: Option<&JobRecord>,
        client: Option<&ClientName>,
    ) -> Self {
        let lead = hint.lead.min(MAX_QUEUE_LEAD).as_secs();
        Self {
            lead_secs: u32::try_from(lead).unwrap_or(u32::MAX),
            inherited: earlier
                .filter(|earlier| hands_over(earlier, client))
                .map(JobRecord::queued_since),
        }
    }

    /// The time a job recorded at `now` is queued from, when earlier than `now`.
    pub(crate) fn queue_from(self, now: StoreTime) -> Option<StoreTime> {
        let lead = Duration::from_secs(u64::from(self.lead_secs));
        let led = StoreTime::from_duration(now.as_duration().saturating_sub(lead));
        let from = self.inherited.map_or(led, |inherited| inherited.min(led));
        (from < now).then_some(from)
    }
}

impl JobRecord {
    /// The time the queue orders the job by ([`crate::queue_order`]): [`JobRecord::queue_from`],
    /// what its lead or the job it reruns gave it when it was recorded, kept through every return
    /// to the queue; else its submit.
    #[must_use]
    pub fn queued_since(&self) -> StoreTime {
        self.queue_from.unwrap_or(self.submitted_at)
    }
}

/// Whether `earlier` may hand its place to a rerun submitted by `client`: it is that client's,
/// and the farm ended it (lost, or failed to start) rather than its own run or a cancel.
fn hands_over(earlier: &JobRecord, client: Option<&ClientName>) -> bool {
    earlier.client.as_ref() == client
        && matches!(earlier.state, JobState::Lost | JobState::FailedToStart(_))
}

#[cfg(test)]
#[path = "queue_place_tests.rs"]
mod tests;
