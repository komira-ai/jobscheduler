//! The attempts of a job (`docs/design/job-retry-and-completion-callback.md`, sections 3.2,
//! 3.5, 3.7 and 3.8): how one ended ([`AttemptRecord`], what [`JobStore::retry_txn`] is told),
//! the attempts that ended as a job's record keeps them ([`Attempt`], in its
//! [`AttemptTrail`]), and where and when one that ran was held ([`AttemptRow`], what
//! [`JobStore::attempt_row`] reads).
//!
//! An attempt is one placement of the job, from that placement until the outcome that ends or
//! retries the job; the requeues before a run (a failed whole-host prepare, a start a host
//! refused as held, for capacity or while it fetches the bundle) stay inside the attempt they
//! happen in. A job's record names its current attempt ([`AttemptTrail::number`]), from 1:
//! the placement after a retry counts the next one, and while the job waits for it the number
//! still names the attempt that ended. Its number, host and times are on the job's record
//! while it is the current attempt; when it ends, in the commit that retries or ends the job,
//! they go into the job's history ([`AttemptTrail::history`], the newest
//! [`MAX_ATTEMPT_HISTORY`], the rest counted in [`AttemptTrail::dropped`]) and into a row of
//! the attempt's own, `attempt/<job id>/<n>`, which keeps its host and times however many
//! attempts follow. An attempt that ends while its job holds no host (a job cancelled, or out
//! of queue time, while it waits) ran nowhere: nothing is appended and no row is written.
//!
//! [`JobStore::retry_txn`]: crate::JobStore::retry_txn
//! [`JobStore::attempt_row`]: crate::JobStore::attempt_row

use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_state::StoreTime;
use js_types::{HostId, JobEventKind, MemorySeries, QueueCode, QueueNote, RetryPolicy};

use crate::codec::Carried;
use crate::record::{Exclusion, JobRecord, JobSpec, JobState, StartFailure};
use crate::result::{JobEnd, Output, ResultReason};

/// The most ended attempts a job's record keeps: appending past it drops the oldest, which
/// [`AttemptTrail::dropped`] counts. Each attempt keeps its row ([`AttemptRow`]) whatever the
/// bound drops.
pub const MAX_ATTEMPT_HISTORY: usize = 256;

/// How long [`crate::JobStore::retry_txn`] keeps the job off the host of the attempt it
/// retries, from the retry: a retry follows a fault of the host, so the next attempt tries
/// another host first, and a pool with one capable host can still retry once the bar lapses.
pub const RETRY_HOST_BAR: Duration = Duration::from_secs(15 * 60);

/// How many times the server requeues a job the farm lost, for a job whose submitter set no
/// retry policy (`docs/design/queue-place.md`, section 4): Slurm's requeue of a batch job on a
/// node failure, bounded as its `MaxBatchRequeue` bounds it. A lost host and a start failure of
/// the host's cause requeue the same job, at once, until it has run `1 + FARM_REQUEUES`
/// attempts; the next such end ends it. A job with a policy is requeued as its policy says.
pub const FARM_REQUEUES: u32 = 3;

impl JobSpec {
    /// The policy a farm fault of the job is requeued under: its own retry policy when its
    /// submitter set one, else [`FARM_REQUEUES`] requeues with no wait. A start failure of the
    /// host's cause and a lost host retry under either; a job's own failure under neither.
    #[must_use]
    pub fn requeue_policy(&self) -> RetryPolicy {
        self.retry.unwrap_or(RetryPolicy {
            max_attempts: 1 + FARM_REQUEUES,
            initial_backoff: Some(Duration::ZERO),
            max_backoff: Some(Duration::ZERO),
        })
    }
}

/// `bars` with `host` kept off the job until `until`, the bar of a retry: a bar the host already
/// has that keeps it off at least as long (for life, or until `until` or later) stays, and any
/// other (a back-off, or an earlier end) gives way to it.
pub(crate) fn retry_barred(
    mut bars: BTreeMap<HostId, Exclusion>,
    host: &HostId,
    until: StoreTime,
) -> BTreeMap<HostId, Exclusion> {
    let longer = match bars.get(host) {
        Some(Exclusion::ForLife) => true,
        Some(Exclusion::Until(end)) => *end >= until,
        Some(Exclusion::Backoff(_)) | None => false,
    };
    if !longer {
        bars.insert(host.clone(), Exclusion::Until(until));
    }
    bars
}

