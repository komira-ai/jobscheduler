//! The runs the kernel ended because their host ran short of memory
//! (`docs/design/memory-over-time.md`, build step 1b). A job so ended is retried on another host,
//! and its attempt keeps what it used up to the kill ([`js_jobs::AttemptUsage`]); the reason of
//! such an attempt is [`ResultReason::HostMemory`]. A job's final result has that reason only when a
//! cancel was asked for before the kill (a cancel wins over the retry); an attempt that held all its
//! booking when the booking could not grow ends the job as its own memory (`MEMORY`).
//!
//! - **Its class is taught it as a held sample,** as a run that swapped is
//!   ([`Outcome::NodePressureKill`]): its peak (its memory series' when the series is whole, else
//!   its group's `memory.peak`) plus its swap peak, none when its series counts its pages in swap
//!   already, so its class's next booking is at least that peak. The run is taught to the keys any other run of the job is.
//! - **With profiles kept, it is scored in its class's check 3** ([`js_sizing::HeldOutWindow`],
//!   `JobSizes::memory_curve_of`): a miss when what it held up to the kill, by its memory series
//!   or by its exact peak (`memory.peak`), whichever is larger, was above what it was charged,
//!   which is its booking while memory is booked flat. A class with a miss among its last 16
//!   scored runs books its memory flat. The profile does not learn the run (its series ends at
//!   the kill, not where the run would have ended). A retried attempt counts toward no window of
//!   whether a run's series was whole; a job's last such end, a failed job end, counts in the CPU
//!   window as every failed end does.
//!
//! Each such attempt teaches once. A reading of the history (the ended jobs a start's teaching
//! reads, [`Kills::Every`]) teaches every one the job's record holds, before the job's result. A
//! pass that frees a job's allocation ([`Kills::Freed`]) teaches the attempt that freed it: the
//! job's last, while the job waits for its next attempt. A job whose next attempt is already
//! placed when a pass reads it (placed by another instance) teaches that attempt only at the
//! next start.

use js_jobs::{Attempt, Booked, JobRecord, ResultReason};
use js_sizing::{Day, MIN_WALL_US, Outcome, Run};
use js_types::MemorySeries;

use super::{JobSizes, day_of_millis, keys_of_run, micros, millis};

/// Which of a job's retried attempts that its host's memory ended a reading teaches.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Kills {
    /// Every one its record holds: a reading of the history.
    Every,
    /// The one whose allocation a pass freed: its last, while the job waits for the next.
    Freed,
}

impl Kills {
    /// What a reading teaches: [`Kills::Freed`] for a run a pass freed while serving (`freed`),
    /// [`Kills::Every`] for one read from the history.
    pub(super) fn of(freed: bool) -> Self {
        if freed { Self::Freed } else { Self::Every }
    }
}

/// One run its host's memory ended, as the estimator and the profile read it.
#[derive(Debug, Clone, Copy)]
pub(super) struct Kill<'a> {
    /// The run, as the estimator takes it.
    pub(super) run: Run,
    /// The day it ended.
    pub(super) day: Day,
    /// When it ended, in milliseconds since the epoch.
    pub(super) ended_ms: u64,
    /// Its memory series up to the kill, when its host reported one.
    pub(super) series: Option<&'a MemorySeries>,
    /// Its group's exact peak (`memory.peak`), when its host reported a usage.
    pub(super) exact_peak: Option<u64>,
}

impl Kill<'_> {
    /// The most it held up to the kill, in bytes: the larger of its series' largest point and
    /// its exact peak; `None` when it has neither.
    pub(super) fn held(&self) -> Option<u64> {
        let series = self.series.and_then(MemorySeries::peak_bytes);
        series.max(self.exact_peak)
    }
}

