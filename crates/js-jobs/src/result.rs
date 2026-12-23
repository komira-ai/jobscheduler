//! A job's result, how long an ended job is kept, and which jobs are past that (design
//! sections 3.2, 6.7 and 8, rows 3, 30 and 36).
//!
//! An ended job's record keeps its [`JobResult`] (exit code, reason, log tails, timing,
//! resource usage, the lengths of its live-log streams and its CPU series when the agent
//! reported them) and
//! its retention end, both written by [`crate::JobStore::end_job`] in
//! the transaction that ends the job. The retention end is a stored instant: the store's
//! clock at the end plus the [`Retention`] window the store was opened with, so a window
//! changed later applies to the jobs that end afterwards and not to those already ended.
//! [`sweep`] says which jobs are past their retention end at a given time; it reads no clock.
//! At boot every stored retention end is raised to at least the boot plus [`BOOT_GRACE`]
//! ([`crate::JobStore::raise_deadlines_at_boot`]), so an outage longer than the window
//! deletes no result before a client could read it.
//!
//! Only job rows are swept. Allocation rows are history: they are kept as long as the
//! placement estimates need them (design question 14), are not part of the job retention,
//! and nothing here reads, writes or deletes them.

use std::num::NonZeroUsize;
use std::time::Duration;

use js_agent_wire::limits::MAX_LOG_STREAM_LEN;
use js_state::StoreTime;
use js_types::{CpuSeries, MemorySeries};

use crate::attempt::{AttemptRecord, AttemptTrail};
use crate::ids::JobId;
use crate::record::{JobRecord, JobState, StartFailure};

/// How far past the boot every stored retention end is raised (design section 6.7, step 7).
/// It is a constant, not a setting.
pub const BOOT_GRACE: Duration = Duration::from_secs(120);

/// The most job rows one pass of [`crate::JobStore::tick`] reads, and so the most it deletes,
/// in one transaction.
pub const SWEEP_BATCH: NonZeroUsize = NonZeroUsize::MIN.saturating_add(499);

/// Why a job ended lost, when the server recorded a cause ([`JobRecord::lost_cause`]). A job
/// lost another way (its host read absent, or not listing the job after a hello) records none.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LostCause {
    /// Its host was silent for longer than the server's `silence_limit`
    /// ([`JobEnd::HostSilent`]): the job was not seen to end, and the container may still run
    /// on the host until the host is heard again and told to stop it.
    HostSilent,
}

/// Why a job that has a result ended (design section 3.2).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResultReason {
    /// Its process exited by itself.
    Exit,
    /// It was stopped at its wall limit.
    WallLimit,
    /// It was stopped for memory.
    Memory,
    /// The client cancelled it.
    Cancelled,
    /// A host path or host port it named failed while it ran, and it did not succeed: the
    /// failure is the host's ([`JobResult::input_failure`] names it).
    InputFailed,
    /// The kernel ended it because its host ran short of memory, not for its own limit
    /// ([`JobEnd::HostMemory`]): the fault is the host's (`docs/design/memory-over-time.md`,
    /// build step 1). It is the reason of an attempt the job service ran again on another
    /// host; of a job only when a cancel was asked for before the kill, since a cancel wins over
    /// the retry ([`crate::host_memory_retry()`]).
    /// Job sizing takes what it held until then as a lower bound of what its class needs.
    HostMemory,
}

/// When a job was recorded, placed, started and ended, by the store's clock.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct JobTiming {
    /// When it was recorded as queued.
    pub queued_at: StoreTime,
    /// When it was last placed; `None` when it never was.
    pub placed_at: Option<StoreTime>,
    /// When it began running; `None` when it never did.
    pub started_at: Option<StoreTime>,
    /// When it ended.
    pub ended_at: StoreTime,
}

/// The CPU throttle counters of a job's control group: `nr_periods` and `nr_throttled` of its
/// `cpu.stat` when it ended.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CpuThrottle {
    /// The scheduling periods the group lived through; 0 means the group had no `cpu.max`.
    pub periods: u64,
    /// The periods among them in which the group was throttled.
    pub throttled_periods: u64,
}

/// The most CPU a job's control group used over any window of its run, as the agent measured
/// it from its one-second samples of `cpu.stat`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CpuPeak {
    /// The peak, in millicores (1000 is one CPU busy for the whole window).
    pub millicores: u64,
    /// The window it was measured over, in microseconds; a run shorter than the agent's
    /// window reports its whole-run mean with its wall time as the window.
    pub window_usec: u64,
}

