//! Q2, backfill under load: what each pass of the server must show while one big job waits for
//! room no host has, and once the host it holds frees.
//!
//! The rule ([`docs/design/queue-backfill.md`], section 3): a job that fits no host now holds
//! one host, the one where it can start first, and every job behind it is offered every other
//! host; so the small jobs behind a waiting big job are placed where there is room, and the big
//! job starts no later than it would without them (the documented bound: small jobs that name
//! their CPU have no end the walk can tell, so none of them is placed on the held host). Before
//! the rule, the waiting job closed every host it could ever use to the whole queue behind it.
//!
//! The driver reads every pass from the job service's API after the server's pass counter has
//! moved, so each [`Tick`] is one pass or more, never a time.
//!
//! [`docs/design/queue-backfill.md`]: https://github.com/komira-ai/jobscheduler/blob/main/docs/design/queue-backfill.md

use std::collections::{BTreeMap, BTreeSet};

/// How many passes after its held host emptied the big job may take to be placed there: the
/// pass that reads the host's empty listing, and two more for a heartbeat that races it.
pub const BOUND_PASSES: u64 = 3;

/// What the job service showed after one pass while every host was busy.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Tick {
    /// The server's count of passes when it was read.
    pub pass: u64,
    /// The host the big job was placed on, if it was.
    pub big_host: Option<String>,
    /// How many small jobs were placed on each host (hosts with none left out).
    pub smalls_by_host: BTreeMap<String, u32>,
}

/// The host the big job holds, judged from `ticks`, the passes read while every one of
/// `hosts` was too busy for it: in every tick the big job is still queued and at least one
/// small job is placed, and exactly one host took no small job in any tick.
///
/// # Errors
///
/// What the first tick that broke it showed, or why no single host was held.
pub fn held_host(hosts: &[String], ticks: &[Tick]) -> Result<String, String> {
    if ticks.is_empty() {
        return Err("no pass of the server was read".to_owned());
    }
    let mut took_smalls = BTreeSet::new();
    for tick in ticks {
        if let Some(host) = &tick.big_host {
            return Err(format!(
                "pass {}: the big job was placed on {host}, which had no room for it",
                tick.pass
            ));
        }
        let placed: u32 = tick.smalls_by_host.values().sum();
        if placed == 0 {
            return Err(format!(
                "pass {}: no small job was placed while the big job waited, though the hosts had room for them: the waiting job closed every host to the queue behind it",
                tick.pass
            ));
        }
        took_smalls.extend(tick.smalls_by_host.keys().cloned());
    }
    let held: Vec<&String> = hosts.iter().filter(|h| !took_smalls.contains(*h)).collect();
    match held.as_slice() {
        [one] => Ok((*one).clone()),
        [] => Err(format!(
            "small jobs were placed on every host ({}), so none was held for the big job",
            hosts.join(", ")
        )),
        many => Err(format!(
            "{} hosts took no small job ({}): the big job holds one host, the others take the queue behind it",
            many.len(),
            many.iter()
                .map(|h| h.as_str())
                .collect::<Vec<_>>()
                .join(", ")
        )),
    }
}

/// Where and when the big job was first seen placed, once its held host had emptied.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Started {
    /// The host it was placed on.
    pub host: String,
    /// The server's count of passes when it was seen placed.
    pub pass: u64,
}

/// Whether the big job kept its bound: placed on `held` within [`BOUND_PASSES`] of
/// `freed_pass` (the server's count of passes when the held host's empty listing was
/// answered), and no small job (`ahead`, those on `held` placed before it) took that host
/// first.
///
/// # Errors
///
/// What broke it.
pub fn bound_kept(
    held: &str,
    freed_pass: u64,
    started: Option<&Started>,
    ahead: &[String],
) -> Result<(), String> {
    let Some(started) = started else {
        return Err(format!(
            "the big job was still queued {BOUND_PASSES} passes after {held}, the host it held, emptied"
        ));
    };
    if started.host != held {
        return Err(format!(
            "the big job was placed on {}, not on {held}, the host it held",
            started.host
        ));
    }
    if started.pass > freed_pass + BOUND_PASSES {
        return Err(format!(
            "the big job was placed {} passes after {held} emptied, more than {BOUND_PASSES}",
            started.pass - freed_pass
        ));
    }
    if !ahead.is_empty() {
        return Err(format!(
            "small jobs were placed on {held} before the big job it was held for: {}",
            ahead.join(", ")
        ));
    }
    Ok(())
}
