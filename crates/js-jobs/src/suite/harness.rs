//! The store a suite check runs against ([`Rig`]): its clock, the wrapper that interferes with
//! its commits, and the job store over the wrapper, with the writes the checks share.

use std::sync::Arc;
use std::time::Duration;

use js_state::conformance::Backend;
use js_state::{CommitStats, Cond, ManualClock, Store, Txn, Versioned};

use super::{full_spec, host, job_id, share};
use crate::interfere::Interfere;
use crate::{JobId, JobSpec, JobState, JobStore, NewJob, RandomIds};

/// A store under test: its clock, the wrapper that interferes with its commits, and the job
/// store over the wrapper.
pub(crate) struct Rig<S> {
    /// The store's clock.
    pub(crate) clock: Arc<ManualClock>,
    /// The wrapped store.
    pub(crate) store: Arc<Interfere<S>>,
    /// The job store under test.
    pub(crate) jobs: JobStore<Interfere<S>>,
}

/// A fresh store of `backend` with a job store over it.
pub(crate) fn rig<B: Backend>(backend: &B) -> Rig<B::Store> {
    let clock = Arc::new(ManualClock::default());
    let store = Arc::new(Interfere::new(backend.open(Arc::clone(&clock))));
    let jobs = JobStore::new(Arc::clone(&store), RandomIds).expect("the job store opens");
    Rig { clock, store, jobs }
}

impl<S: Store> Rig<S> {
    /// Moves the clock on, so the next write's time differs from the last one's.
    pub(crate) fn tick(&self) {
        self.clock.advance(Duration::from_secs(1));
    }

    /// Records a queued job `text` with the full spec.
    pub(crate) fn queue(&self, text: &str) -> JobId {
        self.queue_spec(text, full_spec())
    }

    /// Records a queued job `text` with `spec`.
    pub(crate) fn queue_spec(&self, text: &str, spec: JobSpec) -> JobId {
        let inserted = self
            .jobs
            .insert_queued(NewJob {
                id: Some(job_id(text)),
                spec,
                priority: 0,
                client: None,
            })
            .expect("a fresh job is recorded");
        assert!(inserted.created, "a fresh job is created");
        inserted.record.id
    }

    /// Records a queued job `text` with the full spec but no host port, so that a claimed
    /// placement of it is not refused for a port another job on the host holds.
    pub(crate) fn queue_portless(&self, text: &str) -> JobId {
        self.queue_spec(
            text,
            JobSpec {
                ports: Vec::new(),
                ..full_spec()
            },
        )
    }

    /// Records the job `text` and places it on `host-a` with [`share`].
    pub(crate) fn placed(&self, text: &str) -> JobId {
        let id = self.queue(text);
        self.jobs
            .place(&id, host("host-a"), share())
            .expect("a queued job is placed");
        id
    }

    /// Records the job `text`, places it and moves it to running.
    pub(crate) fn running(&self, text: &str) -> JobId {
        let id = self.placed(text);
        self.jobs
            .transition(&id, JobState::Placed, JobState::Starting)
            .expect("placed to starting");
        self.jobs
            .transition(&id, JobState::Starting, JobState::Running)
            .expect("starting to running");
        id
    }

    /// The raw row `key`.
    pub(crate) fn raw(&self, key: &str) -> Option<Versioned> {
        self.store.get(key).expect("the store is reachable")
    }

    /// Writes `value` under `key` as it is, past the job store, and then indexes the tables
    /// as the first open of a build does ([`Rig::reindex`]): the row is what a later build, an
    /// earlier release or a hand left in the tables, which that backfill indexes.
    pub(crate) fn put_raw(&self, key: &str, value: Vec<u8>) {
        self.store
            .inner()
            .txn(Txn::new().put(key, value, Cond::Any))
            .expect("the store is reachable")
            .expect("an unconditional put commits");
        self.reindex();
    }

    /// Removes the row `key`, past the job store, and then indexes the tables as
    /// [`Rig::put_raw`] does.
    pub(crate) fn delete_raw(&self, key: &str) {
        self.store
            .inner()
            .txn(Txn::new().delete(key, Cond::Any))
            .expect("the store is reachable")
            .expect("an unconditional delete commits");
        self.reindex();
    }

    /// Runs the index backfill the first open of a build runs ([`JobStore::backfill_indexes`]),
    /// past the interference, over rows written past the job store.
    pub(crate) fn reindex(&self) {
        let jobs = JobStore::new(self.store.inner(), RandomIds).expect("the job store opens");
        jobs.backfill_indexes().expect("the backfill runs");
    }

    /// A second writer over the wrapped store: its commits pass the interference by, so a
    /// hook can use it to commit between an operation's read and its commit.
    pub(crate) fn other(&self) -> JobStore<S> {
        JobStore::new(self.store.inner(), RandomIds).expect("a second writer opens")
    }

    /// A job store over the wrapped store (interference included) minting from `ids`.
    pub(crate) fn minting<I: crate::IdSource>(&self, ids: I) -> JobStore<Interfere<S>, I> {
        JobStore::new(Arc::clone(&self.store), ids).expect("a job store opens")
    }

    /// Every row and the commit counters.
    pub(crate) fn snapshot(&self) -> (Vec<(String, Versioned)>, CommitStats) {
        let rows = self.store.scan_prefix("").expect("the store is reachable");
        (rows, self.store.commit_stats())
    }

    /// How many job rows there are.
    pub(crate) fn job_rows(&self) -> usize {
        self.store
            .scan_prefix(crate::keys::JOB)
            .expect("the store is reachable")
            .len()
    }
}