/// What a job used, as the agent reported it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ResourceUsage {
    /// The CPU time it used.
    pub cpu_time: Duration,
    /// The most memory it held at once, in bytes.
    pub peak_memory_bytes: u64,
    /// The CPU throttle counters of its control group when it ended. `None` when the agent
    /// did not report them (an agent from before the field, or an unreadable counter).
    pub cpu_throttle: Option<CpuThrottle>,
    /// The time some task of its group waited for a CPU (the `some` total of `cpu.pressure`).
    /// `None` when the agent did not report it.
    pub cpu_pressure_some: Option<Duration>,
    /// The most CPU its group used over a window of its run. `None` when the agent did not
    /// report it.
    pub cpu_peak: Option<CpuPeak>,
    /// The most swap its group held at once, in bytes (`memory.swap.peak`), which
    /// `peak_memory_bytes`, counting memory alone, leaves out of a run that a host short of
    /// memory pushed into swap. `None` when the agent did not report it (an agent from before
    /// the field, or a kernel that does not count a group's swap).
    pub peak_swap_bytes: Option<u64>,
    /// The most open files its processes held together at one sample (a Mac's native job),
    /// which its class's open-file charge is learned from. `None` when the agent did not report
    /// it (an agent from before the field, or a host that does not count them).
    pub peak_open_files: Option<u64>,
}

/// The length of each output stream of a job and the bytes of each that the host's capture
/// could not keep, as the agent reported them in the job's result (`docs/design/live-logs.md`,
/// section 2). They are kept with the result so that a reader of the job's live logs knows
/// where each stream ends; the log bytes themselves are never stored here.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LogLengths {
    /// Every byte the job printed to standard output.
    pub stdout_bytes: u64,
    /// Every byte the job printed to standard error.
    pub stderr_bytes: u64,
    /// The bytes of standard output the capture could not keep, so never uploaded.
    pub stdout_dropped: u64,
    /// The bytes of standard error the capture could not keep.
    pub stderr_dropped: u64,
}

/// What a client reads of a job that ended with a result (design section 5.3, "Get, list,
/// result, logs"). A job that was lost or failed to start has none.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobResult {
    /// The exit code, when the process gave one.
    pub exit_code: Option<i32>,
    /// Why it ended.
    pub reason: ResultReason,
    /// The end of what it wrote to standard output: at most
    /// [`MAX_LOG_STREAM_LEN`] bytes of UTF-8.
    pub stdout_tail: String,
    /// The end of what it wrote to standard error, as `stdout_tail`.
    pub stderr_tail: String,
    /// Whether it wrote more than the two tails hold.
    pub truncated: bool,
    /// When it was queued, placed, started and ended.
    pub timing: JobTiming,
    /// What it used; `None` when the agent reported nothing.
    pub usage: Option<ResourceUsage>,
    /// The lengths of its output streams; `None` when the agent reported none (a runtime that
    /// does not upload live logs, or a build from before them).
    pub logs: Option<LogLengths>,
    /// Its CPU second by second over its run, when the agent reported it; kept as reported
    /// beside `usage` and never part of it.
    pub cpu_series: Option<CpuSeries>,
    /// Its non-file memory second by second over its run, with its pages in swap when the
    /// series [counts them](MemorySeries::counts_swap), when the agent reported it; kept as
    /// reported beside `usage` and never part of it. Job sizing books a class from its peak.
    pub memory_series: Option<MemorySeries>,
    /// With [`ResultReason::InputFailed`], the agent's code of the input that failed
    /// (`input-unreadable`, `host-port-lost`); `None` otherwise.
    pub input_failure: Option<String>,
}

/// What the host reported of a job that stopped: the tails of its output, its usage and the
/// lengths of its streams.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Output {
    /// The end of its standard output. A tail longer than [`MAX_LOG_STREAM_LEN`] bytes is
    /// cut to its last bytes on a character boundary when stored.
    pub stdout: String,
    /// The end of its standard error, as `stdout`.
    pub stderr: String,
    /// Whether the host already cut either tail.
    pub truncated: bool,
    /// What it used, when the agent reported it.
    pub usage: Option<ResourceUsage>,
    /// The lengths of its output streams, when the agent reported them.
    pub logs: Option<LogLengths>,
    /// Its CPU over its run, when the agent reported a well-formed series.
    pub cpu_series: Option<CpuSeries>,
    /// Its non-file memory over its run, when the agent reported a well-formed series.
    pub memory_series: Option<MemorySeries>,
}

impl Output {
    /// The most memory the job held, in bytes, by either measure its host reported
    /// ([`most_memory`]); `None` when the host reported neither.
    #[must_use]
    pub fn most_memory_bytes(&self) -> Option<u64> {
        most_memory(self.usage, self.memory_series.as_ref())
    }
}