/// The note a retry records on the job whose attempt `number`, held by `host`, ended as `end`
/// and whose next attempt may be placed `wait` from the retry: the job waits for its retry
/// ([`QueueCode::WaitingForRetry`]), with a [`JobEventKind::RetryScheduled`] event naming the
/// host, and a detail that says how the attempt ended and the wait in whole seconds, rounded
/// up. A retry is no placement attempt.
pub(crate) fn retry_note(
    host: &HostId,
    end: &AttemptRecord,
    number: u32,
    wait: Duration,
) -> QueueNote {
    let how = match end.outcome {
        _ if end.reason == Some(ResultReason::HostMemory) => {
            "the kernel ended it for its host's memory"
        }
        AttemptOutcome::HostLost => "its host was lost",
        AttemptOutcome::StartFailed => "it failed to start",
        AttemptOutcome::Succeeded | AttemptOutcome::Failed | AttemptOutcome::Cancelled => {
            "it ended"
        }
    };
    let seconds = wait.as_secs() + u64::from(wait.subsec_nanos() > 0);
    let next = number.saturating_add(1);
    QueueNote {
        code: QueueCode::WaitingForRetry,
        detail: format!(
            "attempt {number} on host {host} ended: {how}; attempt {next} may be placed in {seconds} s"
        ),
        event: Some(JobEventKind::RetryScheduled),
        host: Some(host.clone()),
        attempt: false,
    }
}

/// The note a retry for memory ([`crate::JobStore::retry_for_memory`]) records on the job whose
/// attempt `number`, held by `host` and booked `booked` bytes, the kernel killed at its own memory
/// limit, and whose next attempt books at least `at_least` bytes: the job waits for its retry
/// ([`QueueCode::WaitingForRetry`]), with a [`JobEventKind::RetryScheduled`] event naming the
/// host, and a detail that says how the attempt ended, what it booked and what the next books,
/// each in MiB, rounded up. The next attempt may be placed at once.
pub(crate) fn memory_retry_note(
    host: &HostId,
    number: u32,
    booked: u64,
    at_least: u64,
) -> QueueNote {
    let mib = |bytes: u64| bytes.div_ceil(1 << 20);
    let next = number.saturating_add(1);
    QueueNote {
        code: QueueCode::WaitingForRetry,
        detail: format!(
            "attempt {number} on host {host} ended: the kernel killed it at its own memory limit, \
             booked {} MiB; attempt {next} books at least {} MiB and may be placed now",
            mib(booked),
            mib(at_least)
        ),
        event: Some(JobEventKind::RetryScheduled),
        host: Some(host.clone()),
        attempt: false,
    }
}

/// The note a retry for its host's memory with more memory
/// ([`crate::JobStore::retry_for_host_memory`]) records on the job whose attempt `number`, held by
/// `host` and booked `booked` bytes, the kernel ended for its host's memory, and whose next
/// attempt books at least `at_least` bytes: the job waits for its retry
/// ([`QueueCode::WaitingForRetry`]), with a [`JobEventKind::RetryScheduled`] event naming the
/// host, and a detail that says how the attempt ended, what it booked and what the next books,
/// each in MiB, rounded up. The next attempt may be placed at once, on another host.
pub(crate) fn host_memory_retry_note(
    host: &HostId,
    number: u32,
    booked: u64,
    at_least: u64,
) -> QueueNote {
    let mib = |bytes: u64| bytes.div_ceil(1 << 20);
    let next = number.saturating_add(1);
    QueueNote {
        code: QueueCode::WaitingForRetry,
        detail: format!(
            "attempt {number} on host {host} ended: the kernel ended it for its host's memory, \
             booked {} MiB; attempt {next} books at least {} MiB and may be placed now",
            mib(booked),
            mib(at_least)
        ),
        event: Some(JobEventKind::RetryScheduled),
        host: Some(host.clone()),
        attempt: false,
    }
}

/// How one attempt ended, as the job API's `AttemptOutcome` tells it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum AttemptOutcome {
    /// The job exited with code 0.
    Succeeded,
    /// The job ran and failed: the reason says how.
    Failed,
    /// The attempt's host was lost.
    HostLost,
    /// The attempt did not get to run: the start failure says why.
    StartFailed,
    /// The client cancelled the job.
    Cancelled,
}

