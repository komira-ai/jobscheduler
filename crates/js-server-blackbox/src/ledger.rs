//! The ledger of placements: every job the server starts on a stand-in host, judged at the
//! moment its start is seen, with what is already running there, against the bounds of
//! [`crate::profile`].
//!
//! Only the jobs of a burst are judged ([`Phase::Burst`]): the runs that teach a class are
//! booked by a class the server does not know yet, which no bound speaks of. A job leaves the
//! ledger when its stand-in reports it ended, never before: the server frees a job only once it
//! reads that report, so the ledger never holds less than the server does.

use std::collections::BTreeMap;

use crate::profile::{
    COMPILE_PEAK_MEAN_MILLIS, Class, GIB, HOSTS, JobName, Phase, compile_cpu_ceiling,
    cpu_capacity_millis, link_memory_ceiling, link_memory_floor, schedulable_bytes, young_per_host,
};

/// How far ahead of a placement the CPU its host is expected to use is projected, in seconds:
/// the server's curves look 128 seconds ahead.
pub const AHEAD_SECS: u64 = 128;

/// What the server booked a job: the `booked` of its start.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Booked {
    /// Thousandths of a core.
    pub cpu_millis: u64,
    /// Bytes of memory.
    pub memory_bytes: u64,
}

/// A job running on a host.
#[derive(Debug, Clone)]
struct Live {
    host: String,
    name: JobName,
    start_ms: u64,
}

/// The jobs running on each host, as the stand-in agents were told to start them.
#[derive(Debug, Default)]
pub struct Ledger {
    live: BTreeMap<String, Live>,
    placed: u64,
    judged: u64,
}

impl Ledger {
    /// An empty ledger.
    #[must_use]
    pub fn new() -> Self {
        Self::default()
    }

    /// The server started the job `id` on `host` at `at_ms` (the driver's clock), booked
    /// `booked`. The job is added, and a job of a burst is judged with what runs beside it:
    ///
    /// - a job of the heavy-tail class is booked at most [`compile_cpu_ceiling`] of CPU;
    /// - a job of the bimodal class is booked at least [`link_memory_floor`] and at most
    ///   [`link_memory_ceiling`] of memory;
    /// - the host holds at most [`young_per_host`] jobs of the young class;
    /// - the memory the burst's jobs on the host hold, each its run's peak, is at most
    ///   [`schedulable_bytes`];
    /// - the CPU the burst's jobs on the host are expected to use, second by second for
    ///   [`AHEAD_SECS`], is at most [`cpu_capacity_millis`] and one heavy-tail peak
    ///   ([`COMPILE_PEAK_MEAN_MILLIS`], the server's slots being two seconds long).
    ///
    /// # Errors
    ///
    /// One line naming the job, the host and the first bound it broke; also for a job this test
    /// did not submit, a host it does not play, and a job started while it runs.
    pub fn place(
        &mut self,
        host: &str,
        id: &str,
        at_ms: u64,
        booked: Booked,
    ) -> Result<(), String> {
        let name = JobName::parse(id).ok_or_else(|| {
            format!("{host} was told to start {id}, a job this test did not submit")
        })?;
        if !HOSTS.contains(&host) {
            return Err(format!(
                "{id} was started on {host}, a host this test does not play"
            ));
        }
        if let Some(running) = self.live.get(id) {
            return Err(format!(
                "{id} was started on {host} while it runs on {}",
                running.host
            ));
        }
        let live = Live {
            host: host.to_owned(),
            name,
            start_ms: at_ms,
        };
        self.live.insert(id.to_owned(), live);
        self.placed += 1;
        if name.phase != Phase::Burst {
            return Ok(());
        }
        self.judged += 1;
        judge_booking(&name, booked).map_err(|why| format!("{id} on {host}: {why}"))?;
        self.judge_host(host, at_ms)
            .map_err(|why| format!("{host}, once {id} was placed: {why}"))
    }

