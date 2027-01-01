//! The job pass of the tick: the half of a job's life that only time and host presence drive
//! (design section 6.1, "the one place time acts").
//!
//! [`run`] is one pass over the job and allocation tables, in the order of section 6.1:
//!
//! 1. **End what ran out of time.** First the prepares ([`job_whole::expire_prepares`]): a
//!    placed whole-host job whose host did not report ready by the allocation's prepare
//!    deadline fails its prepare, going back to queued or, after `max_replace` of them,
//!    failing to start with `exclusive-not-ready`, its allocation freed in the same commit
//!    (no container exists to confirm). Then ([`job_expiry::expire`]): a queued job past its
//!    pool's `max_queue_wait` (counted from its submit, or for a later attempt from the end of
//!    its retry's backoff) fails to start with `no-capacity`; a placed or starting job past its
//!    pool's `start_timeout` fails to start with `start-timeout`, or is queued for its next
//!    attempt when its retry policy leaves one ([`crate::job_retry`]), its allocation moving to
//!    releasing in the same commit (the stop rides on each heartbeat reply while
//!    the host lists the job, [`crate::per_job::stops_for`]). Then the retention sweep
//!    deletes each ended job past its retention end with its result
//!    ([`js_jobs::JobStore::tick`]); a job that has not ended is never deleted, and no log
//!    object is touched.
//! 2. **Settle allocations** ([`job_loss::lose_absent`]): each host that holds a live
//!    allocation is read once, from its `node/` row; a host that has none, which the provider's
//!    removal of it left ([`Rows`]), has its allocations freed and its jobs lost, or queued for
//!    their next attempt when their retry policy leaves one, each in a commit that checks the
//!    row is still absent (design `multi-instance.md`, G6). Every host is read before any is
//!    settled: when more than one host, and more than half of the hosts that hold a live
//!    allocation, read absent, the store's rows are wrong rather than the hosts, and the pass
//!    settles none of them (the brake, [`job_loss::brakes`]): it logs them at error, counts
//!    the pass and sets the gauge of held hosts, until rows come back or an operator settles
//!    a host by name ([`job_loss::settle_absent`]).
//! 3. **End the jobs of a host silent past the limit** ([`job_loss::lose_silent`]): a host
//!    whose `node/` row was last heard the limit the row holds (the server's `silence_limit`,
//!    30 minutes by default, as its last welcome sent it to an agent that reports
//!    `silence-bound`; a row without one is never judged) or more before `now` has its placed,
//!    starting and running jobs ended as lost, with the cause
//!    `host-silent` and no retry, their allocations moved to releasing, not freed. It comes
//!    after the second step, so a host both absent and silent is settled as absent.
//!
//! After a pass that succeeded, the same server deletes the usage history rows the frees wrote
//! in the job store's database that ended more than `--history-retention-days` ago, a few
//! pages a pass ([`crate::job_store::HistoryTrim`]). After the passes, whether they succeeded
//! or not, the tick trims the job store's change feed to its newest `--job-feed-retention`
//! changes ([`crate::job_store::FeedTrim`]). A failed prune or trim is logged and never fails
//! the pass.
//!
//! Presence and marks (`registry.advance()`) and placement follow in the tick
//! ([`crate::api::Shared::tick`]). Every state change is one store transaction carrying the
//! allocation change that goes with it (section 8, row 25). Every deadline the pass judges was
//! stamped by the store's clock, by whichever server wrote it, so the pass judges them by the
//! same clock: `now` is the store's reading ([`js_jobs::JobStore::now`]), taken once per pass,
//! and the duty claims read it too. A pass whose store cannot read its clock decides nothing.
//! The server's own clock only measures how long the pass took.
//!
//! The third step counts a host's silence from the later of its row's last hearing and the
//! server's [`SilenceFloor`]: the store's time when this server's pass first read the store's
//! clock after the server booted or after a pass that failed. A host is never judged silent for
//! a time no server could hear it or the store could not be read: after any such outage each
//! host has the whole limit to be heard again. The agent stops its own jobs before the limit,
//! so by the time the pass ends a host's jobs the agent has stopped them. See [`crate::job_loss`] for why no job runs
//! twice.
//!
//! The pass holds each queue-wait and start deadline to at least the job's deadline floor,
//! which [`js_jobs::JobStore::raise_at_boot`] raises, with the retention ends, to the boot plus
//! 120 s in one transaction when the server opens the job store, before its first tick
//! ([`crate::job_store::open`]): an outage longer than a queue wait, a start timeout or a
//! retention window fails no queued job, ends no start and deletes no result at the first
//! tick. At the first boot over a store, the same transaction replaces by their digests the
//! files' contents that a row of an ended job still holds.