/// How one attempt of a job ended: what the end adds to the attempt the job's record holds.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttemptRecord {
    /// How the attempt ended.
    pub outcome: AttemptOutcome,
    /// The attempt's exit code, when its process exited by itself.
    pub exit_code: Option<i32>,
    /// How the attempt ended, as its result says; `None` for an attempt without a result.
    pub reason: Option<ResultReason>,
    /// Why the attempt failed to start, when it did.
    pub start_failure: Option<StartFailure>,
    /// The agent's own code or text for a start failure, when it gave one.
    pub start_failure_detail: Option<String>,
    /// What the attempt used up to its end, when its host reported it: kept on an attempt that
    /// was retried (a job the kernel ended for its host's memory, which job sizing then
    /// teaches its class, `docs/design/memory-over-time.md`, build step 1b). `None` on the
    /// attempt that ended the job, whose result keeps what it used, and on one that ended
    /// without a report.
    pub usage: Option<AttemptUsage>,
}

/// What one attempt used up to its end, as its host reported it: the memory a class is taught
/// from, as a job's result keeps it.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct AttemptUsage {
    /// The most memory its group held (`memory.peak`), in bytes, when the host reported a
    /// usage.
    pub peak_memory_bytes: Option<u64>,
    /// The most swap its group held at once (`memory.swap.peak`), in bytes, when the host
    /// reported it.
    pub peak_swap_bytes: Option<u64>,
    /// Its non-file memory second by second up to its end, when the host reported a
    /// well-formed series.
    pub memory_series: Option<MemorySeries>,
}

impl AttemptUsage {
    /// What `output` reports of the memory its job used; `None` when it reports none of it.
    #[must_use]
    pub fn of(output: &Output) -> Option<AttemptUsage> {
        let usage = AttemptUsage {
            peak_memory_bytes: output.usage.map(|usage| usage.peak_memory_bytes),
            peak_swap_bytes: output.usage.and_then(|usage| usage.peak_swap_bytes),
            memory_series: output.memory_series.clone(),
        };
        (usage != AttemptUsage::default()).then_some(usage)
    }
}

impl AttemptRecord {
    /// How the attempt that `end` ends the job with ended: its outcome by the state `end`
    /// gives the job, its exit code and reason as its result has them, its start failure, the
    /// agent's code of a refused start and what the host reported it used
    /// ([`AttemptUsage::of`]). What [`crate::JobStore::retry_txn`] is told of an attempt that
    /// retries; an end of the job records it without the usage, which its result keeps.
    #[must_use]
    pub fn of_end(end: &JobEnd) -> AttemptRecord {
        let (exit_code, reason) = match end {
            JobEnd::Exited { exit_code, .. } => (Some(*exit_code), Some(ResultReason::Exit)),
            JobEnd::WallLimit { exit_code, .. } => (*exit_code, Some(ResultReason::WallLimit)),
            JobEnd::Memory { exit_code, .. } => (*exit_code, Some(ResultReason::Memory)),
            JobEnd::HostMemory { exit_code, .. } => (*exit_code, Some(ResultReason::HostMemory)),
            JobEnd::Cancelled { exit_code, .. } => (*exit_code, Some(ResultReason::Cancelled)),
            JobEnd::InputFailed { exit_code, .. } => (*exit_code, Some(ResultReason::InputFailed)),
            JobEnd::Lost
            | JobEnd::HostSilent
            | JobEnd::FailedToStart(_)
            | JobEnd::Refused { .. } => (None, None),
        };
        let (outcome, start_failure) = match end.state() {
            JobState::Succeeded => (AttemptOutcome::Succeeded, None),
            JobState::Cancelled => (AttemptOutcome::Cancelled, None),
            JobState::Lost => (AttemptOutcome::HostLost, None),
            JobState::FailedToStart(failure) => (AttemptOutcome::StartFailed, Some(failure)),
            _ => (AttemptOutcome::Failed, None),
        };
        let start_failure_detail = match end {
            JobEnd::Refused { detail, .. } => Some(detail.clone()),
            _ => None,
        };
        AttemptRecord {
            outcome,
            exit_code,
            reason,
            start_failure,
            start_failure_detail,
            usage: end.output().and_then(AttemptUsage::of),
        }
    }