/// The memory a run teaches its class and the swap peak taught beside it: the largest point of
/// its memory series `series` when its host reported a whole one with a point, beside no swap
/// peak when the series counts the job's pages in swap ([`MemorySeries::counts_swap`]),
/// which its points then hold, else beside `swap`; else the group's `memory.peak`, `exact`, which
/// counts the page cache of the files the job read too (an agent without `--memory-series`, a
/// runtime that records no series, a run adopted after a restart of its agent, whose series misses
/// its start, and a run so short no poll sampled it), beside `swap`. No swap peak reported is 0.
pub(super) fn peak_of(
    series: Option<&MemorySeries>,
    exact: Option<u64>,
    swap: Option<u64>,
) -> (Option<u64>, u64) {
    let whole = series.filter(|series| !series.partial);
    match whole.and_then(|series| Some((series.peak_bytes()?, series.counts_swap))) {
        Some((peak, true)) => (Some(peak), 0),
        Some((peak, false)) => (Some(peak), swap.unwrap_or(0)),
        None => (exact, swap.unwrap_or(0)),
    }
}

/// The estimator's run of a kill booked `memory_bytes`, that peaked at `peak` with `swap` bytes
/// of swap and ran `wall_us`: a held sample, never a CPU sample, whatever its wall time.
fn kill_run(peak: Option<u64>, swap: u64, wall_us: u64, memory_bytes: u64) -> Run {
    Run {
        outcome: Outcome::NodePressureKill,
        wall_us: wall_us.max(MIN_WALL_US),
        peak_memory_bytes: peak,
        booked_memory_bytes: memory_bytes,
        raised_memory_bytes: None,
        limit_hits: 0,
        swap_peak_bytes: swap,
        cpu_usage_us: 0,
        node_cpu_pressure_permille: None,
        cpu_held: false,
        cpu_peak_millis: None,
    }
}

/// The kill `attempt` of a job booked `memory_bytes` is, when it is one: a retried attempt whose
/// reason is its host's memory, that ran, and whose host reported what it used.
fn kill_of(attempt: &Attempt, memory_bytes: u64) -> Option<Kill<'_>> {
    let usage = attempt.end.usage.as_ref()?;
    let host_memory = attempt.end.reason == Some(ResultReason::HostMemory);
    let started = attempt
        .started_at
        .filter(|_| host_memory & attempt.retried)?;
    let (peak, swap) = peak_of(
        usage.memory_series.as_ref(),
        usage.peak_memory_bytes,
        usage.peak_swap_bytes,
    );
    let wall_us = micros(attempt.ended_at.since(started));
    let ended_ms = millis(attempt.ended_at.as_duration());
    Some(Kill {
        run: kill_run(peak, swap, wall_us, memory_bytes),
        day: day_of_millis(ended_ms),
        ended_ms,
        series: usage.memory_series.as_ref(),
        exact_peak: usage.peak_memory_bytes,
    })
}

/// The kills of `job`, booked `booked`, that a reading of `which` teaches, oldest first; none for
/// a job that booked the whole host, which teaches nothing.
pub(super) fn kills_of(job: &JobRecord, booked: Booked, which: Kills) -> Vec<Kill<'_>> {
    let Booked::Shape { memory_bytes, .. } = booked else {
        return Vec::new();
    };
    let history = job.attempt.history();
    let read = match which {
        Kills::Every => history,
        Kills::Freed => {
            let last = history.len().saturating_sub(1);
            let current = history
                .get(last)
                .is_some_and(|attempt| attempt.number == job.attempt.number());
            if current { &history[last..] } else { &[] }
        }
    };
    read.iter()
        .filter_map(|attempt| kill_of(attempt, memory_bytes))
        .collect()
}

impl JobSizes {
    /// Teaches the kills of `job`, booked `booked`, that a reading of `which` teaches
    /// ([`kills_of`]): each scored in its class's check 3 when profiles are kept (logged when
    /// `log` is set), and each a held sample of its class and of the keys any run of the job is
    /// taught to, at once or once bounds are known.
    pub(super) fn teach_kills(&mut self, job: &JobRecord, booked: Booked, which: Kills, log: bool) {
        let kills = kills_of(job, booked, which);
        for kill in &kills {
            self.profile_kill(job, kill, log);
            let keys = keys_of_run(job, &kill.run);
            self.pending
                .extend(keys.into_iter().map(|key| (key, kill.run, kill.day)));
        }
        self.set_bounds(self.bounds);
    }
}