use std::sync::{Mutex, PoisonError};
use std::time::Duration;

use js_jobs::{JobId, JobStoreError, StartFailure};
use js_registry::WholeNodeConfig;
use js_state::StoreTime;
use js_types::Clock;
use js_types::HostId;
use tracing::{info, warn};

use crate::agents::Agents;
use crate::job_expiry::{self, JobLimits};
use crate::job_loss::{self, Observe, RowRead, Seen};
use crate::job_store::ServerJobs;
use crate::job_whole;
use crate::metrics::MetricsSink;
use crate::store::names::{self, DUTY_CLAIM, FORGET_SILENT, HISTORY_TRIM};
use crate::store_health::{FailureKind, Pass};

/// The periodic duty of the job pass ([`run`]), as the servers claim it ([`js_jobs::JobStore::claim_duty`]).
const JOB_PASS: &str = "job-pass";

/// The periodic duty of the feed's trim, as the servers claim it.
const FEED_TRIM: &str = "feed-trim";

/// What one pass changed.
#[derive(Debug, Default, PartialEq, Eq)]
pub(crate) struct Passed {
    /// The whole-host jobs whose prepare ran out of time: each went back to queued, failed to
    /// start with `exclusive-not-ready`, or, with a cancel intent, was cancelled.
    pub(crate) unprepared: Vec<JobId>,
    /// The jobs that ran out of time, with how each failed to start.
    pub(crate) expired: Vec<(JobId, StartFailure)>,
    /// The ended jobs deleted at their retention end.
    pub(crate) deleted: Vec<JobId>,
    /// The jobs lost because the provider read their host absent.
    pub(crate) lost: Vec<JobId>,
    /// The jobs lost because their host was silent past the server's `silence_limit`.
    pub(crate) silent: Vec<JobId>,
    /// The hosts read absent that the brake on mass absence kept from settlement
    /// ([`job_loss::brakes`]), in id order: counted in the pass's log line, not a change.
    pub(crate) braked: Vec<HostId>,
}

impl Passed {
    /// Whether the pass changed nothing (hosts the brake held are no change).
    fn is_empty(&self) -> bool {
        self.unprepared.is_empty()
            & self.expired.is_empty()
            & self.deleted.is_empty()
            & self.lost.is_empty()
            & self.silent.is_empty()
    }
}

/// One pass over `jobs` at `now`, under `limits` and the whole-node `rules`, reading each
/// host's presence through `observer` and counting each host's silence from no earlier than
/// `floor` (the steps of the module docs), and what it changed. Each start failure and loss is
/// told to `metrics` as its commit lands.
///
/// # Errors
/// The first [`JobStoreError`] of a read or a commit; what was committed before it stays, and
/// the next pass reads the tables again.
pub(crate) fn run(
    jobs: &ServerJobs,
    (limits, rules): (JobLimits, &WholeNodeConfig),
    (observer, metrics): (&dyn Observe, &dyn MetricsSink),
    (now, floor): (StoreTime, StoreTime),
) -> Result<Passed, JobStoreError> {
    let unprepared = job_whole::expire_prepares(jobs, rules, now, metrics)?;
    let expired = job_expiry::expire(jobs, limits, now, metrics)?;
    let deleted = jobs.tick()?;
    let job_loss::AbsentPass { lost, braked } = job_loss::lose_absent(jobs, observer, metrics)?;
    let silent = job_loss::lose_silent(jobs, floor, now, metrics)?;
    Ok(Passed {
        unprepared,
        expired,
        deleted,
        lost,
        silent,
        braked,
    })
}

