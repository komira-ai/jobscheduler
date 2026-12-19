//! Why a host was not given a queued job: what the walk over the queue learns of the
//! scheduler's refusals ([`js_sched::Scheduler::take_refusals`]) and what it says of them.
//!
//! After each placement round of the walk the engine takes the refusals of that round, which
//! are those of the one job just offered, and logs each at debug level with the job, the host,
//! the kind and the figures. It also keeps, per host and kind, how many refusals there were
//! and the figures of the latest, so the pass can say at debug level, once per host, why the
//! host was not filled, and count each refusal by kind in the server's metrics
//! ([`crate::engine::jobs::PassMetrics::refused`]). At info level the pass says one line
//! whatever the number of hosts: the count of each reason, over all hosts and per host. The
//! book holds a few entries per host, whatever the number of jobs.
//!
//! A host refused as `memory-curve` also gets an info line of its own, so the default log level
//! shows what filled its memory charge: the latest such refusal's figures (`counted + new >
//! limit`) and the terms of the charge at the slot it names ([`super::memory_terms`]): the
//! jobs' charge, the leases, the residual, the host's reading and the jobs and classes charged
//! the most. A host refused as `cpu-curve` gets one too, with the figures of the latest such
//! refusal: the sum counted at the first point of the job's curve that does not fit, the job's own
//! figure there, the limit, the offset in seconds at which the sum is largest over that point and
//! the readings' correction in it
//! (`counted 84000m + new 12000m > limit 88000m s=40.250s correction=-6000m`,
//! [`js_sched::CurveTerms`]).
//! A pass says each for a host at most once in [`TERMS_EVERY_MS`] of farm time, the first pass
//! that refuses the host after that long saying it again, so a stretch of refusals shows its terms
//! about once a minute per host rather than at every pass.
//!
//! A host the walk's own ledger ([`crate::room::Room`]) finds full by the memory its
//! allocations book is refused before the scheduler sees it, and is booked the same way as a
//! `booked-memory` refusal with the ledger's figures ([`crate::room::Room::memory_refusal`]).
//! A host that books its jobs' open files (a Mac) and whose allocations' charges leave no room
//! for a job's is refused the same way, as `booked-open-files`, with the open files counted,
//! the job's charge and the host's open-file budget
//! ([`crate::room::Room::open_files_refusal`]).
//!
//! A host whose agent reports down a mount provider that a job names
//! ([`crate::engine::jobs::OpenHost::providers_down`]), and that could run the job but for it,
//! is refused by the walk before the scheduler sees it, and is booked as `provider-down`
//! ([`PROVIDER_DOWN`]) with the providers down there that the job names, said on the host's line
//! of the pass and counted in the metrics as the scheduler's kinds are.
//!
//! A host whose memory the walk judges but whose agent's last hello said no swap takes what its
//! jobs hold beyond their memory charge ([`super::memory_room`]) is refused every queued job by
//! the walk before the scheduler sees it, and is booked as `memory-no-swap` ([`MEMORY_NO_SWAP`])
//! with the swap facts the hello stated, said on the host's line of the pass and counted in the
//! metrics as the scheduler's kinds are.
//!
//! A host that fails the scheduler's other checks (a lease cap, a request larger than the
//! host, a host that must be empty) is refused with no kind: the scheduler does not say which
//! of those held, so it is not counted here.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;

use js_jobs::JobId;
use js_sched::{CurveTerms, HostRefusal, Refusal, RefusalKind};
use js_types::HostId;
use js_types::sched::{FarmTime, WorkerId};
use tracing::{debug, info, warn};

use super::Engine;
use super::jobs::PassMetrics;
use super::memory_terms::MemoryTerms;
use crate::map;

/// The reason a host refused a queued job for a mount provider down there that the job names,
/// as the pass's line and the metrics spell it.
const PROVIDER_DOWN: &str = "provider-down";

/// The reason a host whose memory the walk judges refused a queued job because its agent reported
/// no swap behind its jobs' memory charge, as the pass's line and the metrics spell it.
const MEMORY_NO_SWAP: &str = "memory-no-swap";

/// The least farm time, in milliseconds, between two info lines of one host's `memory-curve`
/// terms, or of its `cpu-curve` figures: a pass says them for a host refused as that kind when no
/// pass has said them for it in this long.
pub(super) const TERMS_EVERY_MS: u64 = 60_000;

/// The kinds whose refusals of a host get an info line of their own, at most once in
/// [`TERMS_EVERY_MS`] per host and kind.
const SAID_KINDS: [RefusalKind; 2] = [RefusalKind::CpuCurve, RefusalKind::MemoryCurve];

