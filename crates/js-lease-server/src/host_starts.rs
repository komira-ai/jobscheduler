//! A host whose starts all fail is held back from placement until a start of it succeeds.
//!
//! A start the host's agent refuses ends at once, and so does its booking within two beats: a
//! host that refuses every start always reads as the emptiest, and wins most placements while
//! the hosts that run their jobs are busy. So each host's row keeps its start streak
//! ([`js_jobs::StartStreak`]): how many starts its agent refused in a row for a cause of the host
//! since it last moved a job to running, and while it is held back, when it may next be sent a
//! job. Every server reads the same row, so a host held back is held back for every pass.
//!
//! What counts comes from the results the host itself lists ([`crate::per_job`], [`StartSign`]):
//!
//! - a start refused for a cause of the host counts against it: every refusal the job's retry
//!   rules would retry under a policy of every attempt (a refusal with no code, a code the server
//!   does not know, `input-unavailable` and the like), and not a refusal of the job's own fault
//!   (`invalid-job` and the others of [`js_types::decide`]'s list), which every host would refuse;
//! - a refusal that sends the job back to the queue by design (`host-held`, `no-capacity`,
//!   `bundle-pending`, `input-unavailable: provider-wait`, [`crate::job_held`]) is a host's
//!   word that it cannot take the job now, with its own bounds and bars, and does not count,
//!   even when it ends the job (its bound spent, or a cancel asked for);
//! - a job the listing moves to running, from placed or starting, clears the streak: the host
//!   started it, whatever it then exits with. A job's own failure (a non-zero exit, its wall
//!   limit, its memory) is never a start failure.
//!
//! Once [`HELD_BACK_AFTER`] starts in a row were refused, the host is held back ([`admit`]): no
//! pass offers it until its probe time, [`FIRST_PROBE`] after the refusal that held it back. Then
//! a pass offers it for one job (the probe), and offers it nothing more while that job holds an
//! allocation there made at or after the probe time ([`crate::sched`]'s rows). A start refused at
//! or after the probe time (the probe's) sets the next probe time [`wait`] later, the wait
//! doubled for each probe refused, to at most [`LONGEST_PROBE`]; a start refused before it (a
//! job placed before the host was held back) is counted and moves nothing. A probe that starts
//! clears the streak, and the host takes placements again. So a held-back host is sent at most
//! one job per wait, never more than one every [`LONGEST_PROBE`] once the waits have grown, and
//! comes back by itself once its starts succeed: no cordon, no operator step. A probe that ends
//! with no sign (sent back to the queue by design, or cancelled) frees its allocation and moves
//! no probe time, so the next pass may send another.
//!
//! Each change is logged and counted ([`tell`], `js_host_start_streak_total`): the host held
//! back (a warning), a probe refused (a warning, with the wait until the next one), and the host
//! taking placements again (info).

use std::time::Duration;

use js_jobs::StartStreak;
use js_state::StoreTime;
use js_types::HostId;
use tracing::{info, warn};

use crate::metrics::{MetricsSink, StreakChange};

/// How many starts in a row a host's agent refuses for a cause of the host before the host is
/// held back.
pub(crate) const HELD_BACK_AFTER: u32 = 3;

/// The wait from the refusal that held a host back to its first probe.
pub(crate) const FIRST_PROBE: Duration = Duration::from_secs(30);

/// The longest wait between two probes of a held-back host.
pub(crate) const LONGEST_PROBE: Duration = Duration::from_secs(300);

/// What a listing showed of a start on its host ([`crate::per_job`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum StartSign {
    /// The agent refused a start for a cause of the host.
    Refused,
    /// A job moved to running from placed or starting: the host started it.
    Started,
}

/// Whether a pass may offer a host, by its start streak ([`admit`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Admit {
    /// The host takes placements as any other.
    Open,
    /// The host is held back, and its probe time has not come.
    HeldBack,
    /// The host is held back, and its probe time has come: it may be sent one job.
    Probe,
}

/// The streak after `streak` of a host whose listing, applied at `now` on the store's clock,
/// showed `signs` in its order: a start clears it; a refusal adds one, and then
///
/// - holds the host back when it makes [`HELD_BACK_AFTER`] refusals in a row: the first probe
///   is [`FIRST_PROBE`] from `now`;
/// - counts a probe refused when the host is held back and `now` is at or after its probe time:
///   the next probe is [`wait`] from `now`;
/// - moves nothing else (a refusal below the bound, or of a job placed before the host was held
///   back).
pub(crate) fn after(streak: StartStreak, signs: &[StartSign], now: StoreTime) -> StartStreak {
    let mut next = streak;
    for sign in signs {
        if *sign == StartSign::Started {
            next = StartStreak::default();
            continue;
        }
        next.failed = next.failed.saturating_add(1);
        match next.next_probe {
            None if next.failed >= HELD_BACK_AFTER => {
                next.next_probe = Some(now.saturating_add(FIRST_PROBE));
            }
            Some(at) if now >= at => {
                next.probes = next.probes.saturating_add(1);
                next.next_probe = Some(now.saturating_add(wait(next.probes)));
            }
            _ => {}
        }
    }
    next
}

/// The wait before the next probe of a host held back whose last `probes` probes were refused:
/// [`FIRST_PROBE`] doubled `probes` times, at most [`LONGEST_PROBE`].
pub(crate) fn wait(probes: u32) -> Duration {
    let doubled = FIRST_PROBE.saturating_mul(1 << probes.min(16));
    doubled.min(LONGEST_PROBE)
}

/// Whether a pass at `now`, on the store's clock, may offer the host of `streak`: open below
/// [`HELD_BACK_AFTER`] refusals in a row; held back before its probe time; a probe from then
/// (and for a streak that holds no probe time, which this build never writes).
pub(crate) fn admit(streak: &StartStreak, now: StoreTime) -> Admit {
    if streak.failed < HELD_BACK_AFTER {
        return Admit::Open;
    }
    match streak.next_probe {
        Some(at) if at > now => Admit::HeldBack,
        _ => Admit::Probe,
    }
}

/// Logs and counts what changed of `host`'s streak from `before` to `after`, written at `now`:
/// the host held back, a probe of it refused, or the host taking placements again. Nothing for a
/// change that leaves it open, nor for a refusal that moves no probe time.
pub(crate) fn tell(
    host: &HostId,
    (before, after): (&StartStreak, &StartStreak),
    now: StoreTime,
    metrics: &dyn MetricsSink,
) {
    let was = before.failed >= HELD_BACK_AFTER;
    let is = after.failed >= HELD_BACK_AFTER;
    let probe_in = after.next_probe.map(|at| at.since(now));
    let refused = after.failed;
    match (was, is) {
        (false, true) => {
            warn!(%host, refused, ?probe_in, "the host is held back from placement: its agent refused its last starts for a cause of the host; it is sent one job once the wait is over, and takes placements again once a job starts");
            metrics.host_start_streak(host, StreakChange::HeldBack);
        }
        (true, true) if after.probes > before.probes => {
            let probes = after.probes;
            warn!(%host, refused, probes, ?probe_in, "a probe job sent to a held-back host was refused; it stays held back until the next probe");
            metrics.host_start_streak(host, StreakChange::ProbeRefused);
        }
        (true, false) => {
            info!(%host, refused = before.failed, "a held-back host started a job and takes placements again");
            metrics.host_start_streak(host, StreakChange::Recovered);
        }
        _ => {}
    }
}

#[cfg(test)]
#[path = "host_starts_tests.rs"]
mod tests;
