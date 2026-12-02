//! An update that drains under its own bound (the record's `bounded_drain`): the host is out of
//! service for at most [`UPDATE_DRAIN_SECS`] for the runs it had when the drain began, not for
//! as long as its longest run.
//!
//! `prepare` decides it once, when it writes the record, for an update that drains (no
//! `handover`) whose previous release's agent, the one `cutover` stops, lists
//! [`DRAIN_BOUND_WORD`] on its `stops:` line: that agent reads the drain bound file at its stop
//! (see [`crate::lifecycle::drain_bound`]). An agent from before the word would read the stop as
//! a plain drain and hold the cutover for its whole `--drain-wait`, so with such an agent the
//! update drains as before: `prepare` waits up to `drain_wait_secs` and defers.
//!
//! The bound is counted from the first placement of the update's own cordon (from the start of
//! `prepare`'s wait, or of `cutover`'s stop, when the cordon in force is an operator's):
//! - `prepare` waits for the host to be idle until the bound has passed (or `drain_wait_secs`,
//!   when that is shorter, which defers as before). A host still busy then is no reason to
//!   defer: the step succeeds, keeps the cordon, and its detail names the leases still running
//!   and the checks still owed;
//! - `cutover` stops the agent whatever leases it holds and checks it owes, with what is left of
//!   the bound written in the drain bound file just before every stop it issues, and removes the
//!   file once the unit is down. The agent says `draining` and takes no new job (as at any stop),
//!   lets its runs go on for what is left of the bound, and then stops them: each ends `killed`
//!   with the detail `host-stop`, which the lease server ends as lost and runs again on another
//!   host.

use crate::update_hook::{Done, HostReading, Reason, Record, Report};

use super::cutover::environment;
use super::prepare::busy_detail;
use super::{Env, success};

/// The word on the `stops:` line of `--version` of an agent whose drain takes the update's bound
/// from the drain bound file.
pub(crate) const DRAIN_BOUND_WORD: &str = "drain-bound";

/// The longest an update that drains under its own bound keeps the host out of service for the
/// runs it holds: after it, the agent `cutover` stops ends them (see the module documentation).
pub const UPDATE_DRAIN_SECS: u64 = 300;

/// Whether the update drains under its own bound: `previous`, the `stops:` words of the previous
/// release's agent (the one `cutover` stops), lists [`DRAIN_BOUND_WORD`]. They are none on a first
/// install and for an agent that cannot be run.
pub(super) fn bounds(previous: &[String]) -> bool {
    previous.iter().any(|word| word == DRAIN_BOUND_WORD)
}

/// The whole seconds left of the bound at `now_ms`, for a drain that began at `began_ms` or, when
/// the update's own cordon was placed earlier, at its first placement; 0 once it has passed.
pub(super) fn left_secs(record: &Record, began_ms: u64, now_ms: u64) -> u64 {
    let placed = record.cordon.placed.then_some(record.cordon.first_ms);
    let began = placed.unwrap_or(began_ms).min(began_ms);
    UPDATE_DRAIN_SECS.saturating_sub(now_ms.saturating_sub(began) / 1000)
}

/// The success of a `prepare` whose wait reached the bound with the host still busy: the cordon
/// stays, and the detail names the leases still running and the checks still owed, which the
/// cutover's stop ends.
pub(super) fn at_bound(host: &HostReading, owed: &[String]) -> Done {
    let lead = format!(
        "{} lease(s) still running at the update's drain bound of {UPDATE_DRAIN_SECS} s: the \
         cutover's stop ends them (killed, host-stop) and the lease server runs them again",
        host.leases
    );
    Done {
        report: Report {
            detail: Some(busy_detail(lead, owed)),
            ..Report::default()
        },
        ..success()
    }
}

/// Asks the agent the stop is about to reach to stop its runs once what is left of the bound has
/// passed: written before every stop issued, so a rerun asks again with what is left then.
pub(super) fn request(env: &Env<'_>, record: &Record) -> Result<(), Done> {
    if !record.bounded_drain {
        return Ok(());
    }
    let now = env.ports.clock.now_ms();
    let secs = left_secs(record, now, now);
    env.ports.point();
    let asked = env.ports.state.request_drain_bound(secs);
    asked.map_err(|why| {
        let why = format!("cannot ask the agent to end its drain at the update's bound: {why}");
        environment(Reason::StopFailed, why)
    })
}

/// Removes the drain bound file of an update that drains under its own bound: the agent that read
/// it has ended, or no stop reached it. The agent removes a file it finds at its start, so one
/// this cannot remove asks nothing of a later process, and the failure is let be.
pub(super) fn withdraw(env: &Env<'_>, record: &Record) {
    if record.bounded_drain {
        let _ = env.ports.state.withdraw_drain_bound();
    }
}
