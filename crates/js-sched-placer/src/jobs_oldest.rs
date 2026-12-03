//! The oldest job of the queue a pass read, told to the server's metrics at each pass that runs
//! ([`PassMetrics::oldest_queued`]), before the pass places anything: how long it had waited
//! since its submit, by the store's clock (the clock its submit was stamped by), and whether an
//! open host had room on its booked CPU for it ([`Room::cpu_free_for`]). A scrape reads the
//! queue at one instant; the passes run on every tick and after submits and heartbeats, so the
//! largest of what they told between two scrapes shows a wait the scrape alone would not.
//!
//! The oldest job is the one submitted first, whatever its place in the queue order, as the
//! scrape's own reading of the queue takes it. Nothing is told when the queue is empty or the
//! store's clock could not be read.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{IdSource, JobStore};
use js_state::StoreTime;
use js_types::HostId;

use super::jobs::{OpenHost, PassMetrics};
use super::jobs_seen::Tables;
use crate::room::Room;

/// What a pass found of the oldest job of the queue it read.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OldestQueued {
    /// How long it had waited since its submit, by the store's clock.
    pub waited: Duration,
    /// Whether a host open to it had room on its booked CPU for what it asks of the CPU (for
    /// a job of the whole host, a host that books nothing), the other axes left out: a wait
    /// with room is not a wait for capacity.
    pub cpu_room: bool,
}

/// The store's clock read for a pass, `None` when the read failed, after telling `metrics` of
/// the oldest job of `tables`' queue by it, with the room the hosts of `open` have for it with
/// the live allocations of `tables`; nothing is told for an empty queue or no reading. The pass
/// reads the clock once, here.
pub(super) fn told<S: js_state::Store, I: IdSource>(
    jobs: &JobStore<S, I>,
    tables: &Tables,
    open: &BTreeMap<HostId, OpenHost>,
    metrics: &dyn PassMetrics,
) -> Option<StoreTime> {
    let now = jobs.now().ok();
    tell(tables, open, now, metrics);
    now
}

/// Tells `metrics` of the oldest job of `tables`' queue at `now` ([`told`]).
fn tell(
    tables: &Tables,
    open: &BTreeMap<HostId, OpenHost>,
    now: Option<StoreTime>,
    metrics: &dyn PassMetrics,
) {
    let Some(now) = now else {
        return;
    };
    let Some(oldest) = tables.queued.iter().min_by_key(|job| job.submitted_at) else {
        return;
    };
    let room = Room::of(open, &tables.live);
    metrics.oldest_queued(OldestQueued {
        waited: now.since(oldest.submitted_at),
        cpu_room: room.cpu_free_for(&oldest.spec.needs),
    });
}

#[cfg(test)]
#[path = "jobs_oldest_tests.rs"]
mod tests;