    /// Whether the end was the host's own report (an exit, a stop, a refusal, an input it
    /// could not read), so its host needs no stop: the attempt's other ends (a start that
    /// timed out, a host lost) are the server's, and a stop is queued where the start may
    /// have reached the host, as for a job's end the server decided.
    pub(crate) fn told_by_host(&self) -> bool {
        let refused = matches!(
            self.start_failure,
            Some(StartFailure::AgentRefused | StartFailure::InputUnavailable)
        );
        matches!(
            self.outcome,
            AttemptOutcome::Succeeded | AttemptOutcome::Failed
        ) | refused
    }
}

/// One attempt of a job that ended, as the job's record keeps it in its history: what the job
/// API's `Attempt` shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Attempt {
    /// The attempt's number, from 1.
    pub number: u32,
    /// The host the attempt was placed on.
    pub host: HostId,
    /// When the attempt became placeable: the job's submit for the first, the end of the
    /// backoff before it for a later one.
    pub queued_at: StoreTime,
    /// When the attempt was last placed (a requeue before its run places it again).
    pub placed_at: StoreTime,
    /// When the attempt began running; `None` for one that never ran.
    pub started_at: Option<StoreTime>,
    /// When the attempt ended.
    pub ended_at: StoreTime,
    /// How it ended.
    pub end: AttemptRecord,
    /// Whether another attempt was queued after it: true for an attempt
    /// [`crate::JobStore::retry_txn`] ended, even when the job then ended (a cancel, its queue
    /// wait) before that attempt was placed.
    pub retried: bool,
    /// Fields a later build wrote, kept for the next write of the job's row.
    pub(crate) carried: Carried,
}

/// A job's attempts: the number of its current attempt, the attempts that ended (the newest
/// [`MAX_ATTEMPT_HISTORY`], and how many older ones were dropped), when its next attempt may
/// be placed, and every host that held one of them. The default is a job's first attempt
/// with nothing ended, which is also what a row written before these fields reads as.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttemptTrail {
    number: u32,
    history: Vec<Attempt>,
    dropped: u32,
    retry_not_before: Option<StoreTime>,
    hosts: BTreeSet<HostId>,
}

impl Default for AttemptTrail {
    /// The first attempt, nothing ended.
    fn default() -> AttemptTrail {
        AttemptTrail {
            number: 1,
            history: Vec::new(),
            dropped: 0,
            retry_not_before: None,
            hosts: BTreeSet::new(),
        }
    }
}

impl AttemptTrail {
    /// The trail a row holds, its history bound applied.
    pub(crate) fn from_parts(
        number: u32,
        history: Vec<Attempt>,
        dropped: u32,
        retry_not_before: Option<StoreTime>,
        hosts: BTreeSet<HostId>,
    ) -> AttemptTrail {
        let mut trail = AttemptTrail {
            number,
            history,
            dropped,
            retry_not_before,
            hosts,
        };
        trail.bound();
        trail
    }

    /// The current attempt, from 1: the one placed, or about to be, or the last that ended
    /// while the job waits for the next.
    #[must_use]
    pub fn number(&self) -> u32 {
        self.number
    }

    /// The attempts that ended, oldest first: at most the newest [`MAX_ATTEMPT_HISTORY`].
    #[must_use]
    pub fn history(&self) -> &[Attempt] {
        &self.history
    }

    /// How many older attempts were dropped from [`AttemptTrail::history`] to keep its bound.
    #[must_use]
    pub fn dropped(&self) -> u32 {
        self.dropped
    }

    /// When the job's latest retry made its next attempt placeable, on the store's clock:
    /// set by [`crate::JobStore::retry_txn`] and kept until the job's next retry; `None` for a
    /// job never retried.
    #[must_use]
    pub fn retry_not_before(&self) -> Option<StoreTime> {
        self.retry_not_before
    }

    /// Every host that held one of the job's ended attempts, however many the history bound
    /// dropped: a host among them takes a later attempt only if its agent can tell two
    /// placements of one job apart.
    #[must_use]
    pub fn hosts(&self) -> &BTreeSet<HostId> {
        &self.hosts
    }

