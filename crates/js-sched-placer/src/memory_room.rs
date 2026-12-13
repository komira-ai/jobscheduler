//! Memory booked by each running job's charge at each slot ahead (`docs/design/memory-over-time.md`,
//! sections 2, 3 and 5): under `--placement-curves on`, on the memory curve hosts (every host that
//! books CPU by curve, unless `--memory-curve-hosts` narrows them:
//! [`crate::curves::MemoryCurveHosts`]) whose agent reports a memory cap on its jobs
//! ([`js_caps::MEMORY_CAP_BYTES`]) at or below the host's memory, a host's memory is judged slot
//! by slot by its jobs' memory charges, not by the sum of its jobs' flat memory bookings; under
//! `shadow` and `on` the
//! memory shadow counts what that charge would have placed, on every host
//! ([`super::memory_shadow`]).
//!
//! At each walk, each open host the room holds to a memory capacity and whose last reading is at
//! most [`FRESH_MS`] old has a charge `H(k) = S(k) + L + R` at each of the
//! [`js_sizing::MEMORY_SLOTS`] slots `k` ahead (64 of 2 s, then 55 of 32 s, then one from 1888 s
//! on: [`js_sizing::memory_slot_ms`], [`HostCharge`]):
//! - `S(k)`, what its live jobs are charged as still to hold `k` slots ahead
//!   ([`js_sizing::MemoryCurve::ahead`] at each job's age, age 0 for a job placed and not started:
//!   at each slot, the most over the ages of the job that slot covers of the 90th percentile by
//!   run of what the kept runs that reached the job's own age held at that age, after 128 s in
//!   each span of 32 s, a run that had ended by then holding nothing), each the job's flat memory
//!   booking at every slot when its class has kept no memory run
//!   ([`crate::sizes::JobSizes::memory_charge_of`]), no kept run reached its age, or the job
//!   named its memory; at every slot at which the job will be at least 128 s old, at least its
//!   class's live floor for its age (below); and at every slot at least what the job holds now,
//!   as its agent last reported it from the host at most [`FRESH_MS`] ago
//!   ([`Engine::jobs_memory_heard`]): a job that has grown past its class's curve is charged what
//!   it holds at every slot ahead, not its curve there with the excess counted once in `R`; a job
//!   with no fresh report (an agent from before the report, a runtime that records no memory) is
//!   charged its curve and its class's floor;
//! - `L`, the leases on the host that are not jobs (action leases and VMs), at the flat memory the
//!   scheduler charges them: its sum of every lease's flat memory and the VMs' booked memory, less
//!   the flat bookings of the host's jobs;
//! - `R`, what the reading showed beyond `L` and what the jobs that had started by the time it
//!   was taken hold in it, never below 0, carried to every slot ([`present_of`]): each such job's
//!   fresh report, else its charge now (its `S(0)`). A job that holds less than its charge now is
//!   netted of what it holds, so the difference is not taken off `R` and given out at the slots
//!   where the job grows to its charge. A job placed and not started, or started since the
//!   reading, holds nothing the reading saw, so it adds nothing to that sum and is charged in full
//!   beside it.
//!
//! A job's figures are per slot of its age, and the table's slots are of time from now: a job
//! partway into a slot of its age passes into the next one within a slot of the table, so each
//! slot charges it the most of its figures over the ages it covers
//! ([`js_sizing::MemoryCurve::charge`]); a peak that begins inside the table's slot is then never
//! met uncharged. Since the table runs past the jobs' ends, jobs of 128 s or more whose peaks
//! come at different times ahead are charged each at its own time, and a job past the age at which
//! its class's runs peaked is charged what they held after it.
//!
//! So `H(0)` is never below the reading, and a job that holds more than it is charged shows in
//! `R`. The reading the placer is given holds no swap in use (the agents report it, but the
//! registry keeps it beside the load for the hosts listing), so `R` reads the non-file memory
//! alone: no page cache, and no reclaimable slab from an agent that leaves it out (the kernel
//! takes both back before it kills anything), so the dentries and inodes cached for jobs that
//! have ended charge no host.
//!
//! A queued job fits such a host when, at every slot, `H(k) + B(k)` is within the host's
//! schedulable memory, `B` being its own charge at age 0 ([`js_sizing::MemoryCurve::ahead`]; its
//! flat memory booking at every slot when its class has none or it named its memory), at every
//! slot from 128 s ahead on at least its class's live floor for age 0 ([`Engine::age0_charge`]).
//!
//! The class's live floor for an age `a` is the most that a live job of the class at least `a`
//! old and at least 128 s old (in its tail: the curve's [`TAIL_SLOT`]) holds now by a fresh
//! report, on any host ([`Engine::class_floor`]): such a job is a run of the class that reached
//! `a` and is still running, so a job of age `a` may come to hold what it holds. A class learns a
//! larger population only when its runs end, and its running jobs show it first. Neither the
//! floor nor a job's own report is held to the job's flat booking: the flat booking and the curve
//! are both learned from the runs that ended, so when a class's live jobs outgrow them, what they
//! report is the one figure that shows it. A job is charged the same floor queued, placed and
//! running, so its charge does not fall when it is placed or starts. What no floor sees is a
//! burst of a class placed before any of its jobs has grown.
//!
//! The test is the same kind as the CPU curve's, slot by slot, so jobs whose peaks come at
//! different ages share a host, and jobs whose peaks would meet do not
//! ([`Engine::within_memory`]). A host it does not fit is refused as `memory-curve` with the first
//! slot over, and the refusal says what filled the host's charge there ([`super::memory_terms`]).
//! A job placed on it is added to `S` from age 0. On a memory curve host under `on` the
//! room leaves the host's memory to this test ([`crate::room::Room::judge_memory`]), and the store is handed its capacity with the
//! memory lifted ([`Engine::commit_capacity`]): as for the CPU of a curve host, what keeps two
//! servers from both booking a slot's room is the host's live allocations each placement carries
//! ([`js_jobs::Placement::seen`]). The scheduler is told that it does not judge such a host's
//! memory ([`js_sched::Scheduler::set_memory_judged`]): none of its memory tests of the job is made
//! there, the flat memory guard included. So a host is judged so only when its agent reports a
//! memory cap on its jobs together at or below the host's memory ([`js_caps::MEMORY_CAP_BYTES`],
//! the js-agent package's `MemoryMax=` on `jobscheduler.slice`): the jobs together never take the
//! memory outside the slice, which holds the storage daemons' cache. A host that reports no such
//! cap (an agent of an earlier release, or a host without the package's slice), a memory curve
//! host with no fresh reading, a host the settings do not book for memory, and every host under
//! `shadow` keep the flat test and the scheduler's flat memory guard. The cap is read from the
//! host's last hello at each walk, so an agent that starts reporting one (or stops) is judged
//! accordingly at the next walk. The stored booking stays the flat one in every mode.
//!
//! A judged host whose last hello also reported swap ([`js_caps::SWAP_BYTES`], more than 0) and
//! zswap on ([`js_caps::ZSWAP`]) is charged by the mean charge in place of the charge above
//! (`docs/design/memory-host-charge.md`, section 6, step C, [`super::memory_mean`]): each job its
//! class's recency-weighted mean row, with its report carried ahead only as far as its class's
//! runs ran, and no 90th percentile, margin, flat cap, class floor, report at every slot or
//! largest of the ages a slot covers. A queued job is tested there by its mean row from age 0
//! ([`AgeZero`]). Where the jobs then hold more than they were charged, the slice reclaims
//! their memory into zswap and swap and the jobs slow down; nothing of the scheduler's ends a job
//! for it. A host that reports neither, or one of them, keeps the charge above, and a host that
//! stops reporting them (its swap turned off, or an agent of the release before) is charged by it
//! again from the next walk.