/// How often a host refused jobs for a provider down, the latest job and the providers down
/// there that it named.
type DownTally = (u64, JobId, BTreeSet<String>);

/// How often a host refused jobs for want of swap ([`MEMORY_NO_SWAP`]), the latest job and the
/// swap facts its hello stated.
type NoSwapTally = (u64, JobId, String);

/// How often a host refused for one kind in a walk, and the latest of them, with what filled
/// the host's memory charge when the latest is a `memory-curve` refusal.
#[derive(Debug, Clone)]
struct Tally {
    count: u64,
    job: JobId,
    latest: Refusal,
    memory: Option<MemoryTerms>,
}

/// The latest refusal of a host for a kind: its job, its figures and, for `memory-curve`, what
/// filled the host's memory charge at the slot it names.
type Latest = (JobId, Refusal, Option<MemoryTerms>);

/// The refusals of a walk, per host and kind, until the pass takes them.
#[derive(Debug, Default)]
pub(crate) struct Book {
    hosts: BTreeMap<WorkerId, BTreeMap<RefusalKind, Tally>>,
    /// The hosts refused jobs for a provider down ([`PROVIDER_DOWN`]).
    down: BTreeMap<HostId, DownTally>,
    /// The hosts refused jobs for want of swap ([`MEMORY_NO_SWAP`]).
    no_swap: BTreeMap<HostId, NoSwapTally>,
    dropped: u64,
    /// When a pass last said each host's `memory-curve` terms and `cpu-curve` figures at info
    /// ([`SAID_KINDS`]): kept across passes, so they are said at most once in
    /// [`TERMS_EVERY_MS`].
    said: BTreeMap<(WorkerId, RefusalKind), FarmTime>,
}

/// What the book held when the pass took it.
#[derive(Debug, Default, PartialEq, Eq)]
pub struct Refused {
    /// Per host, per kind: the refusals and the latest one's job and figures.
    hosts: BTreeMap<HostId, BTreeMap<RefusalKind, (u64, Latest)>>,
    /// Per host: the refusals for a provider down ([`PROVIDER_DOWN`]), the latest one's job and
    /// the providers down there that it named.
    down: BTreeMap<HostId, DownTally>,
    /// Per host: the refusals for want of swap ([`MEMORY_NO_SWAP`]), the latest one's job and the
    /// swap facts the host's hello stated.
    no_swap: BTreeMap<HostId, NoSwapTally>,
    /// Refusals the scheduler's buffer could not keep.
    dropped: u64,
    /// The hosts and kinds ([`SAID_KINDS`]) whose latest refusal this pass says at info.
    due: BTreeSet<(HostId, RefusalKind)>,
}

impl Engine {
    /// Takes the refusals of the round just run for `job`, logs each and adds it to the book:
    /// the host and kind of each, for the shadow of the curve mode to judge the round by.
    pub(super) fn book_refusals(&mut self, job: &JobId) -> Vec<(WorkerId, RefusalKind)> {
        let taken = self.sched.take_refusals();
        self.refused.dropped = self.refused.dropped.saturating_add(taken.dropped);
        let mut kinds = Vec::with_capacity(taken.kept.len());
        for HostRefusal { worker, refusal } in taken.kept {
            kinds.push((worker.clone(), refusal.kind));
            self.book_refusal(job, worker, refusal);
        }
        kinds
    }

    /// Logs that `worker` refused `job` for `refusal` and adds it to the book.
    pub(super) fn book_refusal(&mut self, job: &JobId, worker: WorkerId, refusal: Refusal) {
        self.book_memory_refusal(job, worker, refusal, None);
    }

    /// [`Engine::book_refusal`], with `memory` what filled the host's memory charge at the slot
    /// a `memory-curve` refusal names ([`super::memory_terms`]): the debug line and the pass's
    /// line say it after the refusal's figures.
    pub(super) fn book_memory_refusal(
        &mut self,
        job: &JobId,
        worker: WorkerId,
        refusal: Refusal,
        memory: Option<MemoryTerms>,
    ) {
        debug!(
            job = %job,
            host = %worker,
            reason = refusal.kind.as_str(),
            detail = %detail(&refusal, memory.as_ref()),
            "a host refused a queued job"
        );
        let tallies = self.refused.hosts.entry(worker).or_default();
        let tally = tallies.entry(refusal.kind).or_insert_with(|| Tally {
            count: 0,
            job: job.clone(),
            latest: refusal,
            memory: None,
        });
        tally.count = tally.count.saturating_add(1);
        tally.job = job.clone();
        tally.latest = refusal;
        tally.memory = memory;
    }

