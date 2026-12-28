//! Whether the oldest queued job's CPU has room on the hosts the walk judges by their sums
//! ([`super::curve_room`]): the job read as the walk reads a queued job (its classes' curve from
//! age 0, or its flat figure for 62 s), tested against each curve host's table as the walk built it
//! and before it placed anything, as a placement is tested ([`super::curve_table::HostTable::fits`]).
//! It fits when it fits some host's table. The pass tells it to `/metrics` with the job's wait
//! ([`super::jobs_oldest`]); nothing here places or refuses a job.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{JobId, JobRecord};
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::jobs::OpenHost;
use super::jobs_walker::walker;
use crate::sizes::{Curves, day_of};

/// What the walk found of the oldest queued job's CPU on the curve hosts.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct OldestRoom {
    /// Whether the job's CPU curve fits the table of some curve host.
    pub(super) fits: bool,
    /// The hosts the walk judged by their tables, whatever their room.
    pub(super) hosts: BTreeSet<HostId>,
}

/// The oldest queued job a pass watches, and what the walk found of it.
#[derive(Debug, Default)]
pub(super) struct OldestWatch {
    job: Option<JobId>,
    room: Option<OldestRoom>,
}

impl Engine {
    /// Has the next walk test `job`, the oldest queued job of the pass (`None`: none is queued),
    /// against the curve hosts' tables, and forgets what an earlier walk found.
    pub(super) fn watch_oldest(&mut self, job: Option<JobId>) {
        self.book.oldest = OldestWatch { job, room: None };
    }

    /// Tests the watched job, when it is one of `queued`, a job of shares, against the table of each
    /// curve host of the walk beginning at `now` over `open`, before the walk places anything.
    /// Nothing unless the mode is [`Curves::On`].
    pub(super) fn note_oldest(
        &mut self,
        queued: &[JobRecord],
        open: &BTreeMap<HostId, OpenHost>,
        now: FarmTime,
    ) {
        let watched = self.book.oldest.job.as_ref();
        let record = watched.and_then(|job| queued.iter().find(|queued| queued.id == *job));
        let Some(record) = record.filter(|_| self.curves == Curves::On) else {
            return;
        };
        let sized = self.sized_job(record, day_of(now), open);
        let Some(walker) = walker(&sized, now) else {
            return;
        };
        let term = self.shaped(walker, record, now).cpu_term();
        self.book.oldest.room = Some(self.room_for(&term));
    }

    /// What the walk found of the watched job, once.
    pub(super) fn take_oldest_room(&mut self) -> Option<OldestRoom> {
        self.book.oldest.room.take()
    }
}
