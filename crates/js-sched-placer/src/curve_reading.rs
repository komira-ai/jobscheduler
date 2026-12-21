//! What a host's reading says of its CPU, in the terms of the host sum ([`js_sizing::HostSum`]).
//!
//! The reading is the cores the host's newest window demanded (busy, plus the busy cores times
//! the share of the window in which some task waited for a CPU, [`LoadView::measured_newest_cpu_millis`]),
//! with the VMs' CPU. It is the newest window alone: a fall in what the host uses lowers the sum
//! as soon as it is read, as a rise raises it.
//!
//! The host term `h` is the reading less what the jobs it holds are predicted to be using and
//! less `L`, what the scheduler holds on the host beyond its jobs:
//!
//! - a job that had started by the time the window opened was in it for the whole window: its
//!   predicted figure now is subtracted whole;
//! - a job that started inside the window was in it for the share of the window it ran
//!   (`closed - started` over `closed - opened`): that share of its predicted figure is
//!   subtracted, and what the reading holds of its use beyond the share is in `h`;
//! - a job that started when the window closed or after, a job placed and not started, and one
//!   whose start is not known are in no reading: nothing of them is subtracted, so the reading's
//!   use of them is not counted a second time as theirs and again in `h`, and `h` does not
//!   count what they have not used yet.
//!
//! A host with no usable reading, or whose newest window is not known, has no host term.

use js_sched::LoadView;

/// `L`: what the scheduler holds on a host beyond its jobs, in millicores: its leases and VMs
/// less what the host's live jobs book, `flat_sum`. It is the bookings alone, also for a host in
/// fallback: the CPU the scheduler charges such a host before a new lease
/// ([`LoadView::left_cpu_millis`]) can be more (a worker that never sent a reading charges each
/// lease at least a core), and that floor is not held CPU: the jobs' terms hold what each job
/// books, and the floor on top would count it a second time.
pub(super) fn leases_of(view: &LoadView, flat_sum: u64) -> u64 {
    let bookings = view.predicted_cpu_millis.saturating_add(view.vm_cpu_millis);
    bookings.saturating_sub(flat_sum)
}

/// What the host's newest window read, in millicores, with the VMs' CPU; `None` for a host with
/// no usable reading.
pub(in crate::engine) fn reading_of(view: &LoadView) -> Option<u64> {
    let newest = view.measured_newest_cpu_millis.filter(|_| !view.fallback)?;
    Some(u64::from(newest).saturating_add(view.vm_cpu_millis))
}

/// The part of `predicted`, what a job that started at `started` (milliseconds of farm time) is
/// predicted to be using now, that the reading of the window `(opened, closed)` holds: all of it
/// when the job had started by the time the window opened, the share of the window it ran when it
/// started inside it, and none when it started when the window closed or later, or has not
/// started or its start is not known.
pub(super) fn in_reading(predicted: u64, started: Option<u64>, window: (u64, u64)) -> u64 {
    let (opened, closed) = window;
    let Some(started) = started else {
        return 0;
    };
    if started <= opened {
        return predicted;
    }
    if started >= closed {
        return 0;
    }
    let ran = u128::from(closed - started);
    let held = u128::from(predicted) * ran / u128::from(closed - opened);
    u64::try_from(held).unwrap_or(u64::MAX)
}

/// The host term `h`, in millicores, signed: what the `reading` shows beyond what the jobs it
/// holds (`in_reading`) and the scheduler's other leases `leases` are predicted to use.
pub(super) fn host_term(reading: u64, in_reading: u64, leases: u64) -> i128 {
    i128::from(reading) - i128::from(in_reading) - i128::from(leases)
}

#[cfg(test)]
#[path = "curve_reading_tests.rs"]
mod tests;