/// Where a server counts a host's silence from (the third step of the module docs): the store's
/// time when its job pass first read the store's clock after the server booted or after a pass
/// that failed; unset until then.
#[derive(Debug, Default)]
pub(crate) struct SilenceFloor(Mutex<Option<StoreTime>>);

impl SilenceFloor {
    /// The floor, set to `now` when it is unset.
    fn at(&self, now: StoreTime) -> StoreTime {
        let mut floor = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        *floor.get_or_insert(now)
    }

    /// Unsets the floor, after a pass that failed: the next pass counts from its own reading.
    fn reset(&self) {
        *self.0.lock().unwrap_or_else(PoisonError::into_inner) = None;
    }
}

/// What the server's provider reads of a host, from the host's `node/` row, the same on every
/// server over the store (design `multi-instance.md`, G6): absent when the host has no row,
/// which only a removal leaves of a host that holds work (the scaler's, once the cloud
/// confirmed its machine gone: [`crate::scaler`]); present while it has one, heard lately or
/// not, so silence is never absence (design section 6.3, question 25); unknown when the row
/// could not be read.
struct Rows;

impl Observe for Rows {
    fn observe(&self, host: &HostId, row: &RowRead) -> Result<Seen, String> {
        let seen = match row {
            Ok(None) => Seen::Absent,
            Ok(Some(_)) => Seen::Present,
            Err(error) => {
                warn!(%host, %error, "a host whose row cannot be read is not read absent");
                Seen::Unknown
            }
        };
        Ok(seen)
    }
}

/// `millis` since the Unix epoch as a reading of the store's clock, which counts from there:
/// for the tests whose server and store read one manual clock. The server itself never turns
/// its own clock into the store's.
#[cfg(test)]
pub(crate) fn store_time(millis: u64) -> StoreTime {
    StoreTime::from_duration(Duration::from_millis(millis))
}

impl Agents {
    /// The job pass of this tick ([`run`]) when the server holds the job tables and claims the
    /// period, at the store's clock (read once, after the duty is claimed), under the pool's
    /// limits, with each host read from its row ([`Rows`]) and each host's silence counted from
    /// no earlier than the server's [`SilenceFloor`]. A claim, a clock reading or a pass that
    /// fails unsets the floor. A failed pass is logged; the next
    /// tick passes again. A store that cannot read
    /// its clock fails the claim or the pass before any write: no job is ended or deleted by a
    /// time the store did not give. The pass's duration, the start failures and losses it
    /// made, and a failure of it, are counted on the agent side's meter ([`Agents::meter`]).
    ///
    /// What the pass says of the store, for [`crate::store_health`]: how long it ran on the
    /// server's clock, or the kind of the store's failure; `None` when the pass failed for a
    /// reason that is not the store's. Without the job tables, nothing, and `None`.
    pub(crate) fn job_pass(&self) -> Option<Pass> {
        let Some(jobs) = &self.jobs else {
            return None;
        };
        let began = self.clock.now();
        let meter = self.meter();
        let sink = meter.sink();
        // One server runs the pass in each period: the one whose advance of the duty's row
        // commits. The others leave it, having learnt that the store answers. Every server reads
        // a host's absence from the same rows, so the one that claims the period settles every
        // removed host, whichever server served it.
        let period = self.duty_period();
        match js_state::named(DUTY_CLAIM, || jobs.claim_duty(JOB_PASS, period)) {
            Ok(true) => {}
            Ok(false) => return None,
            Err(error) => {
                self.silence_floor.reset();
                sink.store_write_failed();
                warn!(%error, "the job pass could not be claimed; the next tick tries again");
                return FailureKind::of(&error).map(Pass::Failed);
            }
        }
        let now = match jobs.now() {
            Ok(now) => now,
            Err(error) => {
                self.silence_floor.reset();
                sink.store_write_failed();
                warn!(%error, "the store's clock could not be read; the job pass decides nothing until the next tick");
                return FailureKind::of(&error).map(Pass::Failed);
            }
        };
        let rules = self.whole_rules();
        let limits = (self.job_limits, &rules);
        let times = (now, self.silence_floor.at(now));
        let pass = || run(jobs, limits, (&Rows, sink), times);
        let (passed, took) = meter.timed(|| js_state::named(names::JOB_PASS, pass));
        sink.job_pass_took(took);
        let ran = Duration::from_millis(self.clock.now().millis().saturating_sub(began.millis()));
        let seen = match passed {
            Ok(passed) => {
                if !passed.is_empty() {
                    info!(
                        unprepared = passed.unprepared.len(),
                        expired = passed.expired.len(),
                        deleted = passed.deleted.len(),
                        lost = passed.lost.len(),
                        silent = passed.silent.len(),
                        braked = passed.braked.len(),
                        "the job pass ended or deleted jobs"
                    );
                }
                self.forget_silent_rows(jobs);
                self.trim_history(now);
                Some(Pass::Ran(ran))
            }
            Err(error) => {
                self.silence_floor.reset();
                sink.store_write_failed();
                warn!(%error, "the job pass failed; the next tick passes again");
                FailureKind::of(&error).map(Pass::Failed)
            }
        };
        self.trim_feed();
        seen
    }

