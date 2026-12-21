//! Where the walk of the last pass over the queued jobs ended ([`Resume`]), so that a pass that
//! finds only jobs newly queued since walks those alone, from there, and decides for them what a
//! walk of the whole queue would, but for what the clock alone moves within a window (below).
//!
//! A walk ([`js_sched::walk_in_order`]) is a prefix computation: what it decides for an entry
//! depends on the entries before it alone, through the hosts they hold, the entries that waited
//! (one of each size) and the room their placements took. So when the jobs it walked are still
//! the first of the queue, in the same order, and nothing else they were walked on changed, a
//! walk of the whole queue would decide for them as the last one did, and would be where the
//! last one ended when it reached the jobs behind them. Those are walked from there
//! ([`js_sched::walk_on`]): each is offered what a walk of the whole queue would offer it, the
//! hosts held for the jobs ahead of it held still, and a job the same size as one that waited
//! ahead of it is offered no host.
//!
//! A pass resumes the last walk when:
//!
//! - the last pass ran ([`super::jobs_seen`]), placed nothing (a placement changes the job
//!   tables, and the walk ended with it held) and failed nothing;
//! - every change of the job tables since was a job newly queued (a queued job whose queue
//!   status alone changed is no change: no placement reads it), the engine's picture of the
//!   hosts, the hosts offered, heard from and tainted and the whole-node settings are as they
//!   were, and pass 2 told nothing since: [`SchedPlacer::place_jobs_if_changed`] checks it;
//! - the jobs the last walk was given, in its order, are the first the queue offers now
//!   ([`super::jobs_retry`]'s order, which takes a job whose backoff ends and re-sorts the jobs
//!   that aged), on the same open hosts with the same cordons lapsed, and every job behind them
//!   books a shape, not the whole host ([`Resume::matching`]).
//!
//! - the pass runs within a window ([`WINDOW_MS`], 2 s) of the walk of the whole queue the last
//!   walk resumed from, or was, and past it the whole queue is walked again. A resumed walk's end
//!   keeps the time of the walk of the whole queue it began from, so resumed walks one after
//!   another never stretch past that window.
//!
//! A resumed walk builds its hosts' sums again at its own time, so it holds each host the last
//! walk held again for the job it was held for, from the start those sums tell for it there, with
//! that job's terms in them ([`super::Engine::hold_again`]): a job behind it is judged beside the
//! held job where it is expected to start by the sums the job is judged on, not where it was
//! expected to start when the last walk ran. A host that books no CPU by curve keeps the start
//! it was held at.
//!
//! What the clock alone moves within that window is left to the next walk of the whole queue, at
//! the latest the tick's, as a pass skipped after a heartbeat leaves it: the room the running
//! jobs' curves leave is judged at the resumed walk's time for its own jobs alone, and the
//! whole-host jobs are not marked or committed again. A resumed walk writes the queue status of
//! the jobs it walks alone; the jobs ahead of them keep what the last pass wrote.
//!
//! [`SchedPlacer::place_jobs_if_changed`]: crate::place::SchedPlacer::place_jobs_if_changed

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{JobId, JobRecord, Needs};
use js_sched::Walked;
use js_types::HostId;
use js_types::sched::FarmTime;

use super::jobs::OpenHost;
use super::jobs_backfill::Holders;
use super::jobs_walker::Walker;

/// How long after a walk of the whole queue a walk may resume from where it ended, in
/// milliseconds: the most a held host's start, counted from that walk, is taken to be off by.
const WINDOW_MS: u64 = 2_000;

/// Where one walk of the queued jobs ended: the walk's own state, with each job that waited (one
/// of each size) as the walk offered it, its index there.
#[derive(Debug, Clone)]
pub(crate) struct WalkEnd {
    /// When the walk of the whole queue this one began from ran (this one, when it walked the
    /// whole queue).
    at: FarmTime,
    /// The hosts open and held, each held one with its start in milliseconds from `at`, and the jobs
    /// that waited, each the index of its own in `waiters`.
    walked: Walked<usize, HostId, u64>,
    /// Each job that waited, as the walk offered it, with when it ends ([`super::Engine::job_end`]).
    waiters: Vec<(Walker, Option<u64>)>,
    /// The job each host of `walked` is held for, so that a walk resumed from here holds it again
    /// from the start its own sums tell ([`super::Engine::hold_again`]).
    holders: Holders,
}

/// The walkers of a walk, the hosts each could run on and when each ends, by index.
type Walking<'h> = (Vec<Walker>, Vec<BTreeSet<&'h HostId>>, Vec<Option<u64>>);