impl JobResult {
    /// The most memory the job held, in bytes, by either measure its host reported
    /// ([`most_memory`]); `None` when the host reported neither.
    #[must_use]
    pub fn most_memory_bytes(&self) -> Option<u64> {
        most_memory(self.usage, self.memory_series.as_ref())
    }
}

/// The larger of the group's `memory.peak` in `usage` (page cache included, as a memory limit
/// counts it) and the peak of the non-file memory `series` (with its pages in swap when it
/// counts them), each when reported.
fn most_memory(usage: Option<ResourceUsage>, series: Option<&MemorySeries>) -> Option<u64> {
    let group = usage.map(|usage| usage.peak_memory_bytes);
    group.max(series.and_then(MemorySeries::peak_bytes))
}

/// How a job ended: what [`crate::JobStore::end_job`] records.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JobEnd {
    /// Its process exited by itself: succeeded with code 0, failed with any other.
    Exited {
        /// The exit code.
        exit_code: i32,
        /// What the host reported.
        output: Output,
    },
    /// It was stopped at its wall limit: failed.
    WallLimit {
        /// The exit code, when the stopped process gave one.
        exit_code: Option<i32>,
        /// What the host reported.
        output: Output,
    },
    /// It was stopped for memory: failed.
    Memory {
        /// The exit code, when the stopped process gave one.
        exit_code: Option<i32>,
        /// What the host reported.
        output: Output,
    },
    /// The client cancelled it. A job cancelled before it ran has no exit code and no output.
    Cancelled {
        /// The exit code, when the stopped process gave one.
        exit_code: Option<i32>,
        /// What the host reported.
        output: Output,
    },
    /// Its container is gone and no result exists.
    Lost,
    /// Its host was silent for longer than the server's `silence_limit`: lost, with the cause
    /// [`LostCause::HostSilent`] kept on the record and no result. Its allocation is released,
    /// not freed, and the host is told to stop the job when it is heard again.
    HostSilent,
    /// It did not get to run.
    FailedToStart(StartFailure),
    /// Its host's agent refused the start, or failed it while preparing, with its own code:
    /// it did not get to run. `failure` is [`StartFailure::InputUnavailable`] for
    /// `input-unavailable` and [`StartFailure::AgentRefused`] for any other code; `detail`,
    /// the code (or the code, `: ` and text after it, as a provider's refusal carries the
    /// provider's reason), is kept whole as the job's [`JobRecord::start_failure_detail`].
    /// The server ends a job this way too, as [`StartFailure::AgentRefused`] with the wire's
    /// refusal code, when the job's start breaks a rule of the wire and so could never be
    /// sent to a host.
    Refused {
        /// Why, as a client reads it.
        failure: StartFailure,
        /// The agent's code, or the wire's when the server refused the start.
        detail: String,
    },
    /// The kernel's OOM killer ended it because its host ran short of memory, not for a limit
    /// of its own, as its host's agent reported: failed, its exit status kept. The job service
    /// ends the attempt so and runs the job again on another host, whatever its retry policy
    /// and however often, with more memory when it sizes the job ([`crate::host_memory_retry()`],
    /// `docs/design/memory-over-time.md`, build step 1a).
    HostMemory {
        /// The exit code, when the killed process gave one.
        exit_code: Option<i32>,
        /// What the host reported.
        output: Output,
    },
    /// It ran, did not succeed, and an input its host provides failed while it ran: failed,
    /// whatever its process did (`docs/design/job-rootfs.md`, section 8).
    InputFailed {
        /// The exit code, when the process gave one.
        exit_code: Option<i32>,
        /// The agent's code of the input that failed.
        input_failure: String,
        /// What the host reported.
        output: Output,
    },
}

impl JobEnd {
    /// The state the job ends in.
    #[must_use]
    pub fn state(&self) -> JobState {
        match self {
            JobEnd::Exited { exit_code: 0, .. } => JobState::Succeeded,
            JobEnd::Exited { .. }
            | JobEnd::WallLimit { .. }
            | JobEnd::Memory { .. }
            | JobEnd::HostMemory { .. }
            | JobEnd::InputFailed { .. } => JobState::Failed,
            JobEnd::Cancelled { .. } => JobState::Cancelled,
            JobEnd::Lost | JobEnd::HostSilent => JobState::Lost,
            JobEnd::FailedToStart(failure) | JobEnd::Refused { failure, .. } => {
                JobState::FailedToStart(*failure)
            }
        }
    }