use std::collections::{BTreeMap, BTreeSet};

use js_caps::{FLAG_SET, MEMORY_CAP_BYTES, SWAP_BYTES, ZSWAP};
use js_jobs::JobId;
use js_sched::{Refusal, RefusalKind};
use js_sizing::{
    Key, MEMORY_SLOTS, MemoryCurve, START_SLOTS, TAIL_SLOT, age_slot, memory_slot, memory_slot_ms,
};
use js_types::HostId;
use js_types::sched::{FarmTime, OperationId, WorkerId};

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
    /// `R`: what its fresh reading showed beyond `L` and the charges now of the jobs it saw.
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
    /// What the live jobs of each class in their tail hold now by a fresh report, as the walk
    /// read it ([`Engine::class_floor`]).
    floors: BTreeMap<Key, ClassHeld>,
    /// What each running job's agent last reported it holds, by job: replaced for a host at
    /// each of its beats, and kept for the live jobs alone.
    held_now: BTreeMap<JobId, HeldNow>,
    /// The charge of each host of the walk the room holds to a memory capacity and whose last
    /// reading is fresh.
    pub(super) charges: BTreeMap<HostId, HostCharge>,
    /// The hosts whose memory the walk judges slot by slot, as the scheduler names them.
    judged: BTreeSet<WorkerId>,
    /// For each host of `charges`, its fresh reading and each of its jobs' part in `S`, the
    /// walk's placements on it included: what a `memory-curve` refusal of it says filled the
    /// charge ([`MemoryTerms`]).
    parts: BTreeMap<HostId, (u64, Vec<Part>)>,
    /// The hosts of `judged` charged by the mean charge ([`Engine::charged_by_mean`]).
    mean: BTreeSet<HostId>,
}

