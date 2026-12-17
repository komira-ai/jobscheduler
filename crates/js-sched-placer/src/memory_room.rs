//! Memory booked by each running job's charge at each slot ahead
//! (`docs/design/memory-over-time.md`, sections 2, 3 and 5, and `docs/design/memory-host-charge.md`): under `--placement-curves on`,
//! on the memory curve hosts (every host that books CPU by curve, unless `--memory-curve-hosts`
//! narrows them: [`crate::curves::MemoryCurveHosts`]) whose agent reports either a memory cap on
//! its jobs ([`js_caps::MEMORY_CAP_BYTES`]) at or below the host's memory or, on a Mac, whether
//! macOS's compressor and swap are active ([`js_caps::COMPRESSOR`]), a host's memory is judged
//! slot by slot by its jobs' memory charges, not by the sum of its jobs' flat memory bookings.
//!
//! A judged host is charged by the mean charge ([`super::memory_mean`]) when its last hello also
//! said that a swap takes what its jobs hold beyond their charge: swap of more than 0 bytes
//! ([`js_caps::SWAP_BYTES`]) with zswap on ([`js_caps::ZSWAP`]), or macOS's compressor and swap
//! active ([`js_caps::COMPRESSOR`] `true`). At each walk, each such host that the room holds to a
//! memory capacity and that has a reading has a charge, from its last reading however old: a
//! reading stands until a newer one comes, so a host whose agent is late (a thrashing host's agent
//! samples and sends slowly), or whose heartbeats bring no reading, is charged what it last showed
//! and never reads as room. The charge is `H(k) = L + R + sum_j b_j(k)` at each of the
//! [`js_sizing::MEMORY_SLOTS`] slots `k` ahead (64 of 2 s, then 55 of 32 s, then one from 1888 s
//! on: [`js_sizing::memory_slot_ms`], [`HostCharge`]):
//! - `b_j(k)`, what its live job `j` is charged over the rest of its life: the recency-weighted
//!   mean, by run over its class's kept runs that reached the job's age and were still running at
//!   the age it will be at slot `k`, of what each held there (the largest of the ages the slot
//!   covers), with its own fresh report carried ahead only by the share of those runs still
//!   running ([`super::memory_mean`] says how each term is read). There is no 90th percentile,
//!   margin, cap at the flat booking, class floor or report at every slot.
//! - `L`, the leases on the host that are not jobs (action leases and VMs), at the flat memory the
//!   scheduler charges them: its sum of every lease's flat memory and the VMs' booked memory, less
//!   the flat bookings of the host's jobs;
//! - `R`, what the reading showed beyond `L` and what the jobs that had started by the time it
//!   was taken hold in it, never below 0, carried to every slot.
//!
//! So `H(0)` is never below the reading. The reading is the memory the host holds: its non-file
//! memory (no page cache, and no reclaimable slab from an agent that leaves it out, as the kernel
//! takes both back before it kills anything) and its swap in use
//! ([`js_types::sched::usage::NodeLoad::host_swap_used_bytes`]) together. What the jobs pushed out
//! to swap has left the non-file memory and is still held, so a host whose jobs' slice sits at its
//! cap with the rest in swap is charged both, and a reading that falls because pages went to swap
//! leaves `R` where it was. An agent that does not send its swap in use is read at its non-file
//! memory alone.
//!
//! A queued job fits such a host when, at every slot, `H(k) + b(k)` is within the host's
//! schedulable memory, `b` being its own remaining row from age 0 ([`Engine::remaining_age0`]), the
//! row it is charged by once placed: the jobs on the host, each second by second over the rest of
//! its life, and the new job's own row fit the limit, and a job admitted never puts the host's
//! charge over the limit at a slot by the row it is then charged. The test is the same kind as the CPU curve's, slot by slot, so jobs whose peaks come
//! at different times share the host, and one that would meet the growth they still have to make,
//! at the slot they make it, does not ([`Engine::within_memory`]). A host it does not fit is
//! refused as `memory-curve` with the first slot over, and the refusal says what filled the
//! host's charge there ([`super::memory_terms`]). A job placed on it is added to the charge by the
//! same row, as the walks after charge it. Where the jobs then hold more than they
//! were charged, the jobs' slice (on a Mac, the whole host) gives their memory to zswap and swap
//! (on a Mac, to its compressor and swap files) and the jobs slow down; nothing of the
//! scheduler's ends a job for it.
//!
//! A judged host whose last hello said no such swap (no swap, zswap off or not reported, the
//! compressor or its swap inactive, or an agent of a release that reports neither) is not charged
//! at all: every queued job is refused there as `memory-no-swap`, with the swap facts the hello
//! stated ([`Engine::book_no_swap`]), whatever its reading. It is refused so until a hello says
//! otherwise; the facts are read from the host's last hello at each walk.
//!
//! On a judged host the room leaves the host's memory to this test
//! ([`crate::room::Room::judge_memory`]), and the store is handed its capacity with the memory
//! lifted ([`Engine::commit_capacity`]): as for the CPU of a curve host, what keeps two servers
//! from both booking a slot's room is the host's live allocations each placement carries
//! ([`js_jobs::Placement::seen`]). The scheduler is told that it does not judge such a host's
//! memory ([`js_sched::Scheduler::set_memory_judged`]): none of its memory tests of the job is made
//! there, the flat memory guard included. A Linux host is judged only when its agent reports a
//! memory cap on its jobs together at or below the host's memory ([`js_caps::MEMORY_CAP_BYTES`],
//! the js-agent package's `MemoryMax=` on `jobscheduler.slice`): the jobs together never take the
//! memory outside the slice, which holds the storage daemons' cache. A Mac has no such slice; it is
//! judged once its agent reports its compressor, on or off. A host that reports neither (a Linux
//! agent of an earlier release, a host without the package's slice, a Mac agent of a release before
//! the compressor fact), a judged host never read since the engine took it up, a host the settings
//! do not book for memory, and every host under `shadow` keep the flat test and the scheduler's
//! flat memory guard.
//! The cap and the compressor are read from the host's last hello at each walk. The stored booking
//! stays the flat one in every mode.
//!
//! Under `shadow` and `on` every other host the room holds to a memory capacity and whose reading
//! is at most [`FRESH_MS`] old has the mean charge computed the same way, for the memory shadow's
//! counts ([`super::memory_shadow`]) and the record of what each prediction met
//! ([`super::memory_held`]).