    /// What the host reported of the stopped job, for an end that has a result; `None` for
    /// every other end.
    pub(crate) fn output(&self) -> Option<&Output> {
        match self {
            JobEnd::Exited { output, .. }
            | JobEnd::WallLimit { output, .. }
            | JobEnd::Memory { output, .. }
            | JobEnd::HostMemory { output, .. }
            | JobEnd::Cancelled { output, .. }
            | JobEnd::InputFailed { output, .. } => Some(output),
            JobEnd::Lost
            | JobEnd::HostSilent
            | JobEnd::FailedToStart(_)
            | JobEnd::Refused { .. } => None,
        }
    }

    /// The agent's code a refused start keeps; `None` for every other end.
    fn detail(&self) -> Option<String> {
        match self {
            JobEnd::Refused { detail, .. } => Some(detail.clone()),
            _ => None,
        }
    }

    /// Why the job was lost, for an end that records a cause; `None` for every other end.
    fn lost_cause(&self) -> Option<LostCause> {
        match self {
            JobEnd::HostSilent => Some(LostCause::HostSilent),
            _ => None,
        }
    }

    /// The reason, the exit code, the output and the failed input's code, for an end that
    /// has a result.
    fn report(self) -> Option<(ResultReason, Option<i32>, Output, Option<String>)> {
        match self {
            JobEnd::Exited { exit_code, output } => {
                Some((ResultReason::Exit, Some(exit_code), output, None))
            }
            JobEnd::WallLimit { exit_code, output } => {
                Some((ResultReason::WallLimit, exit_code, output, None))
            }
            JobEnd::Memory { exit_code, output } => {
                Some((ResultReason::Memory, exit_code, output, None))
            }
            JobEnd::HostMemory { exit_code, output } => {
                Some((ResultReason::HostMemory, exit_code, output, None))
            }
            JobEnd::Cancelled { exit_code, output } => {
                Some((ResultReason::Cancelled, exit_code, output, None))
            }
            JobEnd::InputFailed {
                exit_code,
                input_failure,
                output,
            } => Some((
                ResultReason::InputFailed,
                exit_code,
                output,
                Some(input_failure),
            )),
            JobEnd::Lost
            | JobEnd::HostSilent
            | JobEnd::FailedToStart(_)
            | JobEnd::Refused { .. } => None,
        }
    }
}

/// How long an ended job's record and result are kept: at least [`Retention::MIN`], and
/// [`Retention::DEFAULT`] unless the operator sets another.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Retention(Duration);

/// A retention window shorter than [`Retention::MIN`].
#[derive(Debug, Clone, Copy, PartialEq, Eq, thiserror::Error)]
#[error("a retention window of {window:?} is shorter than the minimum of one minute")]
pub struct RetentionError {
    /// The window asked for.
    pub window: Duration,
}

impl Retention {
    /// The shortest window: one minute.
    pub const MIN: Duration = Duration::from_secs(60);

    /// The window unless the operator sets another: seven days (design question 14).
    pub const DEFAULT: Retention = Retention(Duration::from_secs(7 * 24 * 60 * 60));

    /// The window a freed allocation's row is kept for unless the operator sets another:
    /// fourteen days, twice [`Retention::DEFAULT`], so under the defaults a freed allocation
    /// outlives the job it booked for (design question 14: allocation history is kept as long
    /// as the estimates need it; their record is the usage history row beside the free, which
    /// `--history-retention-days` bounds).
    pub const ALLOCATION_DEFAULT: Retention = Retention(Duration::from_secs(14 * 24 * 60 * 60));

    /// The window `window`.
    ///
    /// # Errors
    /// [`RetentionError`] when `window` is shorter than [`Retention::MIN`] (zero included).
    pub fn new(window: Duration) -> Result<Retention, RetentionError> {
        if window < Self::MIN {
            Err(RetentionError { window })
        } else {
            Ok(Retention(window))
        }
    }

    /// The window's length.
    #[must_use]
    pub fn window(self) -> Duration {
        self.0
    }
}

impl Default for Retention {
    fn default() -> Retention {
        Retention::DEFAULT
    }
}

/// `text` cut to its last [`MAX_LOG_STREAM_LEN`] bytes, the cut moved forward to the next
/// character boundary so that no character is split, and whether it was cut.
fn tail_of(mut text: String) -> (String, bool) {
    let Some(mut start) = text.len().checked_sub(MAX_LOG_STREAM_LEN) else {
        return (text, false);
    };
    while !text.is_char_boundary(start) {
        start += 1;
    }
    let cut = start > 0;
    (text.split_off(start), cut)
}

