//! The judge of the `recorded` test: what the played runs really held on each host, second by
//! second, wherever the server placed them, against the memory the host has.
//!
//! The stand-ins tell [`Placements`] of every start and every end of a job as they see it, on
//! the part's clock (milliseconds after the opening). At the close, [`judge`] walks each host
//! second by second: the memory the host holds is the sum, over the runs it was running then, of
//! what each run's recorded series says it held at its age ([`Measured::memory_at`]), so a run
//! placed by the server holds there what it held on the farm. A server that books runs below
//! what they hold (as in the burst the part was cut around, where new targets were booked their
//! kind's curve and held several times more) packs a host past its memory; one that books them
//! as they hold does not.
//!
//! The test fails when:
//!
//! - a host holds more than its memory and its swap together at any second (it thrashes);
//! - a host holds more than its memory for more than [`Limits::over_secs`] seconds in all;
//! - fewer runs were started by the close than [`Limits::started_percent`] of those the farm
//!   had started by then: a server that places nothing overfills nothing.

use std::collections::BTreeMap;

use crate::measured::Measured;
use crate::profile::GIB;
use crate::recorded::{Host, Plan};

/// What the judge allows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    /// The seconds, in all, a host may hold more than its memory.
    pub over_secs: u64,
    /// The share of the runs the farm had started by the close that the server must have
    /// started by then, in percent.
    pub started_percent: u64,
}

/// What the `recorded` test allows: a host may stand above its memory for half a minute in
/// all, as the memory a run holds jumps between its series' points (the server reads it a beat
/// later), and the server must have started nine in ten of the runs the farm had started by the
/// close, the farm having packed its hosts past their memory to start them.
pub const LIMITS: Limits = Limits {
    over_secs: 30,
    started_percent: 90,
};

/// One start of a job on a host, on the part's clock.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Span {
    start_ms: u64,
    end_ms: Option<u64>,
}

/// Every start and end of the part's jobs, by host, as the stand-ins saw them.
#[derive(Debug, Default)]
pub struct Placements {
    /// Each job's starts, by host and job, in order.
    spans: BTreeMap<String, BTreeMap<String, Vec<Span>>>,
}

impl Placements {
    /// None yet.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// The server started the job `id` on `host` at `at_ms`.
    ///
    /// # Errors
    ///
    /// One line when the job is running already, on that host or another.
    pub fn start(&mut self, host: &str, id: &str, at_ms: u64) -> Result<(), String> {
        let running = self.spans.iter().find(|(_, jobs)| {
            jobs.get(id)
                .and_then(|spans| spans.last())
                .is_some_and(|span| span.end_ms.is_none())
        });
        if let Some((on, _)) = running {
            return Err(format!("{id} was started on {host} while it runs on {on}"));
        }
        let spans = self
            .spans
            .entry(host.to_owned())
            .or_default()
            .entry(id.to_owned())
            .or_default();
        spans.push(Span {
            start_ms: at_ms,
            end_ms: None,
        });
        Ok(())
    }

    /// The job `id` ended on `host` at `at_ms`; whether it was running there.
    pub fn end(&mut self, host: &str, id: &str, at_ms: u64) -> bool {
        let span = self
            .spans
            .get_mut(host)
            .and_then(|jobs| jobs.get_mut(id))
            .and_then(|spans| spans.last_mut())
            .filter(|span| span.end_ms.is_none());
        match span {
            Some(span) => {
                span.end_ms = Some(at_ms);
                true
            }
            None => false,
        }
    }

    /// How many jobs were started before `until_ms`, each counted once, on any host.
    #[must_use]
    pub fn started_by(&self, until_ms: u64) -> usize {
        let mut ids: Vec<&String> = self
            .spans
            .values()
            .flat_map(|jobs| jobs.iter())
            .filter(|(_, spans)| spans.iter().any(|span| span.start_ms < until_ms))
            .map(|(id, _)| id)
            .collect();
        ids.sort();
        ids.dedup();
        ids.len()
    }
}

/// What a host held over the part.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Held {
    /// The host's name.
    pub host: String,
    /// The seconds it held more than its memory.
    pub over_secs: u64,
    /// The most it held, in bytes.
    pub most_bytes: u64,
}

/// What every host held over the first `until_ms` of the part, the jobs placed as
/// `placements` says and each holding what `plan` says its run held, held to `limits`.
///
/// # Errors
///
/// One line saying which host held too much and when, or how few runs were started.
pub fn judge(
    plan: &Plan,
    placements: &Placements,
    until_ms: u64,
    limits: Limits,
) -> Result<Vec<Held>, String> {
    let mut report = Vec::new();
    for host in &plan.hosts {
        let held = held_on(plan, host, placements, until_ms)?;
        if held.over_secs > limits.over_secs {
            return Err(format!(
                "{} held more than its {} of memory for {} s, above the {} s allowed: the server booked its jobs below what they hold (at most {})",
                host.name,
                gib(host.memory_bytes),
                held.over_secs,
                limits.over_secs,
                gib(held.most_bytes)
            ));
        }
        report.push(held);
    }
    let started = placements.started_by(until_ms);
    let farm = plan.farm_started_by(until_ms);
    if (started as u64) * 100 < farm as u64 * limits.started_percent {
        return Err(format!(
            "{started} of the part's runs were started by its close, fewer than {} % of the {farm} the farm had started by then",
            limits.started_percent
        ));
    }
    Ok(report)
}

/// What `host` held each second of the first `until_ms` of the part.
fn held_on(
    plan: &Plan,
    host: &Host,
    placements: &Placements,
    until_ms: u64,
) -> Result<Held, String> {
    let none = BTreeMap::new();
    let jobs = placements.spans.get(&host.name).unwrap_or(&none);
    let runs: Vec<(Measured, Span)> = jobs
        .iter()
        .filter_map(|(id, spans)| Some((plan.measured(id)?, spans)))
        .flat_map(|(measured, spans)| spans.iter().map(move |span| (measured.clone(), *span)))
        .collect();
    let mut held = Held {
        host: host.name.clone(),
        over_secs: 0,
        most_bytes: 0,
    };
    for second in 0..until_ms.div_ceil(1000) {
        let at = second * 1000;
        let bytes: u64 = runs
            .iter()
            .filter(|(_, span)| span.start_ms <= at && span.end_ms.is_none_or(|end| at < end))
            .map(|(measured, span)| measured.memory_at(at - span.start_ms))
            .sum();
        held.most_bytes = held.most_bytes.max(bytes);
        if bytes > host.memory_bytes + host.swap_bytes {
            return Err(format!(
                "{} held {} {second} s into the part, above its {} of memory and {} of swap together: it thrashes",
                host.name,
                gib(bytes),
                gib(host.memory_bytes),
                gib(host.swap_bytes)
            ));
        }
        if bytes > host.memory_bytes {
            held.over_secs += 1;
        }
    }
    Ok(held)
}

/// `bytes` in GiB, to two places.
#[must_use]
pub fn gib(bytes: u64) -> String {
    let hundredths = u128::from(bytes) * 100 / u128::from(GIB);
    format!("{}.{:02} GiB", hundredths / 100, hundredths % 100)
}