    /// Logs that `host` was refused `job` because the providers `named`, which the job names,
    /// are down there, and adds it to the book.
    pub(super) fn book_provider_down(
        &mut self,
        job: &JobId,
        host: &HostId,
        named: BTreeSet<String>,
    ) {
        let names = joined(&named);
        debug!(
            job = %job,
            host = %host,
            reason = PROVIDER_DOWN,
            detail = %format!("{names} down on the host"),
            "a host refused a queued job"
        );
        let tally = (self.refused.down.entry(host.clone()))
            .or_insert_with(|| (0, job.clone(), BTreeSet::new()));
        *tally = (tally.0.saturating_add(1), job.clone(), named);
    }

    /// Logs that `host` was refused `job` because its agent's last hello said no swap takes what
    /// its jobs hold beyond their memory charge, `facts` being the swap facts it stated, and adds
    /// it to the book.
    pub(super) fn book_no_swap(&mut self, job: &JobId, host: &HostId, facts: String) {
        debug!(
            job = %job,
            host = %host,
            reason = MEMORY_NO_SWAP,
            detail = %no_swap_detail(&facts),
            "a host refused a queued job"
        );
        let tally = (self.refused.no_swap.entry(host.clone()))
            .or_insert_with(|| (0, job.clone(), String::new()));
        *tally = (tally.0.saturating_add(1), job.clone(), facts);
    }

    /// Forgets when `worker`'s `memory-curve` terms and `cpu-curve` figures were last said: its
    /// host is gone, and a host that comes back under its name has them said at its first
    /// refusal.
    pub(super) fn forget_terms_said(&mut self, worker: &WorkerId) {
        self.refused.said.retain(|(said, _), _| said != worker);
    }

    /// The refusals the walks since the last call booked, emptying the book, with the hosts
    /// refused as `memory-curve` or `cpu-curve` whose figures are due at info at the engine's time
    /// ([`TERMS_EVERY_MS`]).
    pub fn take_refused(&mut self) -> Refused {
        let now = self.now;
        let mut book = std::mem::take(&mut self.refused);
        let mut said = std::mem::take(&mut book.said);
        let mut due: Vec<(WorkerId, RefusalKind)> = Vec::new();
        for kind in SAID_KINDS {
            let refused = book.hosts.iter();
            let refused = refused.filter(|(_, kinds)| kinds.contains_key(&kind));
            for (worker, _) in refused {
                let last = said.get(&(worker.clone(), kind)).map(|at| at.as_millis());
                let since = last.map(|last| now.as_millis().saturating_sub(last));
                if since.is_none_or(|since| since >= TERMS_EVERY_MS) {
                    due.push((worker.clone(), kind));
                }
            }
        }
        for key in &due {
            said.insert(key.clone(), now);
        }
        self.refused.said = said;
        // Every worker of the engine is a host's (`map::worker`), so each name is a host id.
        let due = due.iter();
        let due =
            due.filter_map(|(worker, kind)| map::host_id(worker).ok().map(|host| (host, *kind)));
        let due = due.collect();
        let hosts = book.hosts.into_iter().filter_map(|(worker, kinds)| {
            let kinds = kinds
                .into_iter()
                .map(|(kind, t)| (kind, (t.count, (t.job, t.latest, t.memory))))
                .collect();
            map::host_id(&worker).ok().map(|host| (host, kinds))
        });
        Refused {
            hosts: hosts.collect(),
            down: book.down,
            no_swap: book.no_swap,
            dropped: book.dropped,
            due,
        }
    }
}