/// What a queued job is charged at each slot from age 0 on the hosts whose memory the walk
/// judges: by today's charge ([`Engine::age0_charge`]) and by the mean charge
/// ([`Engine::mean_age0`]). Empty when the walk judges none of the hosts it was made for.
#[derive(Debug, Default)]
pub(super) struct AgeZero {
    today: Vec<u64>,
    mean: Vec<u64>,
}

impl AgeZero {
    /// The row a host charged by the mean charge (`mean`), or by today's, tests the job by.
    pub(super) fn on(&self, mean: bool) -> &[u64] {
        if mean { &self.mean } else { &self.today }
    }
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

/// Whether a host's capabilities say its swap can take what its jobs hold beyond their charge:
/// swap of more than 0 bytes ([`SWAP_BYTES`]) and zswap on ([`ZSWAP`], [`FLAG_SET`]), both as
/// its agent's last hello reported them.
fn swap_backed(capabilities: &BTreeMap<String, String>) -> bool {
    let swap = capabilities.get(SWAP_BYTES);
    let swap = swap.and_then(|bytes| bytes.parse::<u64>().ok());
    let zswap = capabilities.get(ZSWAP).is_some_and(|on| on == FLAG_SET);
    swap.is_some_and(|bytes| bytes > 0) & zswap
}

/// What a live job adds to its host's charge: its charge at each slot ahead to `S`, and, once
/// started before the reading, its charge now to the sum `R` is measured beyond.
struct Held {
    ahead: Vec<u64>,
    present: u64,
    flat: u64,
}

/// `ahead`, a live job's charge at each slot ahead, at least `now_held` (what its agent last
/// reported it holds, by a fresh report) at every slot: a job that holds more than its curve
/// charges is charged what it holds at every slot ahead, as the curve has not seen it yet. It is
/// held to no flat booking: the flat booking is learned from the runs of the class that ended,
/// like the curve, and a job that holds more than both holds it all the same. The memory shadow
/// projects its hosts' running jobs the same way ([`super::memory_shadow`]).
pub(super) fn held_at_least(ahead: &mut [u64], now_held: Option<u64>) {
    if let Some(floor) = now_held {
        ahead.iter_mut().for_each(|slot| *slot = (*slot).max(floor));
    }
}

/// What a live job the reading saw is taken to hold in it, the figure the reading is netted of to
/// find what the host holds beyond its jobs (`R`): what the job reports holding by a fresh report,
/// else its charge now (`ahead`'s first slot). A job that holds less than its charge now is netted
/// of what it holds, not of its charge: netted of its charge, the difference would be taken off
/// `R`, which is carried to every slot ahead, and so be given out at the slots where the job grows
/// to its charge.
pub(super) fn present_of(ahead: &[u64], now_held: Option<u64>) -> u64 {
    now_held.unwrap_or_else(|| ahead.first().copied().unwrap_or(0))
}

/// `row`, the charge at each slot ahead of a job `age_ms` old (0: queued, or placed and not
/// started), at least `floor` at every slot at which the job will be in its tail, for some of the
/// slot or all of it ([`js_sizing::memory_slot_ms`]): a queued job's slots from 128 s ahead on;
/// every slot of a job already in its tail.
fn tail_at_least(row: &mut [u64], age_ms: u64, floor: Option<u64>) {
    let Some(floor) = floor else {
        return;
    };
    let in_tail = |slot: &usize| {
        let (_, end) = memory_slot_ms(*slot);
        let last = end.map(|end| age_ms.saturating_add(end).saturating_sub(1));
        last.is_none_or(|last| memory_slot(last) >= START_SLOTS)
    };
    let from = (0..MEMORY_SLOTS).find(in_tail).unwrap_or(MEMORY_SLOTS);
    let tail = row.iter_mut().skip(from);
    tail.for_each(|slot| *slot = (*slot).max(floor));
}

/// What the live jobs of a class that are in their tail (at least 128 s old) hold now by a fresh
/// report, as a walk reads them: each such job's age with the most that a job of the class at
/// least that old holds, youngest first.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct ClassHeld(Vec<(u64, u64)>);

impl ClassHeld {
    /// The record of `jobs`, each a live job's age in milliseconds and what it holds, in bytes.
    fn of(mut jobs: Vec<(u64, u64)>) -> Self {
        jobs.sort_unstable();
        let mut most = 0;
        for (_, held) in jobs.iter_mut().rev() {
            most = most.max(*held);
            *held = most;
        }
        Self(jobs)
    }