    /// How many of the attempts the history keeps the kernel ended for their host's memory
    /// ([`ResultReason::HostMemory`]): those run again outside the job's retry policy, which
    /// its policy does not count ([`AttemptTrail::policy_number`]). The history keeps the
    /// newest [`MAX_ATTEMPT_HISTORY`] attempts, so the count is of those.
    #[must_use]
    pub fn host_memory(&self) -> u32 {
        let ended = self.history.iter();
        let counted = ended.filter(|attempt| attempt.end.reason == Some(ResultReason::HostMemory));
        u32::try_from(counted.count()).unwrap_or(u32::MAX)
    }

    /// The number the job's retry policy counts its current attempt as: [`AttemptTrail::number`]
    /// less the attempts the service ran again outside the policy (each kept attempt that a kill
    /// at its own memory limit, [`crate::memory_retry()`], or a kill for its host's memory,
    /// [`AttemptTrail::host_memory`], ended and a retry followed), and at least 1. The policy's
    /// decision and its backoff are given this number, so those retries leave the policy its
    /// whole `max_attempts`. Only the kept history is counted: once a job has had more than
    /// [`MAX_ATTEMPT_HISTORY`] attempts (only one its hosts ended for their memory that often
    /// can), those the bound dropped are counted as the policy's own, which can only end a later
    /// retry of the policy sooner; a host-memory retry needs no attempt of the policy.
    #[must_use]
    pub fn policy_number(&self) -> u32 {
        let outside = |reason: Option<ResultReason>| {
            matches!(
                reason,
                Some(ResultReason::Memory | ResultReason::HostMemory)
            )
        };
        let retried = self
            .history
            .iter()
            .filter(|attempt| attempt.retried & outside(attempt.end.reason))
            .count();
        let retried = u32::try_from(retried).unwrap_or(u32::MAX);
        self.number.saturating_sub(retried).max(1)
    }

    /// How many attempts ended: those kept and those dropped.
    pub(crate) fn ended(&self) -> u64 {
        u64::from(self.dropped) + self.history.len() as u64
    }

    /// The trail of a placement: the next attempt counted when the current one has ended
    /// (the job waits after a retry), and nothing changed for a placement within the current
    /// attempt (the first, or one after a requeue before its run).
    pub(crate) fn placed(mut self) -> AttemptTrail {
        if self.ended() == u64::from(self.number) {
            self.number = self.number.saturating_add(1);
        }
        self
    }

    /// The trail of `job` with its current attempt ended at `ended_at` as `end` says and
    /// appended to the history, its host added to the hosts, with `retried` saying whether
    /// another attempt follows; the trail as it is when the job holds no host, whose attempt
    /// ran nowhere.
    pub(crate) fn closed(
        job: &JobRecord,
        end: AttemptRecord,
        ended_at: StoreTime,
        retried: bool,
    ) -> AttemptTrail {
        let mut trail = job.attempt.clone();
        if let (Some(host), Some(placed_at)) = (&job.host, job.placed_at) {
            trail.hosts.insert(host.clone());
            trail.history.push(Attempt {
                number: trail.number,
                host: host.clone(),
                queued_at: trail.retry_not_before.unwrap_or(job.submitted_at),
                placed_at,
                started_at: job.started_at,
                ended_at,
                end,
                retried,
                carried: Carried::default(),
            });
            trail.bound();
        }
        trail
    }

    /// This trail waiting for its next attempt, placeable from `not_before`.
    pub(crate) fn waiting(self, not_before: StoreTime) -> AttemptTrail {
        AttemptTrail {
            retry_not_before: Some(not_before),
            ..self
        }
    }

    /// Drops the oldest attempts past [`MAX_ATTEMPT_HISTORY`], counting them (saturating).
    fn bound(&mut self) {
        let over = self.history.len().saturating_sub(MAX_ATTEMPT_HISTORY);
        self.history.drain(..over);
        let over = u32::try_from(over).unwrap_or(u32::MAX);
        self.dropped = self.dropped.saturating_add(over);
    }
}

/// Where and when one attempt of a job that ran was held: what a read of an earlier attempt's
/// logs needs of it once the job's history no longer lists it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AttemptRow {
    /// The host the attempt was placed on.
    pub host: HostId,
    /// When the attempt was placed, on the store's clock.
    pub placed_at: StoreTime,
    /// When the attempt ended, on the store's clock.
    pub ended_at: StoreTime,
}

#[cfg(test)]
#[path = "attempt_tests.rs"]
mod tests;