impl Refused {
    /// Whether no host refused a job.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.hosts.is_empty() & self.down.is_empty() & self.no_swap.is_empty() & (self.dropped == 0)
    }

    /// The refusals counted for `host` for want of swap ([`MEMORY_NO_SWAP`]), with the latest
    /// one's job and the swap facts the host's hello stated.
    #[cfg(test)]
    pub(super) fn no_swap(&self, host: &HostId) -> Option<&NoSwapTally> {
        self.no_swap.get(host)
    }

    /// The refusals counted for `host` and `kind`.
    #[must_use]
    pub fn count(&self, host: &HostId, kind: RefusalKind) -> u64 {
        self.hosts
            .get(host)
            .and_then(|kinds| kinds.get(&kind))
            .map_or(0, |(count, _)| *count)
    }

    /// The job and figures of the latest refusal of `host` for `kind`.
    #[must_use]
    pub fn latest(&self, host: &HostId, kind: RefusalKind) -> Option<(&JobId, &Refusal)> {
        let (_, (job, latest, _)) = self.hosts.get(host)?.get(&kind)?;
        Some((job, latest))
    }

    /// What filled `host`'s memory charge at the slot its latest `memory-curve` refusal names.
    #[cfg(test)]
    pub(super) fn memory_terms(&self, host: &HostId) -> Option<&MemoryTerms> {
        let (_, (_, _, memory)) = self.hosts.get(host)?.get(&RefusalKind::MemoryCurve)?;
        memory.as_ref()
    }

    /// Tells `metrics` each refusal by host and kind, logs one debug line per host (its count
    /// for each kind, with the job and the figures of the latest refusal of that kind, and last
    /// its count for a provider down ([`PROVIDER_DOWN`]), with the latest job and the providers
    /// down there that it named, then its count for want of swap ([`MEMORY_NO_SWAP`]), with the
    /// latest job and the swap facts its hello stated), then one info line for each host whose
    /// `memory-curve` terms or `cpu-curve` figures are due ([`TERMS_EVERY_MS`],
    /// [`Refused::announce_terms`]),
    /// and then, when any host refused, one info line for the whole pass ([`summary`]): how many
    /// hosts refused, the count of each reason over them, and each host's count of each reason.
    pub fn announce(&self, metrics: &dyn PassMetrics) {
        let hosts = self.hosts.keys().chain(self.down.keys());
        let hosts: BTreeSet<&HostId> = hosts.chain(self.no_swap.keys()).collect();
        let mut tallies = Vec::with_capacity(hosts.len());
        for host in hosts {
            let mut said = Vec::new();
            let mut counts: Vec<(&'static str, u64)> = Vec::new();
            for (kind, (count, (job, latest, memory))) in self.hosts.get(host).into_iter().flatten()
            {
                for _ in 0..*count {
                    metrics.refused(host, kind.as_str());
                }
                let latest = detail(latest, memory.as_ref());
                let kind = kind.as_str();
                said.push(format!("{kind} x{count} (latest job {job}: {latest})"));
                counts.push((kind, *count));
            }
            if let Some((count, job, named)) = self.down.get(host) {
                for _ in 0..*count {
                    metrics.refused(host, PROVIDER_DOWN);
                }
                let names = joined(named);
                said.push(format!(
                    "{PROVIDER_DOWN} x{count} (latest job {job}: {names} down on the host)"
                ));
                counts.push((PROVIDER_DOWN, *count));
            }
            if let Some((count, job, facts)) = self.no_swap.get(host) {
                for _ in 0..*count {
                    metrics.refused(host, MEMORY_NO_SWAP);
                }
                let detail = no_swap_detail(facts);
                said.push(format!(
                    "{MEMORY_NO_SWAP} x{count} (latest job {job}: {detail})"
                ));
                counts.push((MEMORY_NO_SWAP, *count));
            }
            let said = said.join("; ");
            debug!(host = %host, refusals = %said, "a host refused queued jobs in this pass");
            tallies.push((host, counts));
        }
        self.announce_terms();
        if let Some((hosts, reasons, refusals)) = summary(&tallies) {
            info!(hosts, reasons = %reasons, refusals = %refusals, "queued jobs were refused in this pass");
        }
        if self.dropped > 0 {
            warn!(
                dropped = self.dropped,
                "refusals the scheduler could not keep were counted and not logged"
            );
        }
    }
}

impl Refused {
    /// Logs at info, for each host and kind of [`SAID_KINDS`] due ([`TERMS_EVERY_MS`]), how many
    /// jobs the host refused as that kind in the pass and the latest one's figures
    /// (`counted + new > limit`), then for `memory-curve` what filled its charge at the slot it
    /// names ([`MemoryTerms`]) and for `cpu-curve` the offset of the slot and the readings'
    /// correction there.
    fn announce_terms(&self) {
        let due = self.hosts.iter().flat_map(|(host, kinds)| {
            let due = SAID_KINDS.into_iter();
            let due = due.filter(|kind| self.due.contains(&(host.clone(), *kind)));
            due.filter_map(move |kind| kinds.get(&kind).map(|tally| (host, kind, tally)))
        });
        for (host, kind, (count, (job, latest, memory))) in due {
            let detail = detail(latest, memory.as_ref());
            match kind {
                RefusalKind::MemoryCurve => info!(
                    host = %host,
                    refused = count,
                    job = %job,
                    detail = %detail,
                    "a host refused queued jobs as memory-curve; what filled its memory charge"
                ),
                _ => info!(
                    host = %host,
                    refused = count,
                    job = %job,
                    detail = %detail,
                    "a host refused queued jobs as cpu-curve; what filled its CPU sum"
                ),
            }
        }
    }
}