impl WalkEnd {
    /// A walk of no job yet on `hosts` at `at`.
    pub(super) fn start(hosts: &BTreeSet<HostId>, at: FarmTime) -> Self {
        Self {
            at,
            walked: Walked::new(hosts),
            waiters: Vec::new(),
            holders: Holders::new(),
        }
    }

    /// When the walk of the whole queue this one began from ran.
    pub(super) fn began(&self) -> FarmTime {
        self.at
    }

    /// Whether a walk at `now` is within the window of the walk of the whole queue this one began
    /// from, where the starts it holds stand.
    fn within_window(&self, now: FarmTime) -> bool {
        now.as_millis().saturating_sub(self.at.as_millis()) < WINDOW_MS
    }

    /// The state a walk of `walking`, the jobs behind those this one walked, goes on from, with
    /// the job each held host is held for, and the walkers, the hosts each could run on and the
    /// ends of the jobs that waited in this one first: indices from `walked.waited.len()` on are
    /// `walking`'s.
    pub(super) fn behind<'h>(
        self,
        (walkers, usable, ends): Walking<'h>,
    ) -> (Walked<usize, HostId, u64>, Holders, Walking<'h>) {
        let ahead = self.waiters.len();
        let (mut all, mut all_ends): (Vec<Walker>, Vec<Option<u64>>) =
            self.waiters.into_iter().unzip();
        all.extend(walkers);
        all_ends.extend(ends);
        // A job that waited ahead is only ever compared for its size: no host is offered it.
        let mut all_usable = vec![BTreeSet::new(); ahead];
        all_usable.extend(usable);
        (self.walked, self.holders, (all, all_usable, all_ends))
    }

    /// Where a walk that began from the walk of the whole queue at `at` and stands at `walked`
    /// ended, the jobs it names by their index in `walkers`, each ending as `ends` says, and each
    /// host it holds held for its job of `holders`.
    pub(super) fn of(
        at: FarmTime,
        mut walked: Walked<usize, HostId, u64>,
        (walkers, ends): (&[Walker], &[Option<u64>]),
        mut holders: Holders,
    ) -> Self {
        let waited = std::mem::take(&mut walked.waited);
        let waiters: Vec<(Walker, Option<u64>)> = waited
            .into_iter()
            .map(|at| (walkers[at].clone(), ends[at]))
            .collect();
        walked.waited = (0..waiters.len()).collect();
        holders.retain(|host, _| walked.held.contains_key(host));
        Self {
            at,
            walked,
            waiters,
            holders,
        }
    }
}

/// Where the walk of the last pass ended, with the jobs it was given, in its order, and the
/// hosts it was offered.
#[derive(Debug, Clone)]
pub(crate) struct Resume {
    /// The jobs the walk was given, in its order.
    ready: Vec<JobId>,
    /// The hosts open to jobs it was offered, cordoned hosts left out.
    open: BTreeMap<HostId, OpenHost>,
    end: WalkEnd,
}

impl Resume {
    /// The last walk, given `ready` on `open`, that ended at `end`.
    pub(super) fn new(
        ready: &[JobRecord],
        open: &BTreeMap<HostId, OpenHost>,
        end: WalkEnd,
    ) -> Self {
        Self {
            ready: ready.iter().map(|job| job.id.clone()).collect(),
            open: open.clone(),
            end,
        }
    }

    /// How many of `ready`, the jobs a walk on `open` at `now` would be given, are the jobs the
    /// last walk was given, with where it ended: when they are the first of `ready`, in its
    /// order, `open` is the hosts it was offered, every job behind them books a shape, and `now`
    /// is within the window of the walk of the whole queue it began from (the module's doc).
    /// `None` otherwise: the whole queue is walked.
    pub(super) fn matching(
        self,
        (open, now): (&BTreeMap<HostId, OpenHost>, FarmTime),
        ready: &[JobRecord],
    ) -> Option<(usize, WalkEnd)> {
        let ahead = self.ready.len();
        let (walked, behind) = ready.split_at_checked(ahead)?;
        let same = walked.iter().map(|job| &job.id).eq(self.ready.iter());
        let shaped = behind
            .iter()
            .all(|job| matches!(job.spec.needs, Needs::Shape(_)));
        let fresh = self.end.within_window(now);
        (same & shaped & fresh & (self.open == *open)).then_some((ahead, self.end))
    }
}

#[cfg(test)]
#[path = "jobs_resume_tests.rs"]
mod tests;