    /// The burst's jobs on `host` at `at_ms`, held to the host's bounds.
    fn judge_host(&self, host: &str, at_ms: u64) -> Result<(), String> {
        let here: Vec<&Live> = self
            .live
            .values()
            .filter(|live| live.host == host && live.name.phase == Phase::Burst)
            .collect();
        let young = here
            .iter()
            .filter(|live| live.name.class == Class::Young)
            .count() as u64;
        if young > young_per_host() {
            return Err(format!(
                "it holds {young} young jobs of one class, above the {} whose long runs fit its memory",
                young_per_host()
            ));
        }
        let held: u64 = here
            .iter()
            .map(|live| live.name.script().peak_memory_bytes())
            .sum();
        if held > schedulable_bytes() {
            return Err(format!(
                "its jobs hold {} of memory at their peaks, above the {} it may book ({} jobs)",
                gib(held),
                gib(schedulable_bytes()),
                here.len()
            ));
        }
        let (second, demand) = peak_demand(&here, at_ms);
        let limit = cpu_capacity_millis() + COMPILE_PEAK_MEAN_MILLIS;
        if demand > limit {
            return Err(format!(
                "its jobs are expected to use {demand} millicores {second} s on, above its cores times the slack and one peak ({limit})"
            ));
        }
        Ok(())
    }

    /// The job `id` ended on its host; whether the ledger held it.
    pub fn end(&mut self, id: &str) -> bool {
        self.live.remove(id).is_some()
    }

    /// How many starts the ledger was told of.
    #[must_use]
    pub fn placed(&self) -> u64 {
        self.placed
    }

    /// How many of those starts were judged (the jobs of a burst).
    #[must_use]
    pub fn judged(&self) -> u64 {
        self.judged
    }

    /// How many jobs run on `host`.
    #[must_use]
    pub fn on(&self, host: &str) -> usize {
        self.live.values().filter(|live| live.host == host).count()
    }

    /// How many jobs run, on every host.
    #[must_use]
    pub fn running(&self) -> usize {
        self.live.len()
    }
}

/// A burst job's booking against its class's bounds.
fn judge_booking(name: &JobName, booked: Booked) -> Result<(), String> {
    match name.class {
        Class::Compile if booked.cpu_millis > compile_cpu_ceiling() => Err(format!(
            "booked {} millicores, above the {} the heavy-tail class's runs average at most: its peaks were booked",
            booked.cpu_millis,
            compile_cpu_ceiling()
        )),
        Class::Link if booked.memory_bytes < link_memory_floor() => Err(format!(
            "booked {} of memory, below the {} the bimodal class's heavy runs hold",
            gib(booked.memory_bytes),
            gib(link_memory_floor())
        )),
        Class::Link if booked.memory_bytes > link_memory_ceiling() => Err(format!(
            "booked {} of memory, above the {} of the bimodal class's largest run with its margin",
            gib(booked.memory_bytes),
            gib(link_memory_ceiling())
        )),
        _ => Ok(()),
    }
}

/// The second, after `at_ms`, at which `jobs` are expected to use the most CPU, and that CPU in
/// thousandths of a core.
fn peak_demand(jobs: &[&Live], at_ms: u64) -> (u64, u64) {
    (0..=AHEAD_SECS)
        .map(|ahead| {
            let then = at_ms + ahead * 1000;
            let used = jobs
                .iter()
                .map(|live| {
                    let second = then.saturating_sub(live.start_ms) / 1000;
                    live.name.expected_cpu_millis(second)
                })
                .sum::<u64>();
            (ahead, used)
        })
        .fold((0, 0), |most, now| if now.1 > most.1 { now } else { most })
}

/// `bytes` in GiB, to two places.
fn gib(bytes: u64) -> String {
    let hundredths = bytes * 100 / GIB;
    format!("{}.{:02} GiB", hundredths / 100, hundredths % 100)
}

/// What the restart test reads before the server stops and at its first readiness after: how
/// many classes book a curve, and one class's booking.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Reading {
    /// `js_curve_classes{state="curve"}`.
    pub curve_classes: u64,
    /// The booking of a job of the probed class.
    pub booking: Booked,
}

/// Whether a restart kept what the server books by: the reading at its first readiness equals
/// the one before it stopped.
///
/// # Errors
///
/// One line saying what changed.
pub fn kept_across(before: Reading, after: Reading) -> Result<(), String> {
    if after.curve_classes != before.curve_classes {
        return Err(format!(
            "{} classes booked a curve before the restart and {} at its first readiness",
            before.curve_classes, after.curve_classes
        ));
    }
    if after.booking != before.booking {
        return Err(format!(
            "the probed class was booked {} millicores and {} before the restart, and {} millicores and {} at its first readiness",
            before.booking.cpu_millis,
            gib(before.booking.memory_bytes),
            after.booking.cpu_millis,
            gib(after.booking.memory_bytes)
        ));
    }
    Ok(())
}