/// The pass's info line of `tallies` (each host that refused, with its count of each reason in
/// the order its debug line says them): the number of hosts; the count of each reason over every
/// host, by the reason's name (`cpu x3, provider-down x1`); and each host's counts, by host
/// (`a: cpu x2; b: cpu x1, provider-down x1`). `None` when no host refused.
fn summary(tallies: &[(&HostId, Vec<(&'static str, u64)>)]) -> Option<(usize, String, String)> {
    if tallies.is_empty() {
        return None;
    }
    let mut reasons: BTreeMap<&'static str, u64> = BTreeMap::new();
    let mut hosts = Vec::with_capacity(tallies.len());
    for (host, counts) in tallies {
        let mut said = Vec::with_capacity(counts.len());
        for &(reason, count) in counts {
            let total = reasons.entry(reason).or_default();
            *total = total.saturating_add(count);
            said.push(format!("{reason} x{count}"));
        }
        hosts.push(format!("{host}: {}", said.join(", ")));
    }
    let reasons: Vec<String> = reasons
        .into_iter()
        .map(|(reason, count)| format!("{reason} x{count}"))
        .collect();
    Some((tallies.len(), reasons.join(", "), hosts.join("; ")))
}

/// What a `memory-no-swap` refusal says of a host whose hello stated the swap facts `facts`.
fn no_swap_detail(facts: &str) -> String {
    format!(
        "not schedulable for memory: its agent reported no swap to take what its jobs hold beyond their charge ({facts})"
    )
}

/// The names `named`, in order, joined by `, `.
fn joined(named: &BTreeSet<String>) -> String {
    let names: Vec<&str> = named.iter().map(String::as_str).collect();
    names.join(", ")
}

/// The figures of `refusal` ([`figures`]), then, for a `memory-curve` refusal, what filled the
/// host's memory charge at the slot it names (`memory`, [`MemoryTerms`]).
fn detail(refusal: &Refusal, memory: Option<&MemoryTerms>) -> String {
    let mut text = figures(refusal);
    if let Some(memory) = memory {
        let _ = write!(text, "{memory}");
    }
    text
}

/// The figures of a refusal: `counted + new > limit`, with the unit of its kind; for CPU, the
/// load the host's fresh reading measured, or that it had none and was charged by bookings; for
/// `cpu-curve`, after them, the offset `s` in seconds, to the millisecond, at which the sum was
/// largest over the first point of the job's curve that did not fit, and the readings' correction
/// in the sum there, signed (`s=40.250s correction=-6000m`, [`js_sched::CurveTerms`]): `counted`
/// is the sum at `s`, `new` the job's figure at the point.
fn figures(refusal: &Refusal) -> String {
    let (unit, scale) = match refusal.kind {
        RefusalKind::Cpu | RefusalKind::CpuCurve => ("m", 1),
        RefusalKind::PredictedMemory | RefusalKind::BookedMemory | RefusalKind::MemoryCurve => {
            ("MiB", 1 << 20)
        }
        RefusalKind::ColdCap => ("cold", 1),
        RefusalKind::BookedOpenFiles => (" files", 1),
    };
    let (counted, new, limit) = (
        refusal.counted / scale,
        refusal.new / scale,
        refusal.limit / scale,
    );
    let mut text = format!("counted {counted}{unit} + new {new}{unit} > limit {limit}{unit}");
    match (refusal.kind, refusal.measured_cpu_millis) {
        (RefusalKind::Cpu, Some(measured)) => {
            let _ = write!(text, " (measured {measured}m)");
        }
        (RefusalKind::Cpu, None) => text.push_str(" (no fresh load reading: charged by bookings)"),
        _ => {}
    }
    if let (RefusalKind::CpuCurve, Some(terms)) = (refusal.kind, refusal.terms) {
        let CurveTerms {
            offset_ms,
            correction,
        } = terms;
        let (secs, millis) = (offset_ms / 1_000, offset_ms % 1_000);
        let _ = write!(text, " s={secs}.{millis:03}s correction={correction:+}m");
    }
    text
}

#[cfg(test)]
#[path = "refusals_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "refusals_memory_tests.rs"]
mod memory_tests;
