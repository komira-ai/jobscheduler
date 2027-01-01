//! What a host's reading says of its CPU, in the terms of the host sum ([`js_sizing::HostSum`]).
//!
//! The reading is the cores the host's newest window was busy
//! ([`LoadView::measured_newest_busy_cpu_millis`]), plus what its tasks waited for a CPU beyond the
//! cores that stood idle, with the VMs' CPU. The waiting is the busy cores times the share of the
//! window in which some task waited ([`LoadView::measured_newest_cpu_millis`] less the busy
//! cores), a lower bound on the tasks that waited; the idle cores are the host's cores less the
//! busy ones. A task that waited while a core stood idle was not short of a core: the kernel's
//! queues on a host of many cores make some task wait at moments while others idle. Only the
//! waiting no idle core could have taken is demand beyond the cores, so a host with every core
//! busy and work queued reads above its cores and is full, and a host with idle cores reads what
//! it used. It is the newest window alone: a fall in what the host uses lowers the sum as soon as
//! it is read, as a rise raises it.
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
//!   count what they have not used yet;
//! - a job whose host reported its end is no term of the sum, and what it used of the window is
//!   past: its measured mean CPU is subtracted for the share of the window it ran before its end
//!   ([`ended_in_reading`]), so none of it is left in `h`. One whose host reported no usage is
//!   subtracted nothing, and what it used stays in `h` until the next window.
//!
//! The sum is over jobs: a reading in which no job ran (every job of the host started when the
//! window closed or after, is not started, or has no known start; or the host has none) is the
//! host's own use, its system and services, and no job's. Its host term is never above 0: it
//! lowers the sum when the reading is below what the scheduler holds beyond the jobs, and adds
//! nothing above it, so an idle host's own use does not keep a job whose curve is its whole cores
//! off it. A job that has ended counts as one that ran when it ran in the window. Once a job is in
//! the reading, the reading cannot tell the host's own use from what the
//! jobs use beyond their curves, and `h` is all of it.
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

/// What the newest window of a host of `cores` millicores read, in millicores, with the VMs' CPU
/// ([`charged`]); `None` for a host with no usable reading. A view that gives the window's demand
/// without its busy cores is read as busy throughout, its demand charged whole.
pub(super) fn reading_of(view: &LoadView, cores: u64) -> Option<u64> {
    let demand = view.measured_newest_cpu_millis.filter(|_| !view.fallback)?;
    let busy = view.measured_newest_busy_cpu_millis.unwrap_or(demand);
    let read = charged(u64::from(busy), u64::from(demand), cores);
    Some(read.saturating_add(view.vm_cpu_millis))
}

/// The cores a window charges a host of `cores` millicores, in millicores: the `busy` cores, and of
/// what it waited (`demand` less `busy`) the part beyond the cores that stood idle (`cores` less
/// `busy`, none when the busy cores are the host's or more, or its cores are not known).
fn charged(busy: u64, demand: u64, cores: u64) -> u64 {
    let waiting = demand.saturating_sub(busy);
    let idle = cores.saturating_sub(busy);
    busy.saturating_add(waiting.saturating_sub(idle))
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

/// Whether a job that started at `started` (milliseconds of farm time) ran in the window
/// `(opened, closed)`: it had started by the time the window opened, or started before it closed
/// ([`in_reading`] holds some of it). A job not started, or whose start is not known, did not.
pub(super) fn ran_in(started: Option<u64>, window: (u64, u64)) -> bool {
    let (opened, closed) = window;
    started.is_some_and(|started| started <= opened || started < closed)
}

/// How long, in milliseconds, a job that ran from `started` to `ended` (milliseconds of farm time)
/// ran inside the window `(opened, closed)`.
pub(super) fn ran_ms((started, ended): (u64, u64), (opened, closed): (u64, u64)) -> u64 {
    ended.min(closed).saturating_sub(started.max(opened))
}

/// The part of `mean`, the mean CPU of the run of a job that ended, that the reading of the window
/// `(opened, closed)` holds: the share of the window it ran before its end ([`ran_ms`]).
pub(super) fn ended_in_reading(mean: u64, run: (u64, u64), window: (u64, u64)) -> u64 {
    let (opened, closed) = window;
    let length = closed.saturating_sub(opened).max(1);
    super::scale(mean, ran_ms(run, window), length)
}

/// The host term `h`, in millicores, signed: what the `reading` shows beyond what the jobs it
/// holds (`in_reading`) and the scheduler's other leases `leases` are predicted to use; when no
/// job ran in the reading (`jobs_ran` false) that is the host's own use, and the term is never
/// above 0 (the module's doc).
pub(super) fn host_term(reading: u64, in_reading: u64, leases: u64, jobs_ran: bool) -> i128 {
    let term = i128::from(reading) - i128::from(in_reading) - i128::from(leases);
    if jobs_ran { term } else { term.min(0) }
}

#[cfg(test)]
#[path = "curve_reading_tests.rs"]
mod tests;
