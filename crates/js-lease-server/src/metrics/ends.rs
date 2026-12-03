//! The ends of jobs, counted as the job store commits them ([`js_jobs::JobStore::tell_ends`]),
//! whichever path of the server ended the job: `js_jobs_ended_total` by the state each job
//! ended in and why, so the jobs lost are a count of their own beside every other end, and
//! `js_job_memory_ends_total` for the jobs an attempt of which the kernel killed for memory,
//! by the kind of kill (`own-limit`: at the job's own memory limit; `host-memory`: for its
//! host's memory) and how the job came out (`final`: the kill ended the job; `retried-succeeded`
//! and `retried-failed`: an attempt so killed was run again, and the job then succeeded, or ended
//! any other way). A job is counted once, at its end, under each kind it met; a job that ends
//! without such a kill is not counted in the second family. The kind is the reason the store
//! recorded: a kill for its host's memory that the server ends the job for as a memory end (the
//! attempt alone held all it could be booked, [`js_jobs::host_memory_retry()`]) is counted as a
//! kill at the job's own limit, as the job's result says. Like every other count of the
//! recorder, both start at zero with the server.

use std::collections::BTreeMap;
use std::fmt::Write;
use std::sync::{Arc, Mutex, OnceLock, PoisonError};

use js_jobs::{JobRecord, JobState, LostCause, ResultReason};

use super::render::family;
use super::{FAILURE_CODES, Meter, failure_slot};
use crate::job_store::ServerJobs;

/// Every state and reason an end is counted under, as the metric spells them, in the order
/// they are written: a job that failed to start by its start failure code, a lost job by whether
/// its host was silent past the limit (`host-silent`) or read gone or not listing the job after
/// a hello (`host-lost`), and every other end by its result's reason.
const ENDS: &[(&str, &str)] = &[
    ("cancelled", "cancelled"),
    ("failed", "exit"),
    ("failed", "host-memory"),
    ("failed", "input-failed"),
    ("failed", "memory"),
    ("failed", "wall-limit"),
    ("failed-to-start", "agent-refused"),
    ("failed-to-start", "exclusive-not-ready"),
    ("failed-to-start", "input-unavailable"),
    ("failed-to-start", "no-capacity"),
    ("failed-to-start", "start-timeout"),
    ("lost", "host-lost"),
    ("lost", "host-silent"),
    ("succeeded", "exit"),
];

/// The kinds of memory kill, each with the reason it leaves on the attempt it ended, in the
/// order they are written.
const KINDS: [(&str, ResultReason); 2] = [
    ("host-memory", ResultReason::HostMemory),
    ("own-limit", ResultReason::Memory),
];

/// How a job an attempt of which was killed for memory came out, in the order they are written.
const OUTCOMES: &[&str] = &["final", "retried-failed", "retried-succeeded"];

/// The ends counted: by state and reason, and the memory ends by kind and outcome. Every series
/// is there from the start, at zero, so a reader sees each before its first end.
#[derive(Debug)]
pub(super) struct Ends {
    ended: Mutex<BTreeMap<(&'static str, &'static str), u64>>,
    memory: Mutex<BTreeMap<(&'static str, &'static str), u64>>,
}

impl Default for Ends {
    fn default() -> Self {
        let memory = KINDS
            .iter()
            .flat_map(|(kind, _)| OUTCOMES.iter().map(move |outcome| ((*kind, *outcome), 0)));
        Self {
            ended: Mutex::new(ENDS.iter().map(|labels| (*labels, 0)).collect()),
            memory: Mutex::new(memory.collect()),
        }
    }
}

impl Ends {
    /// Counts the end of `job`, as the commit that ended it wrote it.
    pub(super) fn count(&self, job: &JobRecord) {
        let mut ended = lock(&self.ended);
        *ended.entry(end_labels(job)).or_default() += 1;
        drop(ended);
        let mut memory = lock(&self.memory);
        for labels in memory_labels(job) {
            *memory.entry(labels).or_default() += 1;
        }
    }
}

fn lock<T>(counts: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    counts.lock().unwrap_or_else(PoisonError::into_inner)
}

