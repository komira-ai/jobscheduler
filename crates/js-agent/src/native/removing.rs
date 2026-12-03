//! The removal of a run off the lifecycle's worker ([`Runtime::removing`]).
//!
//! A removal sweeps the run's processes, unmounts what it mounted below `exec/`, copies its
//! outputs, commits its put, retires its account (every process of the uid killed, the
//! record and the home deleted, then the pool filled again, which makes an account) and marks
//! its lease done: subprocesses, directory-service calls and synced writes, from tens of
//! milliseconds to seconds. On the worker it held every other job's start and every order
//! behind it. [`NativeRuntime::remove_off_worker`] runs it on the thread of the removal pool
//! (`js-remove`), so the worker goes on with every other job while a finished job's run is
//! taken apart; the pool rings the lifecycle's [`Wake`] once it answered, and the next step
//! takes the answer.
//!
//! The thread is given the [`Run`] and its put, taken out of the runtime's books, and a
//! [`Remover`]: shares of the account pool, the process table and the unmounts, and copies of
//! the settings, nothing of the worker's. Its answer gives both back with what the
//! retirement did. A retirement that failed (an account the pool holds) puts the run and its
//! put back in the books, so a later removal goes over it again, as a failed
//! [`Runtime::remove`] always did; every other answer settles the run on the worker
//! ([`NativeRuntime::settle_removal`]), which keeps what the put committed for the lifecycle
//! to ask.
//!
//! The pool has one thread: the retirements and the fills of the pool ran one at a time on
//! the worker, and still do. While a removal of a run is under way, a [`Runtime::remove`] of
//! it fails and changes nothing: the thread holds the run. A thread that ends without an
//! answer (it panicked) loses the run it was given: every later removal of it fails, and its
//! lease stays live in the journal, so the next process's pool retires its account.
//!
//! [`Runtime::removing`]: crate::lifecycle::Runtime::removing
//! [`Runtime::remove`]: crate::lifecycle::Runtime::remove

use std::collections::{BTreeMap, BTreeSet};
use std::io;
use std::sync::Arc;

use super::put::{self, PutConfig, PutRun};
use super::run::Run;
use super::{NativeRuntime, Unmounter, accounts, end, journal::Journal, logs, outputs, profile};
use crate::lifecycle::{Removal, RunHandle, RuntimeError, Wake};
use crate::mac_accounts::{Pool as AccountPool, Retired};
use crate::mac_sweep::ProcessTable;
use crate::pool::{Pending, Poll, Pool};

/// The threads of the removal pool: one, so retirements stay one at a time.
const THREADS: usize = 1;

/// What the removal of a run gives back to the worker: the run and its put, and what the
/// retirement of its account did (`None` for a run with no account to retire), or why it
/// failed.
pub(super) struct Answer {
    run: Box<Run>,
    put: Option<PutRun>,
    retired: Result<Option<(String, Retired)>, RuntimeError>,
}

/// The removals under way: by lease, the answer to come; and the leases whose removal's
/// thread ended without an answer, whose run is lost.
pub(super) struct Removals {
    pool: Pool,
    under_way: BTreeMap<String, Pending<Answer>>,
    lost: BTreeSet<String>,
}

impl Removals {
    /// The pool of [`THREADS`] threads, with nothing under way and nothing lost.
    ///
    /// # Errors
    /// The thread could not be made.
    pub(super) fn new() -> io::Result<Self> {
        Ok(Self {
            pool: Pool::named(THREADS, "js-remove")?,
            under_way: BTreeMap::new(),
            lost: BTreeSet::new(),
        })
    }

    /// Rings `wake` whenever a removal begun from now on has answered.
    pub(super) fn set_wake(&mut self, wake: Wake) {
        self.pool.set_wake(wake);
    }

    /// Why a removal of the run `lease` on the caller's thread is refused: one is under way,
    /// or the thread of an earlier one lost the run; `None` otherwise.
    fn refusal(&self, lease: &str) -> Option<String> {
        if self.under_way.contains_key(lease) {
            return Some(format!("remove {lease}: its removal is under way"));
        }
        self.lost.contains(lease).then(|| {
            format!("remove {lease}: its removal ended without an answer, and the run is lost")
        })
    }
}

/// What the removal of a run needs, shared with the thread of the removal pool.
pub(super) struct Remover {
    accounts: Option<Arc<AccountPool>>,
    table: Arc<dyn ProcessTable + Send + Sync>,
    unmounter: Unmounter,
    put: Option<PutConfig>,
    journal: Journal,
    max_file_bytes: u64,
}

impl NativeRuntime {
    /// What a removal takes a run apart with.
    fn remover(&self) -> Remover {
        Remover {
            accounts: self.pool.clone(),
            table: Arc::clone(&self.table),
            unmounter: Arc::clone(&self.unmounter),
            put: self.put.clone(),
            journal: self.journal.clone(),
            max_file_bytes: self.config.max_file_bytes,
        }
    }

    /// Removes the run `id` on the caller's thread ([`Runtime::remove`]; see the module
    /// `native/remove.rs`). A run this runtime does not hold has its lease marked done; one
    /// whose removal is under way off the worker fails and is left to it, and so does one
    /// whose removal's thread lost it (its lease stays live).
    ///
    /// [`Runtime::remove`]: crate::lifecycle::Runtime::remove
    pub(super) fn remove_run(&mut self, id: &RunHandle) -> Result<(), RuntimeError> {
        if let Some(why) = self.removals.refusal(&id.0) {
            return Err(RuntimeError::new(why));
        }
        let Some(run) = self.runs.remove(&id.0) else {
            let _ = self.journal.done(&id.0);
            return Ok(());
        };
        let put = self.puts.remove(&id.0);
        let answer = self.remover().remove(&id.0, Box::new(run), put);
        self.settle_removal(&id.0, answer)
    }