    /// Forgets the `node/` rows of the hosts silent for longer than the registry's
    /// [`js_registry::Registry::forget_after`] that hold nothing ([`js_jobs::JobStore::forget_silent_nodes`]),
    /// so a pool's cap counts only rows not forgotten. The hosts forgotten are logged; a store
    /// that fails is logged, and the next period forgets them.
    fn forget_silent_rows(&self, jobs: &ServerJobs) {
        let forget = || jobs.forget_silent_nodes(self.registry.forget_after());
        match js_state::named(FORGET_SILENT, forget) {
            Ok(forgotten) => {
                if !forgotten.is_empty() {
                    let hosts: Vec<&str> = forgotten.iter().map(HostId::as_str).collect();
                    info!(hosts = ?hosts, "the rows of silent hosts were forgotten");
                }
            }
            Err(error) => {
                warn!(%error, "silent hosts' rows could not be forgotten; the next period tries again")
            }
        }
    }

    /// Deletes the usage history rows of the job store's database that ended more than
    /// `--history-retention-days` before `now`, the pass's reading of the store's clock, a few
    /// pages at a time ([`crate::job_store::HistoryTrim`]), in the period this server's pass
    /// claimed, and logs how many went. A store that fails is logged; the next pass deletes
    /// them.
    fn trim_history(&self, now: StoreTime) {
        if let Some(history) = &self.job_history {
            js_state::named(HISTORY_TRIM, || history.trim(now));
        }
    }

    /// Trims the job store's change feed to the newest `--job-feed-retention` changes, and
    /// logs how many rows went, when this server claims the duty for the period that begins
    /// now by the store's clock. A store that fails is logged; the next tick trims again.
    fn trim_feed(&self) {
        let (Some(feed), Some(jobs)) = (&self.job_feed, &self.jobs) else {
            return;
        };
        let period = self.duty_period();
        match js_state::named(DUTY_CLAIM, || jobs.claim_duty(FEED_TRIM, period)) {
            Ok(true) => {}
            Ok(false) => return,
            Err(error) => {
                warn!(%error, "the job store's change feed trim could not be claimed");
                return;
            }
        }
        match js_state::named(names::FEED_TRIM, || feed.pass()) {
            Ok(0) => {}
            Ok(trimmed) => info!(trimmed, "the job store's change feed was trimmed"),
            Err(error) => warn!(%error, "trimming the job store's change feed failed"),
        }
    }
}

#[cfg(test)]
#[path = "job_pass_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "job_pass_clock_tests.rs"]
mod clock_tests;

#[cfg(test)]
#[path = "job_pass_forget_tests.rs"]
mod forget_tests;

#[cfg(test)]
#[path = "job_pass_growth_tests.rs"]
mod growth_tests;

#[cfg(test)]
#[path = "job_pass_silence_tests.rs"]
mod silence_tests;

#[cfg(test)]
#[path = "job_pass_brake_tests.rs"]
mod brake_tests;
