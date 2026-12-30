//! What the last walk of the queued jobs held, backfilled and charged, for a test that reads it
//! (the crate's own tests, and a crate whose tests turn on `test-support`): the placement replay
//! (`docs/design/placement-replay.md`) measures by it how long a job a host was held for waited
//! past the start it was told while a job placed behind it ran on, and what each host's memory sum
//! charged each of its jobs at each walk. Nothing here places a job or changes what a walk does.

use std::collections::BTreeMap;

use js_jobs::JobId;
use js_sizing::JobCurve;
use js_types::HostId;

use super::Engine;
use super::jobs_backfill::Holders;
use crate::place::SchedPlacer;

/// A host the walk held for a job that waited.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Hold {
    /// The job the host is held for.
    pub job: JobId,
    /// The start the walk told the job there, in milliseconds from the walk.
    pub start_ms: u64,
}

/// A job the walk placed on a host it held for a job ahead of it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Backfilled {
    /// The job placed.
    pub job: JobId,
    /// The host it was placed on.
    pub host: HostId,
    /// The job the host was held for.
    pub held_for: JobId,
}

/// What one walk held and backfilled.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct LastWalk {
    /// Each host held as the walk ended, with the job it is held for and the start told it.
    pub held: BTreeMap<HostId, Hold>,
    /// The jobs the walk placed on a host it held, in the order it placed them.
    pub backfilled: Vec<Backfilled>,
}

/// What the engine keeps of its walks: the jobs the walk under way backfilled, and the last walk.
#[derive(Debug, Default)]
pub(super) struct Notes {
    walking: Vec<Backfilled>,
    last: LastWalk,
}

impl Engine {
    /// What the last walk of the queued jobs held and backfilled.
    pub(super) fn last_walk(&self) -> &LastWalk {
        &self.walk_notes.last
    }

    /// Notes that the walk under way placed `job` on a host held for a job ahead of it: `held`,
    /// the host and that job, when it did.
    pub(super) fn note_backfilled(&mut self, job: &JobId, held: Option<(&HostId, &JobId)>) {
        let backfilled = held.map(|(host, held_for)| Backfilled {
            job: job.clone(),
            host: host.clone(),
            held_for: held_for.clone(),
        });
        self.walk_notes.walking.extend(backfilled);
    }

    /// Notes that the walk under way ended holding `held`, each host from its start for its job
    /// of `holders`: the last walk from here on.
    pub(super) fn note_walk_end(&mut self, held: &BTreeMap<HostId, u64>, holders: &Holders) {
        let held = held.iter().filter_map(|(host, start_ms)| {
            let hold = |holder: &super::jobs_walker::Walker| Hold {
                job: holder.job.clone(),
                start_ms: *start_ms,
            };
            holders.get(host).map(|holder| (host.clone(), hold(holder)))
        });
        self.walk_notes.last = LastWalk {
            held: held.collect(),
            backfilled: std::mem::take(&mut self.walk_notes.walking),
        };
    }
}

impl SchedPlacer {
    /// What the last walk of the queued jobs held and backfilled.
    #[must_use]
    pub fn last_walk(&self) -> LastWalk {
        self.engine().last_walk().clone()
    }

    /// Each job of `host`'s memory sum as the last walk ended, in the sum's order (its live jobs,
    /// then the walk's placements), with what the sum charges it from the walk on: its term's
    /// curve, the readings' correction left out. `None` when the last walk had no memory sum of
    /// `host`.
    #[must_use]
    pub fn memory_terms(&self, host: &HostId) -> Option<Vec<(JobId, JobCurve)>> {
        let engine = self.engine();
        engine
            .remaining
            .charges
            .get(host)
            .map(|charge| charge.curves())
    }
}

#[cfg(test)]
#[path = "last_walk_tests.rs"]
mod tests;