    /// Begins the removal of the run `id` on the thread of the removal pool, or follows the
    /// one under way ([`Runtime::removing`]): once it answered, the run is settled
    /// ([`NativeRuntime::settle_removal`]) and the removal forgotten. A run this runtime does
    /// not hold is removed on the caller's thread, which only marks its lease done.
    ///
    /// [`Runtime::removing`]: crate::lifecycle::Runtime::removing
    pub(super) fn remove_off_worker(&mut self, id: &RunHandle) -> Removal {
        if let Some(pending) = self.removals.under_way.remove(&id.0) {
            return match pending.poll(0) {
                Poll::Waiting => {
                    self.removals.under_way.insert(id.0.clone(), pending);
                    Removal::Pending
                }
                Poll::Answered(answer) => Removal::Done(self.settle_removal(&id.0, answer)),
                // A thread that never answered (it panicked) lost the run: every later removal
                // of it fails, its lease stays live in the journal, and the next process
                // retires its account at the pool's open.
                Poll::Unanswered(why) => {
                    self.removals.lost.insert(id.0.clone());
                    let why = format!("remove {}: the removal {why}", id.0);
                    Removal::Done(Err(RuntimeError::new(why)))
                }
            };
        }
        let Some(run) = self.runs.remove(&id.0) else {
            return Removal::Done(self.remove_run(id));
        };
        let put = self.puts.remove(&id.0);
        let (remover, lease) = (self.remover(), id.0.clone());
        let pending = self
            .removals
            .pool
            .run(u64::MAX, move || remover.remove(&lease, Box::new(run), put));
        self.removals.under_way.insert(id.0.clone(), pending);
        Removal::Pending
    }

    /// Takes the answer of the removal of the run `lease` into the books: a retirement that
    /// failed puts the run and its put back and fails the removal; otherwise the account it
    /// retired is the last retired, what its put committed is kept for the lifecycle to ask,
    /// and outputs that could not be copied, or a commit that failed, fail it as its outputs.
    pub(super) fn settle_removal(
        &mut self,
        lease: &str,
        answer: Answer,
    ) -> Result<(), RuntimeError> {
        let Answer { run, put, retired } = answer;
        let retired = match retired {
            Ok(retired) => retired,
            Err(why) => {
                self.runs.insert(lease.to_owned(), *run);
                if let Some(put) = put {
                    self.puts.insert(lease.to_owned(), put);
                }
                return Err(why);
            }
        };
        if let Some(retired) = retired {
            self.last_retired = Some(retired);
        }
        if let Some(put) = put {
            self.puts.insert(lease.to_owned(), put);
        }
        let put = put::end_run(&mut self.puts, &mut self.committed, lease);
        let failed = run.collected.map(|done| done.failed);
        match failed.unwrap_or_default() {
            failed if failed.is_empty() => put,
            failed => Err(RuntimeError::outputs(format!(
                "outputs not copied: {}",
                outputs::told(&failed)
            ))),
        }
    }
}

impl Remover {
    /// Takes the run `lease` apart, in the order of the module `native/remove.rs`, and marks
    /// its lease done once its account is retired (a run with no account has none to retire).
    fn remove(&self, lease: &str, mut run: Box<Run>, mut put: Option<PutRun>) -> Answer {
        // First, so nothing the job left writes into its folder while the outputs are copied.
        // A sweep that is not clean goes on to the retirement, which kills the uid again.
        if let Some(job) = &run.job {
            let _ = end::end_processes(lease, job, &*self.table);
            // Then, before anything is read from `exec/`: a file system mounted below it hides
            // what is under the mount point.
            if let Err(why) = (self.unmounter)(&profile::run_dir(&job.home)) {
                tracing::warn!("native {lease}: not every mount below exec/ was unmounted: {why}");
            }
        }
        run.collect(lease, self.max_file_bytes);
        logs::close(&mut run.logs, &run.scratch);
        put::commit_run(put.as_mut(), self.put.as_ref(), lease, &run);
        let retired = self.retire(&mut run);
        if retired.is_ok() {
            let _ = self.journal.done(lease);
        }
        Answer { run, put, retired }
    }

    /// Retires the account of `run`'s job, when it has one on a runtime whose pool is open
    /// (a job exists only there): what the retirement did, or why it failed, and the job then
    /// stays with the run for a later removal.
    fn retire(&self, run: &mut Run) -> Result<Option<(String, Retired)>, RuntimeError> {
        let Some(mut job) = run.job.take() else {
            return Ok(None);
        };
        let Some(accounts) = &self.accounts else {
            return Ok(None);
        };
        match accounts::retire(accounts, job.account.clone()) {
            Ok(retired) => {
                // Every process of the account is gone, the supervisor's too: one more look
                // reaps it, so the agent keeps no zombie of the run.
                let _ = job.supervised.try_exit();
                Ok(Some((job.account.name.clone(), retired)))
            }
            Err(why) => {
                run.job = Some(job);
                Err(why)
            }
        }
    }
}