use std::collections::{BTreeMap, BTreeSet};

use js_caps::{COMPRESSOR, FLAG_SET, MEMORY_CAP_BYTES, SWAP_BYTES, ZSWAP};
use js_jobs::JobId;
use js_sched::{Refusal, RefusalKind};
use js_sizing::{Key, MemoryCurve};
use js_types::sched::{FarmTime, OperationId, WorkerId};
use js_types::{HostId, Shape};

use super::Engine;
use super::jobs_walker::Walker;
use super::memory_shadow::FRESH_MS;
use super::memory_terms::{MemoryTerms, Part};
use crate::map;
use crate::sizes::Curves;

/// A host's memory charge at each slot ahead at a walk, `H(k) = S(k) + L + R`, and the memory it
/// can book.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct HostCharge {
    /// `S(k)`: what its live jobs are charged as still to hold at each slot ahead, and the walk's
    /// placements on it from age 0.
    pub(super) jobs: Vec<u64>,
    /// `L`: its leases that are not jobs, at their flat memory.
    pub(super) leases: u64,
    /// `R`: what its reading showed beyond `L` and what the jobs it saw hold.
    pub(super) residual: u64,
    /// The memory the host can book: its schedulable memory.
    pub(super) limit: u64,
}

impl HostCharge {
    /// `H(k)`; a slot past the last reads the last.
    pub(super) fn held_at(&self, slot: usize) -> u64 {
        let last = self.jobs.len().saturating_sub(1);
        let jobs = self.jobs.get(slot.min(last)).copied().unwrap_or(0);
        jobs.saturating_add(self.leases)
            .saturating_add(self.residual)
    }

