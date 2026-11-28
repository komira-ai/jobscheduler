//! The memory of a job the job service ran again after the kernel killed an attempt at its own
//! memory limit ([`js_jobs::memory_retry()`], `docs/design/job-retry-and-completion-callback.md`,
//! section 3.3).
//!
//! - **The job.** While the history sizes its memory, every later attempt books at least what the
//!   kill asked for ([`js_jobs::JobRecord::retry_memory_bytes`]: twice the larger of the killed
//!   attempt's booking and the most it held), and at most the most bookable memory a host has: a
//!   step past the largest host books all of that host ([`JobSizes::floored`]). A job that names its
//!   memory is booked as named.
//! - **Its class.** The retry clears the job's result, so the kill teaches its class from the
//!   job's attempt history when the killed attempt's allocation is freed ([`retried_kill_of`]):
//!   a kill at its booking, raised to what the kill asked for, as an end for memory teaches it
//!   ([`raised`]). The next job of the class books at least that, as long as the floor holds
//!   (`js_sizing::kill_floor`). A server that starts after the retry does not teach the kill
//!   again: the history it reads at its start is the ended jobs' results, and the job's own run
//!   teaches its class when it ends.

use js_jobs::{Booked, JobRecord, JobResult, ResultReason};
use js_sizing::{Bounds, Day, MIN_WALL_US, Outcome, Run};

use super::{JobSizes, day_of_millis, micros, millis, run_of};

impl JobSizes {
    /// The CPU and the memory the history books `job` on `day` under `bounds`
    /// ([`JobSizes::size_of`]), the memory raised to the least the job's later attempts book after
    /// a kill at its own limit ([`js_jobs::JobRecord::retry_memory_bytes`]), that least held at
    /// the most bookable memory a host has: a step past the largest host books all of it.
    pub(super) fn floored(&self, job: &JobRecord, day: Day, bounds: &Bounds) -> (u64, u64) {
        let (cpu, memory, _) = self.size_of(job, day, bounds);
        let floor = job
            .retry_memory_bytes
            .map(|floor| floor.min(bounds.host_memory));
        (cpu, memory.max(floor.unwrap_or(0)))
    }
}

/// The floor a kill at its own memory limit raises its class to, for the run of `result` booked
/// `booked` bytes: [`js_jobs::after_kill`] of the booking and the most the run held by either
/// measure its host reported, as the job service steps the job itself up.
pub(super) fn raised(result: &JobResult, booked: u64) -> u64 {
    js_jobs::after_kill(booked, result.most_memory_bytes())
}

/// The run of `job`, freed booked as `booked`, as the estimator takes it: its result's
/// (`run_of`), else the kill of the attempt the job service ran again for memory
/// ([`retried_kill_of`]); with the day it ended and the CPU it booked, in millicores.
pub(super) fn run_or_kill_of(job: &JobRecord, booked: Booked) -> Option<(Run, Day, u64)> {
    run_of(job, booked).or_else(|| retried_kill_of(job, booked))
}

/// The kill of the attempt of `job`, freed booked as `booked`, that the kernel killed at its own
/// memory limit and that the job service ran again with more memory, as the estimator takes it,
/// with the day it ended and the CPU it booked: a kill at its booking (its peak unknown: the
/// result that held it was cleared by the retry) raised to what the retry asked for
/// ([`js_jobs::JobRecord::retry_memory_bytes`], which counted the most it held). `None` unless
/// the job holds no result, its last ended attempt is such a kill and is still its current one
/// (the allocation freed is that attempt's: the next placement waits for the free), the attempt
/// ran, and it booked a share of its host.
pub(super) fn retried_kill_of(job: &JobRecord, booked: Booked) -> Option<(Run, Day, u64)> {
    let Booked::Shape {
        cpu_millis,
        memory_bytes,
        ..
    } = booked
    else {
        return None;
    };
    let attempt = job.attempt.history().last()?;
    let killed = attempt.retried & (attempt.end.reason == Some(ResultReason::Memory));
    let current = attempt.number == job.attempt.number();
    if job.result.is_some() | !killed | !current {
        return None;
    }
    let started = attempt.started_at?;
    let raise = job
        .retry_memory_bytes
        .unwrap_or_else(|| js_jobs::after_kill(memory_bytes, None));
    let run = Run {
        outcome: Outcome::OwnLimitKill,
        wall_us: micros(attempt.ended_at.since(started)).max(MIN_WALL_US),
        peak_memory_bytes: None,
        booked_memory_bytes: memory_bytes,
        raised_memory_bytes: Some(raise),
        limit_hits: 0,
        swap_peak_bytes: 0,
        cpu_usage_us: 0,
        node_cpu_pressure_permille: None,
        cpu_held: false,
        cpu_peak_millis: None,
    };
    let day = day_of_millis(millis(attempt.ended_at.as_duration()));
    Some((run, day, cpu_millis))
}

#[cfg(test)]
#[path = "sizes_retried_tests.rs"]
mod tests;