    /// The most that a job of the class at least `age_ms` old holds; `None` when none is.
    fn at_least_as_old(&self, age_ms: u64) -> Option<u64> {
        let from = self.0.partition_point(|(age, _)| *age < age_ms);
        self.0.get(from).map(|(_, most)| *most)
    }
}

/// A live job of a host as `charge_of` reads it: its id and class's name, its memory key, its
/// flat booking, when it started, and the fresh memory it reported holding.
type LiveJob = (
    (JobId, Option<String>),
    Option<Key>,
    u64,
    Option<u64>,
    Option<u64>,
);

impl Engine {
    /// Whether the walk judges `host`'s memory slot by slot when it has a fresh reading: the mode
    /// is on, the settings book it for memory, it books CPU by curve and its agent reports a cap
    /// on its jobs' memory that the kernel holds them to ([`Engine::memory_capped`]).
    fn books_memory_by_curve(&self, host: &HostId) -> bool {
        let named = self.curve.memory_hosts.books(host) & self.curve.hosts.books(host);
        (self.curves == Curves::On) & named & self.memory_capped(host)
    }

    /// Whether the walk charges `host` by the mean charge when it judges it: the walk judges its
    /// memory slot by slot ([`Engine::books_memory_by_curve`]) and its last hello reported swap
    /// and zswap on ([`swap_backed`]).
    fn takes_mean(&self, host: &HostId) -> bool {
        let shape = self.hosts.get(host);
        let swapped = shape.is_some_and(|shape| swap_backed(shape.capabilities()));
        self.books_memory_by_curve(host) & swapped
    }