    /// The fullest slot of `H`: the most the host is charged as holding at once ahead.
    pub(super) fn peak(&self) -> u64 {
        let slots = 0..self.jobs.len().max(1);
        slots.map(|slot| self.held_at(slot)).max().unwrap_or(0)
    }

    /// Why a job charged `booking` at each slot does not fit the host: the first slot at which
    /// `H(k) + B(k)` is above the host's schedulable memory, as a `memory-curve` refusal of
    /// `H(k)`, `B(k)` and the limit. `None` when it fits at every slot.
    pub(super) fn first_over(&self, booking: &[u64]) -> Option<Refusal> {
        self.first_slot_over(booking)
            .map(|over| self.refusal_at(over))
    }

    /// The first slot at which a job charged `booking` at each slot does not fit the host, with
    /// the job's charge there.
    fn first_slot_over(&self, booking: &[u64]) -> Option<(usize, u64)> {
        let over = |(slot, new): &(usize, &u64)| {
            let total = self.held_at(*slot).checked_add(**new);
            let fits = total.is_some_and(|total| total <= self.limit);
            !fits
        };
        let first = booking.iter().enumerate().find(over);
        first.map(|(slot, new)| (slot, *new))
    }

    /// The `memory-curve` refusal of a job charged `new` at `slot`: `H(k)`, `B(k)` and the
    /// limit.
    fn refusal_at(&self, (slot, new): (usize, u64)) -> Refusal {
        Refusal {
            kind: RefusalKind::MemoryCurve,
            counted: self.held_at(slot),
            new,
            limit: self.limit,
            measured_cpu_millis: None,
            terms: None,
        }
    }

    /// Whether a job charged `booking` at each slot fits the host at every slot.
    pub(super) fn fits(&self, booking: &[u64]) -> bool {
        self.first_over(booking).is_none()
    }

    /// Adds a job charged `booking` at each slot to `S`.
    pub(super) fn add(&mut self, booking: &[u64]) {
        for (held, charge) in self.jobs.iter_mut().zip(booking) {
            *held = held.saturating_add(*charge);
        }
    }
}

/// What a running job's agent last reported it holds ([`Engine::jobs_memory_heard`]).
#[derive(Debug, Clone, PartialEq, Eq)]
struct HeldNow {
    /// The host whose beat reported it.
    host: HostId,
    /// When that beat was heard.
    at: FarmTime,
    /// What the job held, in bytes.
    bytes: u64,
}

/// What the memory charge keeps for the walk under way.
#[derive(Debug, Default)]
pub(super) struct RemainingBook {
    /// The memory curve each class charges for a flat booking, as the walk read it (`None`: the
    /// class books flat).
    curves: BTreeMap<(Key, u64), Option<MemoryCurve>>,
    /// What each running job's agent last reported it holds, by job: replaced for a host at
    /// each of its beats, and kept for the live jobs alone.
    held_now: BTreeMap<JobId, HeldNow>,
    /// The mean charge of each host of the walk the room holds to a memory capacity, that is not
    /// refused for want of swap (`no_swap`) and that has a reading: its last, however old, when
    /// the walk judges its memory, else a fresh one.
    pub(super) charges: BTreeMap<HostId, HostCharge>,
    /// The hosts whose memory the walk judges, as the scheduler names them: those it charges
    /// slot by slot and those it refuses for want of swap.
    judged: BTreeSet<WorkerId>,
    /// For each host of `charges`, the reading it is charged by and each of its jobs' part in `S`,
    /// the walk's placements on it included: what a `memory-curve` refusal of it says filled the
    /// charge ([`MemoryTerms`]).
    parts: BTreeMap<HostId, (u64, Vec<Part>)>,
    /// The hosts the walk would judge but whose last hello said no swap takes what their jobs
    /// hold beyond their charge, with the swap facts it stated ([`swap_facts`]): every queued job
    /// is refused there as `memory-no-swap`.
    no_swap: BTreeMap<HostId, String>,
}

