//! The oldest job of the queue a pass read, told to the server's metrics at each pass that runs
//! ([`PassMetrics::oldest_queued`]): how long it had waited since its submit, by the store's clock
//! (the clock its submit was stamped by) read before the pass places anything, and whether an open
//! host had room on its CPU for it: on a host the walk judges by its sum, whether the job's CPU
//! curve fits the sum as the walk found it before placing anything
//! ([`crate::engine::curve_oldest`]); on any other, whether its booked CPU leaves room
//! ([`Room::cpu_free_among`]). A scrape reads the
//! queue at one instant; the passes run on every tick and after submits and heartbeats, so the
//! largest of what they told between two scrapes shows a wait the scrape alone would not.
//!
//! The oldest job is the one submitted first, whatever its place in the queue order, as the
//! scrape's own reading of the queue takes it. Nothing is told when the queue is empty or the
//! store's clock could not be read.

use std::collections::BTreeMap;
use std::time::Duration;

use js_jobs::{AllocationRecord, IdSource, JobId, JobStore, Needs};
use js_state::StoreTime;
use js_types::HostId;

use super::curve_oldest::OldestRoom;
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
    /// with room is not a wait for capacity. On a curve host the room is the host's sum
    /// ([`crate::curves::CurveView`]): the job's own CPU curve fits it from now, as the walk
    /// tests a placement.
    pub cpu_room: bool,
}

/// The oldest job of the queue a pass read, before the pass placed anything: how long it had
/// waited and what it asks for.
#[derive(Debug)]
pub(super) struct Oldest {
    waited: Duration,
    job: JobId,
    needs: Needs,
}

impl Oldest {
    /// The job.
    pub(super) fn job(&self) -> &JobId {
        &self.job
    }

    /// Tells `metrics` how long the job had waited and whether an open host had room on its
    /// booked CPU for it, as the live allocations `live` book the hosts of `open`. `curved` is what
    /// the walk found of the hosts it judges by their sums, when it tested the job against them:
    /// room on one of them is the job's curve fitting its sum, and the booked CPU of those hosts
    /// says nothing of it; without it, the booked CPU of every host decides.
    pub(super) fn told(
        self,
        (open, live): (&BTreeMap<HostId, OpenHost>, &[AllocationRecord]),
        curved: Option<OldestRoom>,
        metrics: &dyn PassMetrics,
    ) {
        let room = Room::of(open, live);
        let cpu_room = match curved {
            Some(curved) => {
                let beside = room.cpu_free_among(&self.needs, |host| curved.hosts.contains(host));
                curved.fits | beside
            }
            None => room.cpu_free_for(&self.needs),
        };
        metrics.oldest_queued(OldestQueued {
            waited: self.waited,
            cpu_room,
        });
    }
}

/// The store's clock read for a pass, `None` when the read failed, and the oldest job of `tables`'
/// queue by it ([`oldest_of`]). The pass reads the clock once, here, and tells the metrics of the
/// oldest job once the walk has tested it ([`Oldest::told`]).
pub(super) fn read<S: js_state::Store, I: IdSource>(
    jobs: &JobStore<S, I>,
    tables: &Tables,
) -> (Option<StoreTime>, Option<Oldest>) {
    let now = jobs.now().ok();
    (now, oldest_of(tables, now))
}

/// The oldest job of `tables`' queue, the one submitted first, with how long it had waited at the
/// store's clock `now`; nothing for an empty queue, or for no reading of the clock (`None`).
pub(super) fn oldest_of(tables: &Tables, now: Option<StoreTime>) -> Option<Oldest> {
    let now = now?;
    let oldest = tables.queued.iter().min_by_key(|job| job.submitted_at)?;
    Some(Oldest {
        waited: now.since(oldest.submitted_at),
        job: oldest.id.clone(),
        needs: oldest.spec.needs.clone(),
    })
}

#[cfg(test)]
#[path = "jobs_oldest_tests.rs"]
mod tests;