/// The state and reason `job`, which has ended, is counted under ([`ENDS`]).
fn end_labels(job: &JobRecord) -> (&'static str, &'static str) {
    match (job.state, &job.result) {
        (JobState::FailedToStart(failure), _) => {
            ("failed-to-start", FAILURE_CODES[failure_slot(failure)])
        }
        (state, Some(result)) => (result_state(state), reason_label(result.reason)),
        // Only a lost job ends with no result and no start failure.
        (_, None) => ("lost", lost_label(job.lost_cause)),
    }
}

/// The state label of a job that ended with a result in `state`.
fn result_state(state: JobState) -> &'static str {
    match state {
        JobState::Succeeded => "succeeded",
        JobState::Cancelled => "cancelled",
        _ => "failed",
    }
}

/// The reason label of a result's `reason`.
fn reason_label(reason: ResultReason) -> &'static str {
    match reason {
        ResultReason::Exit => "exit",
        ResultReason::WallLimit => "wall-limit",
        ResultReason::Memory => "memory",
        ResultReason::Cancelled => "cancelled",
        ResultReason::InputFailed => "input-failed",
        ResultReason::HostMemory => "host-memory",
    }
}

/// The reason label of a lost job that recorded `cause`.
fn lost_label(cause: Option<LostCause>) -> &'static str {
    match cause {
        Some(LostCause::HostSilent) => "host-silent",
        None => "host-lost",
    }
}

/// The kinds and outcomes `job`, which has ended, is counted under: for each kind of memory
/// kill, `final` when its result's reason is that kill's, else, when an attempt that kill ended
/// was run again, `retried-succeeded` for a job that succeeded and `retried-failed` for any other
/// end; nothing for a kind it did not meet.
fn memory_labels(job: &JobRecord) -> Vec<(&'static str, &'static str)> {
    let last = job.result.as_ref().map(|result| result.reason);
    let succeeded = job.state == JobState::Succeeded;
    let met = |&(kind, reason): &(&'static str, ResultReason)| {
        let mut ended = job.attempt.history().iter();
        let retried = ended.any(|attempt| attempt.retried & (attempt.end.reason == Some(reason)));
        let outcome = match (last == Some(reason), retried, succeeded) {
            (true, _, _) => "final",
            (false, true, true) => "retried-succeeded",
            (false, true, false) => "retried-failed",
            (false, false, _) => return None,
        };
        Some((kind, outcome))
    };
    KINDS.iter().filter_map(met).collect()
}

/// `jobs`, telling each end it commits to the sink of the meter `meter` holds at that time, or
/// to the one that counts nothing while it holds none ([`Meter::off`]).
pub(crate) fn counting_ends(
    jobs: Arc<ServerJobs>,
    meter: &Arc<OnceLock<Meter>>,
) -> Arc<ServerJobs> {
    let meter = Arc::clone(meter);
    jobs.tell_ends(Arc::new(move |job: &JobRecord| {
        meter.get().unwrap_or(Meter::off()).sink().job_ended(job);
    }));
    jobs
}

/// Writes the two families of `ends`.
pub(super) fn write(out: &mut String, ends: &Ends) {
    let name = "js_jobs_ended_total";
    let help = "Jobs that ended, by the state they ended in (succeeded, failed, cancelled, lost, failed-to-start) and why: a result's reason (exit, wall-limit, memory, host-memory, input-failed, cancelled), a lost job's host-lost or host-silent, a start failure's code. An attempt that is retried is not an end.";
    family(out, name, "counter", help);
    for ((state, reason), count) in lock(&ends.ended).iter() {
        let _ = writeln!(
            out,
            "{name}{{state=\"{state}\",reason=\"{reason}\"}} {count}"
        );
    }
    let name = "js_job_memory_ends_total";
    let help = "Jobs that ended after the kernel killed an attempt of theirs for memory, by kind (own-limit: at the job's own memory limit; host-memory: for its host's memory) and outcome (final: the kill ended the job; retried-succeeded, retried-failed: a killed attempt was run again and the job then succeeded, or ended any other way); a job is counted once under each kind it met.";
    family(out, name, "counter", help);
    for ((kind, outcome), count) in lock(&ends.memory).iter() {
        let _ = writeln!(
            out,
            "{name}{{kind=\"{kind}\",outcome=\"{outcome}\"}} {count}"
        );
    }
}