impl RemainingBook {
    /// Keeps `part`, a job the walk places on `host` charged from age 0, beside the host's jobs.
    pub(super) fn placed(&mut self, host: &HostId, part: Part) {
        if let Some((_, parts)) = self.parts.get_mut(host) {
            parts.push(part);
        }
    }

    /// What `job`, a live job of `host` or one the walk placed there, is charged at each slot
    /// ahead in `host`'s charge; `None` when the host has no charge.
    pub(super) fn part_of(&self, host: &HostId, job: &JobId) -> Option<&[u64]> {
        let (_, parts) = self.parts.get(host)?;
        let part = parts.iter().find(|part| part.job == *job)?;
        Some(part.ahead.as_slice())
    }

    /// What filled `host`'s charge, `charge`, at `slot`, for a `memory-curve` refusal there.
    fn terms(&self, host: &HostId, charge: &HostCharge, slot: usize) -> MemoryTerms {
        let kept = self.parts.get(host);
        let (reading, parts) = kept.map_or((0, &[][..]), |(used, parts)| (*used, &parts[..]));
        let others = (charge.leases, charge.residual, reading);
        MemoryTerms::at(slot, parts, others)
    }
}

/// Whether a host's capabilities, as its agent's last hello reported them, say a swap takes what
/// its jobs hold beyond their charge: swap of more than 0 bytes ([`SWAP_BYTES`]) with zswap on
/// ([`ZSWAP`], [`FLAG_SET`]), or macOS's compressor and swap active ([`COMPRESSOR`],
/// [`FLAG_SET`]).
fn swap_backed(capabilities: &BTreeMap<String, String>) -> bool {
    let swap = capabilities.get(SWAP_BYTES);
    let swap = swap.and_then(|bytes| bytes.parse::<u64>().ok());
    let zswap = capabilities.get(ZSWAP).is_some_and(|on| on == FLAG_SET);
    let compressor = capabilities
        .get(COMPRESSOR)
        .is_some_and(|on| on == FLAG_SET);
    (swap.is_some_and(|bytes| bytes > 0) & zswap) | compressor
}

/// The swap facts a host's capabilities state, as a `memory-no-swap` refusal says them:
/// `swap-bytes=<bytes> zswap=<value> compressor=<value>`, `none` for each one its hello did not
/// state.
fn swap_facts(capabilities: &BTreeMap<String, String>) -> String {
    let fact = |key: &str| capabilities.get(key).map_or("none", String::as_str);
    format!(
        "{SWAP_BYTES}={} {ZSWAP}={} {COMPRESSOR}={}",
        fact(SWAP_BYTES),
        fact(ZSWAP),
        fact(COMPRESSOR)
    )
}

/// What a live job the reading saw is taken to hold in it, the figure the reading is netted of to
/// find what the host holds beyond its jobs (`R`): what the job reports holding by a fresh report,
/// else its charge now (`ahead`'s first slot).
pub(super) fn present_of(ahead: &[u64], now_held: Option<u64>) -> u64 {
    now_held.unwrap_or_else(|| ahead.first().copied().unwrap_or(0))
}

impl Engine {
    /// Whether the walk judges `host`'s memory: the mode is on, the settings book it for memory,
    /// it books CPU by curve, and its agent reports either a cap on its jobs' memory that the
    /// kernel holds them to ([`Engine::memory_capped`]) or macOS's compressor
    /// ([`Engine::reports_compressor`]).
    fn books_memory_by_curve(&self, host: &HostId) -> bool {
        let named = self.curve.memory_hosts.books(host) & self.curve.hosts.books(host);
        let reported = self.memory_capped(host) | self.reports_compressor(host);
        (self.curves == Curves::On) & named & reported
    }

