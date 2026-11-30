//! The checks' reading of the host, off the lifecycle's worker.
//!
//! A look at the host reads the entry of every process in `/proc` (its `stat`, `status` and
//! `cgroup`), the mounts, the users, the groups, the modules and the watched directories. On
//! a node that runs many jobs that is thousands of processes, and the read takes hundreds of
//! milliseconds. On the worker it held every order and every step of the host that long, once
//! for every job that ended. With a reader ([`Integrity::reading_off`]) the read runs on a
//! thread of its own (`js-checks`), and the worker only compares what it read with the
//! baseline:
//!
//! 1. The first call of [`CheckHook::poll`] for a run (or the first after its settle wait)
//!    asks for a reading and answers [`Checked::Wait`] of no time: the job waits in its
//!    checks with its slot booked, and the lifecycle asks again at its next step, which the
//!    thread's ring brings once the reading is in.
//! 2. Every later call adds the containers, slots and mount directories it names (those of
//!    the host's other jobs then) to those the calls before it named ([`Books`]), and judges
//!    once the reading is in, against all of them.
//!
//! The worker goes on while the thread reads, so a start can make a container whose
//! processes the read sees, and a job can end and its container go after the read saw its
//! processes. Neither is a leftover of the run checked, and the books of one call would call
//! it one. Every container is named by the lifecycle from the step that begins it to the step
//! that takes the answer of its removal (which is given once its processes are gone), and the
//! lifecycle calls the checks of the run at every step it waits in them. So every container
//! whose processes the read can see is named by one of the calls from the one that asked for
//! the reading to the one that judges: before the ask a removed container has no process left
//! to read, and one begun after it is named by the call of the step that begins it. The
//! books of all those calls are what the reading is judged against, and what a pass leaves out
//! of the next baseline.
//!
//! One reading is out at a time, as one check runs at a time (the lifecycle checks one job
//! at a time). The reading of a run whose checks are asked no more (a call for another run)
//! is forgotten.
//!
//! [`Integrity::reading_off`]: super::Integrity::reading_off
//! [`CheckHook::poll`]: crate::lifecycle::CheckHook::poll
//! [`Checked::Wait`]: crate::lifecycle::Checked::Wait

use std::collections::BTreeSet;
use std::path::PathBuf;
use std::sync::Arc;

use super::HostView;
use super::compare::{Raw, read};
use crate::lifecycle::{Finished, RunHandle, Wake};
use crate::pool::{Pending, Poll, Pool};

/// What makes a view of the host on the thread that reads it.
pub(super) type Views = Arc<dyn Fn() -> Box<dyn HostView> + Send + Sync>;

/// The thread the checks read the host on, and how it makes its view of the host.
pub(super) struct Reader {
    pool: Pool,
    views: Views,
}

impl Reader {
    /// A reader over the views `views` makes, on a thread of its own that rings `wake` once
    /// a reading is in; none when the thread cannot be made.
    pub(super) fn new(views: Views, wake: Wake) -> Option<Self> {
        let mut pool = Pool::named(1, "js-checks").ok()?;
        pool.set_wake(wake);
        Some(Self { pool, views })
    }

    /// Asks the thread for a reading of the host with the directories `watch`, for the check
    /// after `job`: its first look, or its second when `seen` holds the processes of the
    /// first.
    pub(super) fn ask(
        &self,
        job: &Finished<'_>,
        seen: Option<BTreeSet<(u32, u64)>>,
        watch: &[PathBuf],
    ) -> Out {
        let (views, watch) = (Arc::clone(&self.views), watch.to_vec());
        // No deadline: a read of `/proc` ends, and a thread that lost it answers so.
        let reading = self.pool.run(u64::MAX, move || read(&*views(), &watch));
        Out {
            run_id: job.run_id.to_owned(),
            seen,
            reading,
            books: Books::default().with(job),
        }
    }
}

/// A reading that is out for the check of a run: which look it is, and what every call since
/// it was asked named of the host's other jobs.
pub(super) struct Out {
    run_id: String,
    /// The processes of the first look, for a second.
    seen: Option<BTreeSet<(u32, u64)>>,
    reading: Pending<Raw>,
    books: Books,
}

impl Out {
    /// The run the reading is for.
    pub(super) fn run_id(&self) -> &str {
        &self.run_id
    }

    /// The reading with what `job` names added to its books, and the reading's answer if it
    /// has come.
    pub(super) fn follow(mut self, job: &Finished<'_>) -> (Self, Poll<Raw>) {
        self.books = self.books.with(job);
        // The deadline is never reached: only an answer or its loss ends the wait.
        let answer = self.reading.poll(0);
        (self, answer)
    }

    /// The books of the reading, and the processes of the first look for a second.
    pub(super) fn into_books(self) -> (Books, Option<BTreeSet<(u32, u64)>>) {
        (self.books, self.seen)
    }
}

/// What the calls of a check named of the host's other jobs, together.
#[derive(Default)]
pub(super) struct Books {
    live: Vec<RunHandle>,
    live_slots: Vec<u32>,
    held_mounts: Vec<PathBuf>,
}

impl Books {
    /// These books with what `job` names added, each named once.
    fn with(mut self, job: &Finished<'_>) -> Self {
        self.live.extend(job.live.iter().cloned());
        self.live.sort();
        self.live.dedup();
        self.live_slots.extend(job.live_slots.iter().copied());
        self.live_slots.sort_unstable();
        self.live_slots.dedup();
        self.held_mounts.extend(job.held_mounts.iter().cloned());
        self.held_mounts.sort();
        self.held_mounts.dedup();
        self
    }

    /// `job` with these books in place of its own.
    pub(super) fn finished<'a>(&'a self, job: &Finished<'a>) -> Finished<'a> {
        Finished {
            run_id: job.run_id,
            live: &self.live,
            slot: job.slot,
            live_slots: &self.live_slots,
            held_mounts: &self.held_mounts,
        }
    }
}