/// `job` ended as `end` says at `now`: its state, its end time, its result (none for a job
/// that was lost or failed to start, with the tails cut to the cap), the agent's code of a
/// refused start, why it was lost when its end says, its retention end,
/// `now` plus `retention`, its files' contents replaced by their digests
/// ([`crate::JobFiles`]), and its current attempt, when it holds a host, appended to its
/// attempts as the last ([`AttemptTrail::closed`]). This is the one place a job record is made
/// ended, so every write that ends a job drops the contents, and closes the attempt that ran,
/// in the same write.
pub(crate) fn ended(
    job: JobRecord,
    end: JobEnd,
    now: StoreTime,
    retention: Retention,
) -> JobRecord {
    let state = end.state();
    let timing = JobTiming {
        queued_at: job.submitted_at,
        placed_at: job.placed_at,
        started_at: job.started_at,
        ended_at: now,
    };
    let start_failure_detail = end.detail();
    let lost_cause = end.lost_cause();
    // The attempt that ends the job leaves what it used to the job's result.
    let record = AttemptRecord {
        usage: None,
        ..AttemptRecord::of_end(&end)
    };
    let attempt = AttemptTrail::closed(&job, record, now, false);
    let result = end
        .report()
        .map(|(reason, exit_code, output, input_failure)| {
            let (stdout_tail, stdout_cut) = tail_of(output.stdout);
            let (stderr_tail, stderr_cut) = tail_of(output.stderr);
            JobResult {
                exit_code,
                reason,
                stdout_tail,
                stderr_tail,
                truncated: output.truncated | stdout_cut | stderr_cut,
                timing,
                usage: output.usage,
                logs: output.logs,
                cpu_series: output.cpu_series,
                memory_series: output.memory_series,
                input_failure,
            }
        });
    JobRecord {
        spec: job.spec.digested(),
        state,
        ended_at: Some(now),
        result,
        start_failure_detail,
        lost_cause,
        retention_ends: Some(now.saturating_add(retention.window())),
        attempt,
        ..job
    }
}

/// Whether `job` is past its retention end at `now`: it has one, and `now` is at or after it.
pub(crate) fn past_retention(job: &JobRecord, now: StoreTime) -> bool {
    job.retention_ends.is_some_and(|end| now >= end)
}

/// The ids of the jobs among `jobs` that are past their retention end at `now`, in the order
/// given. A job with no retention end (one that has not ended) is never listed. Pure: it
/// reads no clock and does no I/O.
pub fn sweep<'a>(jobs: impl IntoIterator<Item = &'a JobRecord>, now: StoreTime) -> Vec<JobId> {
    jobs.into_iter()
        .filter(|job| past_retention(job, now))
        .map(|job| job.id.clone())
        .collect()
}

/// `job` with its deadline floor raised to `boot` plus [`BOOT_GRACE`], when it waits to be
/// placed or to start (queued, placed or starting) and its floor is earlier or unset; `None`
/// for a job in any other state, and for one whose floor is at least that late. The raise is
/// a maximum, never the stored floor plus the grace, so boots in a loop do not stretch a
/// wait. Nothing else changes.
pub(crate) fn floored_at_boot(job: &JobRecord, boot: StoreTime) -> Option<JobRecord> {
    let floor = boot.saturating_add(BOOT_GRACE);
    let waits = matches!(
        job.state,
        JobState::Queued | JobState::Placed | JobState::Starting
    );
    let lower = job.deadline_floor.is_none_or(|stored| stored < floor);
    (waits & lower).then(|| JobRecord {
        deadline_floor: Some(floor),
        ..job.clone()
    })
}

/// `job` with its files' contents replaced by their digests when it has ended and still holds
/// some (a row written by a build that kept them after the end); `None` for a job that has
/// not ended, for one whose files are already digests, and for one with no files, which has
/// nothing to drop. Nothing else changes.
pub(crate) fn digested_at_boot(job: &JobRecord) -> Option<JobRecord> {
    let holds_contents = job
        .spec
        .files
        .contents()
        .is_some_and(|files| !files.is_empty());
    (job.state.is_ended() & holds_contents).then(|| JobRecord {
        spec: job.spec.clone().digested(),
        ..job.clone()
    })
}

/// `job` with its retention end raised to `boot` plus [`BOOT_GRACE`], when it has one that
/// is earlier; `None` when it has none or one at least that late. Nothing else changes.
pub(crate) fn raised_at_boot(job: &JobRecord, boot: StoreTime) -> Option<JobRecord> {
    let floor = boot.saturating_add(BOOT_GRACE);
    let stored = job.retention_ends?;
    (stored < floor).then(|| JobRecord {
        retention_ends: Some(floor),
        ..job.clone()
    })
}

#[cfg(test)]
#[path = "result_tests.rs"]
mod tests;