    /// Whether `host`'s last hello reported a memory cap on its jobs together
    /// ([`MEMORY_CAP_BYTES`], a number of bytes) at or below the memory it offers: the share the
    /// engine books (`memory_schedulable_percent`) and the share that leaves for the system. That
    /// is the memory of the shape the engine was told of the host, which is the host's whole
    /// memory as its hello reported it, uncut: the engine cuts it to the percent itself, and the
    /// registry tells it that shape at a hello, at an adoption and for a host it knows by its
    /// row alone (`js_registry::Registry::told_shape_in`). A host that reports no cap, a value
    /// that is not a number of bytes, or a cap above its memory (which bounds nothing it could
    /// hold) is not capped: its jobs could take the memory outside the slice, so it keeps the
    /// flat memory test.
    fn memory_capped(&self, host: &HostId) -> bool {
        self.hosts.get(host).is_some_and(|shape| {
            let cap = shape.capabilities().get(MEMORY_CAP_BYTES);
            let cap = cap.and_then(|cap| cap.parse::<u64>().ok());
            cap.is_some_and(|cap| cap <= shape.resources().memory_bytes())
        })
    }

    /// Whether `host`'s last hello reported macOS's compressor and swap ([`COMPRESSOR`]), active
    /// or not: only a Mac's agent reports it.
    fn reports_compressor(&self, host: &HostId) -> bool {
        let shape = self.hosts.get(host);
        shape.is_some_and(|shape| shape.capabilities().contains_key(COMPRESSOR))
    }

    /// The memory curve `key`'s class charges for a flat booking of `flat` at `now`, read once a
    /// walk; `None` when it books flat.
    pub(super) fn memory_charge(
        &mut self,
        key: &Key,
        flat: u64,
        now: FarmTime,
    ) -> Option<MemoryCurve> {
        let sizes = &self.sizes;
        let cached = self.remaining.curves.entry((key.clone(), flat));
        let curve = cached.or_insert_with(|| sizes.memory_charge_of(key, flat, now));
        curve.clone()
    }

    /// What `job`'s agent last reported it holds, in bytes, when the report came from `host`,
    /// where the walk holds the job, and is at most [`FRESH_MS`] old at `now`.
    pub(super) fn held_now(&self, job: &JobId, host: &HostId, now: FarmTime) -> Option<u64> {
        let held = self.remaining.held_now.get(job)?;
        let age = now.as_millis().saturating_sub(held.at.as_millis());
        (held.host == *host && age <= FRESH_MS).then_some(held.bytes)
    }

    /// What the running jobs of a heartbeat of `host` heard at `now` hold, as its agent
    /// reported them ([`js_registry::Placer::jobs_memory`]): `memory`, in bytes by job id. It
    /// replaces what earlier beats of the host reported, so a job the beat does not name is
    /// charged as if nothing was reported of it. A job id that does not parse is left out.
    /// Nothing under [`Curves::Off`], which charges no memory curve.
    pub(crate) fn jobs_memory_heard(
        &mut self,
        host: &HostId,
        memory: &BTreeMap<String, u64>,
        now: FarmTime,
    ) {
        if self.curves == Curves::Off {
            return;
        }
        self.held_reported(host, memory, now);
        let held = &mut self.remaining.held_now;
        held.retain(|_, held| held.host != *host);
        for (job, bytes) in memory {
            let Ok(job) = JobId::parse(job) else {
                continue;
            };
            let at = HeldNow {
                host: host.clone(),
                at: now,
                bytes: *bytes,
            };
            held.insert(job, at);
        }
    }