    /// Whether `host`'s last hello reported a memory cap on its jobs together
    /// ([`MEMORY_CAP_BYTES`], a number of bytes) at or below the memory it offers: the share the
    /// engine books (`memory_schedulable_percent`) and the share that leaves for the system. That
    /// is the memory of the shape the engine was told of the host, which is the host's whole
    /// memory as its hello reported it, uncut: the engine cuts it to the percent itself, and the
    /// registry tells it that shape at a hello, at an adoption and for a host it knows by its
    /// row alone (`js_registry::Registry::told_shape_in`). A host that reports no cap, a value
    /// that is not a number of bytes, or a cap above its memory (which bounds nothing it could
    /// hold) is not capped: a wrong curve there would take the whole host, so it keeps the flat
    /// memory test.
    fn memory_capped(&self, host: &HostId) -> bool {
        self.hosts.get(host).is_some_and(|shape| {
            let cap = shape.capabilities().get(MEMORY_CAP_BYTES);
            let cap = cap.and_then(|cap| cap.parse::<u64>().ok());
            cap.is_some_and(|cap| cap <= shape.resources().memory_bytes())
        })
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

    /// What a job of `key`'s class (`None`: a job that named its memory) booking `flat` at `now`
    /// is charged at each slot ahead from age 0: its class's [`MemoryCurve::ahead`] at age 0, or
    /// `flat` at every slot. At every slot from 128 s ahead on it is charged at least its class's
    /// live floor ([`Engine::class_floor`] at age 0), whatever `flat`: the class's next job is
    /// charged what its running jobs show it reaches before any of them has ended and taught the
    /// curve so.
    pub(super) fn age0_charge(&mut self, key: Option<&Key>, flat: u64, now: FarmTime) -> Vec<u64> {
        let curve = key.and_then(|key| self.memory_charge(key, flat, now));
        let mut charge = curve.map_or_else(|| vec![flat; MEMORY_SLOTS], |curve| curve.ahead(0));
        self.class_tail_at_least(&mut charge, key, 0, now);
        charge
    }

    /// `row`, what a job of `key`'s class (`None`: a job that named its memory) `age_ms` old (0:
    /// queued, or placed and not started) is charged at each slot ahead, at least its class's live
    /// floor for its age ([`Engine::class_floor`]) at every slot at which it will be in its tail.
    /// The memory charge of a queued job ([`Engine::age0_charge`]) and of a live one
    /// ([`Engine::begin_remaining_walk`]), and the memory shadow's booking of a queued job and its
    /// projection of a live one ([`super::memory_shadow`]), all take it, so a job is charged the
    /// same floor before and after it is placed.
    pub(super) fn class_tail_at_least(
        &mut self,
        row: &mut [u64],
        key: Option<&Key>,
        age_ms: u64,
        now: FarmTime,
    ) {
        let floor = key.and_then(|key| self.class_floor(key, age_ms, now));
        tail_at_least(row, age_ms, floor);
    }

    /// What `job`'s agent last reported it holds, in bytes, when the report came from `host`,
    /// where the walk holds the job, and is at most [`FRESH_MS`] old at `now`.
    pub(super) fn held_now(&self, job: &JobId, host: &HostId, now: FarmTime) -> Option<u64> {
        let held = self.remaining.held_now.get(job)?;
        let age = now.as_millis().saturating_sub(held.at.as_millis());
        (held.host == *host && age <= FRESH_MS).then_some(held.bytes)
    }

    /// `key`'s class's live floor for a job `age_ms` old at `now`: the most that a live job of the
    /// class that is in its tail (at least 128 s old: the curve's [`TAIL_SLOT`]) and at least
    /// `age_ms` old holds by a fresh report ([`Engine::held_now`]); `None` when no such job has
    /// one. Such a job is a run of the class that reached `age_ms` and still runs: what it holds
    /// is what a run of the class that reached that age holds from there on, as the curve's
    /// remaining maximum ([`MemoryCurve::remaining_max`]) counts the runs that ended. At age 0 it
    /// is the most that any live job of the class in its tail holds. The class's live jobs are
    /// read once a walk.
    fn class_floor(&mut self, key: &Key, age_ms: u64, now: FarmTime) -> Option<u64> {
        if let Some(held) = self.remaining.floors.get(key) {
            return held.at_least_as_old(age_ms);
        }
        let of_class = self.book.live.iter().filter_map(|(job, held)| {
            let age = held
                .started_ms
                .map(|at| now.as_millis().saturating_sub(at))?;
            let ours = held.memory_key.as_ref() == Some(key);
            if !ours || age_slot(age) != TAIL_SLOT {
                return None;
            }
            let bytes = self.held_now(job, &held.host, now)?;
            Some((age, bytes))
        });
        let held = ClassHeld::of(of_class.collect());
        let floor = held.at_least_as_old(age_ms);
        self.remaining.floors.insert(key.clone(), held);
        floor
    }

    /// Forgets the classes' live floors read so far ([`Engine::class_floor`]), so a walk reads
    /// them from the live jobs and reports it finds.
    pub(super) fn begin_floors(&mut self) {
        self.remaining.floors.clear();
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

    /// Begins the memory charge's walk at `now` over `hosts`: the charge of each host the room
    /// holds to a memory capacity and whose last reading is fresh, and, under `on`, the room
    /// leaving each such host the settings name to the walk's test.
    pub(super) fn begin_remaining_walk(&mut self, hosts: &[&HostId], now: FarmTime) {
        self.remaining.curves.clear();
        self.begin_floors();
        self.remaining.judged.clear();
        self.remaining.mean.clear();
        let live = &self.book.live;
        self.remaining
            .held_now
            .retain(|job, _| live.contains_key(job));
        let mut charges = BTreeMap::new();
        let mut parts = BTreeMap::new();
        for host in hosts {
            let limit = self.room.memory_capacity(host);
            let used = self.fresh_reading(host, now);
            if let Some((limit, used)) = limit.zip(used) {
                let (charge, its) = if self.takes_mean(host) {
                    self.remaining.mean.insert((*host).clone());
                    self.mean_charge_of(host, (limit, used), now)
                } else {
                    self.charge_of(host, (limit, used), now)
                };
                charges.insert((*host).clone(), charge);
                parts.insert((*host).clone(), (used, its));
            }
        }
        self.remaining.parts = parts;
        for host in charges.keys() {
            if self.books_memory_by_curve(host) {
                self.room.judge_memory(host);
                self.remaining.judged.insert(map::worker(host));
            }
        }
        self.remaining.charges = charges;
    }

    /// The hosts of `free` whose memory `walker` fits: each host whose memory the walk judges
    /// ([`Engine::begin_remaining_walk`]) where its charge at age 0 by the host's charge
    /// ([`AgeZero::on`]) fits the host's charge at every slot, and every other host of `free`
    /// (the room tested its memory). A judged host it does not fit is refused as `memory-curve`,
    /// with the first slot over.
    pub(super) fn within_memory<'a>(
        &mut self,
        walker: &Walker,
        free: Vec<&'a HostId>,
        now: FarmTime,
    ) -> Vec<&'a HostId> {
        let judged = |engine: &Self, host: &HostId| engine.judges_memory(host);
        if !free.iter().any(|host| judged(self, host)) {
            return free;
        }
        let bookings = self.age0_both(walker, now);
        let mut kept = Vec::with_capacity(free.len());
        for host in free {
            let booking = bookings.on(self.charged_by_mean(host));
            let charge = self
                .remaining
                .charges
                .get(host)
                .filter(|_| judged(self, host));
            let over = charge.and_then(|charge| {
                let over = charge.first_slot_over(booking)?;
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

    /// What `walker` is charged at each slot from age 0 at `now`, by today's charge and by the mean
    /// charge ([`AgeZero`]).
    pub(super) fn age0_both(&mut self, walker: &Walker, now: FarmTime) -> AgeZero {
        let flat = walker.charge.memory_bytes;
        let key = self.memory_key_of(&walker.job);
        AgeZero {
            today: self.age0_charge(key.as_ref(), flat, now),
            mean: self.mean_age0(&walker.job, flat, now),
        }
    }

    /// Whether the walk under way charges `host` by the mean charge: it has a charge and its last
    /// hello reported swap and zswap on as the walk began ([`Engine::begin_remaining_walk`]).
    pub(super) fn charged_by_mean(&self, host: &HostId) -> bool {
        self.remaining.mean.contains(host)
    }

    /// Whether the walk under way judges `host`'s memory slot by slot: the settings book it for
    /// memory under `on` and it has a charge (a fresh reading and a memory capacity). A job the
    /// walk places on such a host fitted its charge ([`Engine::within_memory`]).
    pub(super) fn judges_memory(&self, host: &HostId) -> bool {
        let judged = self.remaining.judged.contains(&map::worker(host));
        judged & self.remaining.charges.contains_key(host)
    }

    /// The last reading of `host`, when it is at most [`FRESH_MS`] old at `now`: the memory it
    /// showed in use.
    pub(super) fn fresh_reading(&self, host: &HostId, now: FarmTime) -> Option<u64> {
        let (at, used) = self.memory_reading(host)?;
        let age = now.as_millis().saturating_sub(at.as_millis());
        (age <= FRESH_MS).then_some(used)
    }

    /// The charge of `host`, which can book `limit` and whose fresh reading showed `used`, as the
    /// walk at `now` finds it.
    /// With it, each of the host's jobs' part in `S`, for what a refusal of the host says filled
    /// its charge ([`MemoryTerms`]).
    fn charge_of(
        &mut self,
        host: &HostId,
        (limit, used): (u64, u64),
        now: FarmTime,
    ) -> (HostCharge, Vec<Part>) {
        let here = self.book.live.iter().filter(|(_, held)| held.host == *host);
        let jobs: Vec<LiveJob> = here
            .map(|(job, held)| {
                let now_held = self.held_now(job, host, now);
                let key = held.memory_key.clone();
                let named = (job.clone(), held.memory_class.clone());
                (named, key, held.memory_bytes, held.started_ms, now_held)
            })
            .collect();
        let read_ms = self.memory_reading(host).map(|(at, _)| at.as_millis());
        let mut held = Vec::with_capacity(jobs.len());
        let mut parts = Vec::with_capacity(jobs.len());
        for ((job, class), key, flat, started_ms, now_held) in jobs {
            let age = started_ms.map_or(0, |at| now.as_millis().saturating_sub(at));
            let curve = key
                .as_ref()
                .and_then(|key| self.memory_charge(key, flat, now));
            let mut ahead = curve
                .as_ref()
                .map_or_else(|| vec![flat; MEMORY_SLOTS], |curve| curve.ahead(age));
            let base = ahead.clone();
            self.class_tail_at_least(&mut ahead, key.as_ref(), age, now);
            held_at_least(&mut ahead, now_held);
            // Only a job the reading saw is netted from it: one started since holds memory the
            // reading does not show yet.
            let seen = started_ms.zip(read_ms).is_some_and(|(at, read)| at <= read);
            let present = if seen {
                present_of(&ahead, now_held)
            } else {
                0
            };
            parts.push(Part {
                job,
                class,
                age_ms: started_ms.map(|_| age),
                ahead: ahead.clone(),
                base,
                curved: curve.is_some(),
                held: now_held,
                floors: true,
            });
            held.push(Held {
                ahead,
                present,
                flat,
            });
        }
        let sum = |of: fn(&Held) -> u64| held.iter().map(of).fold(0u64, u64::saturating_add);
        let leases = self.sched.load_view(&map::worker(host)).map_or(0, |view| {
            let all = view
                .predicted_memory_bytes
                .saturating_add(view.vm_memory_bytes);
            all.saturating_sub(sum(|held| held.flat))
        });
        let seen = sum(|held| held.present).saturating_add(leases);
        let mut charge = HostCharge {
            jobs: vec![0; MEMORY_SLOTS],
            leases,
            residual: used.saturating_sub(seen),
            limit,
        };
        held.iter().for_each(|held| charge.add(&held.ahead));
        (charge, parts)
    }

    /// Tells the scheduler what the walk judges itself of `operation`: the CPU of the curve hosts
    /// of `cpu` ([`Engine::judge_cpu`]), and the memory of the hosts of `offered` (the hosts of
    /// both of its tries) whose memory the walk judges slot by slot: it did
    /// ([`Engine::within_memory`]).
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
#[path = "memory_mixed_tests.rs"]
mod mixed_tests;

#[cfg(test)]
#[path = "memory_outgrown_tests.rs"]
mod outgrown_tests;

#[cfg(test)]
#[path = "memory_overcount_tests.rs"]
mod overcount_tests;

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
#[path = "memory_terms_walk_tests.rs"]
mod terms_tests;

#[cfg(test)]
#[path = "memory_live_tests.rs"]
mod live_tests;

#[cfg(test)]
#[path = "memory_switch_tests.rs"]
mod switch_tests;