    /// Begins the memory charge's walk at `now` over `hosts`: the mean charge of each host the room
    /// holds to a memory capacity and that has a reading (its last, however old, when the walk
    /// judges its memory; else a fresh one), the hosts refused for want of swap, and, under `on`,
    /// the room leaving each host the walk judges to the walk's test.
    pub(super) fn begin_remaining_walk(&mut self, hosts: &[&HostId], now: FarmTime) {
        self.remaining.curves.clear();
        self.remaining.judged.clear();
        self.remaining.no_swap.clear();
        let live = &self.book.live;
        self.remaining
            .held_now
            .retain(|job, _| live.contains_key(job));
        let mut charges = BTreeMap::new();
        let mut parts = BTreeMap::new();
        let mut judged = Vec::new();
        for host in hosts {
            let limit = self.room.memory_capacity(host);
            let Some(limit) = limit else {
                continue;
            };
            // A host judged by curve has a shape: it reported a memory cap or the compressor.
            let shape = self.hosts.get(*host);
            let unswapped = shape
                .map(Shape::capabilities)
                .filter(|caps| !swap_backed(caps));
            let by_curve = self.books_memory_by_curve(host);
            if let Some(capabilities) = unswapped.filter(|_| by_curve) {
                let facts = swap_facts(capabilities);
                self.remaining.no_swap.insert((*host).clone(), facts);
                judged.push(*host);
                continue;
            }
            // A host the walk judges is charged by its last reading, of any age: a late or
            // missing heartbeat must not read as room. Any other host, which keeps the flat
            // test, is charged (for the shadow's counts) by a fresh one alone.
            let reading = if by_curve {
                self.last_reading(host)
            } else {
                self.fresh_reading(host, now)
            };
            if let Some(used) = reading {
                let (charge, its) = self.mean_charge_of(host, (limit, used), now);
                charges.insert((*host).clone(), charge);
                parts.insert((*host).clone(), (used, its));
                if by_curve {
                    judged.push(*host);
                }
            }
        }
        for host in judged {
            self.room.judge_memory(host);
            self.remaining.judged.insert(map::worker(host));
        }
        self.remaining.parts = parts;
        self.remaining.charges = charges;
    }

    /// The hosts of `free` whose memory `walker` fits: each host whose memory the walk judges
    /// slot by slot ([`Engine::judges_memory`]) where its remaining row from age 0
    /// ([`Engine::remaining_age0`]) fits the host's charge at every slot, and every other host of
    /// `free` that the walk does not refuse for want of swap (the room tested its memory). A judged
    /// host it does not fit is refused as `memory-curve`, with the first slot over; a host refused
    /// for want of swap ([`Engine::refuses_unswapped`]) as `memory-no-swap`.
    pub(super) fn within_memory<'a>(
        &mut self,
        walker: &Walker,
        free: Vec<&'a HostId>,
        now: FarmTime,
    ) -> Vec<&'a HostId> {
        let judged = |engine: &Self, host: &HostId| {
            engine.judges_memory(host) | engine.refuses_unswapped(host)
        };
        if !free.iter().any(|host| judged(self, host)) {
            return free;
        }
        let (booking, _) = self.remaining_age0(&walker.job, walker.charge.memory_bytes, now);
        let mut kept = Vec::with_capacity(free.len());
        for host in free {
            if let Some(facts) = self.remaining.no_swap.get(host) {
                let facts = facts.clone();
                self.book_no_swap(&walker.job, host, facts);
                continue;
            }
            let charge = self
                .remaining
                .charges
                .get(host)
                .filter(|_| self.judges_memory(host));
            let over = charge.and_then(|charge| {
                let over = charge.first_slot_over(&booking)?;
                let terms = self.remaining.terms(host, charge, over.0);
                Some((charge.refusal_at(over), terms))
            });
            match over {
                Some((refusal, terms)) => {
                    let worker = map::worker(host);
                    self.book_memory_refusal(&walker.job, worker, refusal, Some(terms));
                }
                None => kept.push(host),
            }
        }
        kept
    }

    /// Whether the walk under way judges `host`'s memory slot by slot: the settings book it for
    /// memory under `on`, its hello said a swap backs it, and it has a charge (a reading, however
    /// old, and a memory capacity). A job the walk places on such a host fitted its charge
    /// ([`Engine::within_memory`]).
    pub(super) fn judges_memory(&self, host: &HostId) -> bool {
        let judged = self.remaining.judged.contains(&map::worker(host));
        judged & self.remaining.charges.contains_key(host)
    }

    /// Whether the walk under way refuses every queued job on `host` as `memory-no-swap`: the
    /// settings book it for memory under `on`, the room holds it to a memory capacity, and its
    /// last hello said no swap takes what its jobs hold beyond their charge.
    pub(super) fn refuses_unswapped(&self, host: &HostId) -> bool {
        self.remaining.no_swap.contains_key(host)
    }

    /// The last reading of `host`, when it is at most [`FRESH_MS`] old at `now`: the memory it
    /// showed held, its non-file memory and its swap in use together.
    pub(super) fn fresh_reading(&self, host: &HostId, now: FarmTime) -> Option<u64> {
        let (at, used) = self.memory_reading(host)?;
        let age = now.as_millis().saturating_sub(at.as_millis());
        (age <= FRESH_MS).then_some(used)
    }

    /// The last reading of `host`, however old: the memory it showed held, its non-file memory
    /// and its swap in use together. It stands until a newer one comes.
    fn last_reading(&self, host: &HostId) -> Option<u64> {
        self.memory_reading(host).map(|(_, used)| used)
    }

    /// Tells the scheduler what the walk judges itself of `operation`: the CPU of the curve hosts
    /// of `cpu` ([`Engine::judge_cpu`]), and the memory of the hosts of `offered` (the hosts of
    /// both of its tries) whose memory the walk judges: it did ([`Engine::within_memory`]).
    pub(super) fn judge_round(
        &mut self,
        operation: OperationId,
        cpu: BTreeMap<WorkerId, u64>,
        offered: [&BTreeSet<WorkerId>; 2],
    ) {
        self.judge_cpu(operation, cpu);
        let judged = offered.into_iter().flatten();
        let judged = judged.filter(|worker| self.remaining.judged.contains(*worker));
        let judged: BTreeSet<WorkerId> = judged.cloned().collect();
        if !judged.is_empty() {
            self.sched.set_memory_judged(operation, judged);
        }
    }
}

#[cfg(test)]
#[path = "memory_cap_tests.rs"]
mod cap_tests;

#[cfg(test)]
#[path = "memory_late_tests.rs"]
mod late_tests;

#[cfg(test)]
#[path = "memory_live_tests.rs"]
mod live_tests;

#[cfg(test)]
#[path = "memory_new_key_tests.rs"]
mod new_key_tests;

#[cfg(test)]
#[path = "memory_no_run_tests.rs"]
mod no_run_tests;

#[cfg(test)]
#[path = "memory_outgrown_tests.rs"]
mod outgrown_tests;

#[cfg(test)]
#[path = "memory_per_second_tests.rs"]
mod per_second_tests;

#[cfg(test)]
#[path = "memory_rest_of_life_tests.rs"]
mod rest_of_life_tests;

#[cfg(test)]
#[path = "memory_room_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "memory_room_pass_tests.rs"]
mod pass_tests;

#[cfg(test)]
#[path = "memory_slots_tests.rs"]
mod slots_tests;

#[cfg(test)]
#[path = "memory_swap_tests.rs"]
mod swap_tests;

#[cfg(test)]
#[path = "memory_terms_walk_tests.rs"]
mod terms_tests;

#[cfg(test)]
#[path = "memory_switch_tests.rs"]
mod switch_tests;
