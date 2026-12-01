//! Memory booked by each running job's full memory curve from its age
//! (`docs/design/memory-over-time.md`, sections 2, 3 and 5): under `--placement-curves on`, on the
//! memory curve hosts (every host that books CPU by curve, unless `--memory-curve-hosts` narrows
//! them: [`crate::curves::MemoryCurveHosts`]), a host's memory is judged slot by slot over the next
//! 128 s and beyond by its jobs' curves at their own ages, not by the sum of its jobs' flat memory
//! bookings; under `shadow` and `on` the memory shadow counts what a charge by each job's
//! remaining maximum would have placed, on every host ([`super::memory_shadow`]).
//!
//! At each walk, each open host the room holds to a memory capacity and whose last reading is at
//! most [`FRESH_MS`] old has a table of 65 slots ([`MemoryRoom`]), slot `k` being `2k` s ahead
//! and the last every moment from 128 s ahead on: `M(k) = sum_j A_j(k) + L + R`, where
//! - `A_j(k)` is what its live job `j` is charged `k` slots ahead
//!   ([`js_sizing::MemoryCurve::ahead`] at the job's age, read once a walk for each class, flat
//!   booking and age slot): at that slot of its age, the 90th percentile by run of what the kept
//!   runs of its class that reached its age held there, with the margin of the flat memory
//!   booking; the 90th percentile of their peaks after 128 s from 128 s on, and at every slot for
//!   a job in that tail; its flat memory booking at every slot when its class has kept no memory
//!   run ([`crate::sizes::JobSizes::memory_charge_of`]), the job named its memory, or it outlived
//!   every kept run; the age-0 curve for a job placed and not started;
//! - `L`, the leases on the host that are not jobs (action leases and VMs), at the flat memory the
//!   scheduler charges them: its sum of every lease's flat memory and the VMs' booked memory, less
//!   the flat bookings of the host's jobs;
//! - `R`, what the reading showed beyond `A_j(0)` of the started jobs and `L`, never below 0, at
//!   every slot. A job placed and not started holds nothing the reading saw, so it adds nothing
//!   to that sum. `M(0)` is therefore never below the reading, and a job that holds more than its
//!   curve shows in `R`.
//!
//! A queued job fits the host when, at every slot, `M(k) + B(k)` is within the host's schedulable
//! memory, `B` being its own curve from age 0 (`A(k)` of a job of its class just started; its flat
//! booking at every slot when it has none), and a host it does not fit is refused as
//! `memory-curve` with the first slot over ([`Engine::by_memory_curve`]). A job placed by the walk
//! adds `B` to its host's table ([`Engine::placed_by_memory_curve`]), so the next job of the walk is
//! tested beside it. Each slot is a sum over the jobs alive then: a short job fits beside jobs
//! early in their run whose peaks come after it ends, and two jobs whose peaks fall on the same
//! slots do not both fit. The room holds no memory figure for such a host
//! ([`crate::room::Room::judge_memory`]), the store is handed no memory bound for it
//! ([`Engine::commit_capacity`]), as for the CPU of a curve host, and the scheduler is told it does
//! not judge the host's memory ([`js_sched::Scheduler::set_memory_judged`]): none of its memory
//! tests of the job is made there, the flat memory guard included. What keeps two servers (an
//! update's overlap) from both booking a slot's room is the live allocations each placement
//! carries ([`js_jobs::Placement::seen`]). A memory curve host with no fresh reading, a host the
//! settings do not book for memory, and every host under `shadow` keep the flat test. The stored
//! booking stays the flat one in every mode.
//!
//! The cost is bounded by the slots: a row `A` costs at most 65 sorts of the class's kept runs
//! (at most 64), and is read once a walk for each class, flat booking and age slot; a host's
//! table costs 65 additions per live job; and each test of a queued job on a host is 65
//! comparisons.
//!
//! Beside the table, the walk keeps each such host's charge by remaining maximum,
//! `H = S + L + R'` ([`HostCharge`]): `S` its live jobs' remaining maxima
//! ([`js_sizing::MemoryCurve::remaining_max`]), and `R'` what the reading showed beyond their
//! present figures ([`js_sizing::MemoryCurve::present`]) and `L`. Nothing books it: the memory
//! shadow counts what it would have placed, and compares the readings with it.

use std::collections::{BTreeMap, BTreeSet};

use js_sched::{Refusal, RefusalKind};
use js_sizing::{CURVE_SLOTS, Key, MemoryCurve, age_slot};
use js_types::HostId;
use js_types::sched::{FarmTime, OperationId, WorkerId};

use super::Engine;
use super::jobs_walker::Walker;
use super::memory_shadow::FRESH_MS;
use crate::map;
use crate::sizes::Curves;

/// A host's memory charge by remaining maximum at a walk, `H = S + L + R`, and the memory it can
/// book: what the memory shadow counts, which books nothing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) struct HostCharge {
    /// `S`: its live jobs' remaining maxima, and the walk's placements on it at their age-0
    /// charge.
    pub(super) jobs: u64,
    /// `L`: its leases that are not jobs, at their flat memory.
    pub(super) leases: u64,
    /// `R`: what its fresh reading showed beyond its started jobs' present figures and `L`.
    pub(super) residual: u64,
    /// The memory the host can book: its schedulable memory.
    pub(super) limit: u64,
}

impl HostCharge {
    /// `H`.
    pub(super) fn held(&self) -> u64 {
        self.jobs
            .saturating_add(self.leases)
            .saturating_add(self.residual)
    }

    /// Whether a job booking `flat` fits the host by its charge: `H + flat` within its
    /// schedulable memory.
    pub(super) fn fits(&self, flat: u64) -> bool {
        self.held()
            .checked_add(flat)
            .is_some_and(|total| total <= self.limit)
    }
}

/// A memory curve host's charge at each slot ahead under `on`, `M(k) = sum_j A_j(k) + L + R`,
/// and the memory it can book.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct MemoryRoom {
    /// `sum_j A_j(k)` of its live jobs and the walk's placements on it, at each slot.
    pub(super) jobs: Vec<u64>,
    /// `L`: its leases that are not jobs, at their flat memory, at every slot.
    pub(super) leases: u64,
    /// `R`: what its fresh reading showed beyond `A_j(0)` of its started jobs and `L`, at every
    /// slot.
    pub(super) residual: u64,
    /// The memory the host can book: its schedulable memory.
    pub(super) limit: u64,
}

impl MemoryRoom {
    /// `M(k)`.
    pub(super) fn held(&self, slot: usize) -> u64 {
        let jobs = self.jobs.get(slot).copied().unwrap_or(0);
        jobs.saturating_add(self.leases)
            .saturating_add(self.residual)
    }

    /// The refusal of a job booking `booking` at each slot when, at some slot, `M(k) + B(k)` is
    /// above the host's memory: the first such slot's figures; `None` when it fits at every slot.
    pub(super) fn first_over(&self, booking: &[u64]) -> Option<Refusal> {
        let over = |(slot, new): &(usize, &u64)| {
            let total = self.held(*slot).checked_add(**new);
            total.is_none_or(|total| total > self.limit)
        };
        let (slot, new) = booking.iter().enumerate().find(over)?;
        Some(Refusal {
            kind: RefusalKind::MemoryCurve,
            counted: self.held(slot),
            new: *new,
            limit: self.limit,
            measured_cpu_millis: None,
        })
    }

    /// Adds a job's `row` to the table.
    fn add(&mut self, row: &[u64]) {
        for (held, charge) in self.jobs.iter_mut().zip(row) {
            *held = held.saturating_add(*charge);
        }
    }
}

/// What the walk under way keeps of the memory its jobs are charged.
#[derive(Debug, Default)]
pub(super) struct RemainingBook {
    /// The memory curve each class charges for a flat booking, as the walk read it (`None`: the
    /// class books flat).
    curves: BTreeMap<(Key, u64), Option<MemoryCurve>>,
    /// The row each class charges for a flat booking a job of each age slot
    /// ([`MemoryCurve::ahead`]), as the walk read it.
    rows: BTreeMap<(Key, u64, usize), Vec<u64>>,
    /// The charge by remaining maximum of each host of the walk the room holds to a memory
    /// capacity and whose last reading is fresh, which the memory shadow counts.
    pub(super) charges: BTreeMap<HostId, HostCharge>,
    /// The table of each host whose memory the walk judges by its jobs' curves.
    pub(super) rooms: BTreeMap<HostId, MemoryRoom>,
    /// The hosts whose memory the walk judges by its jobs' curves, as the scheduler names them.
    judged: BTreeSet<WorkerId>,
}

/// A live job on a host as the walk charges its memory: its class when it left its memory at 0,
/// its flat memory booking, and its start and age once started.
struct Live {
    key: Option<Key>,
    flat: u64,
    started_ms: Option<u64>,
    age: Option<u64>,
}

/// Milliseconds of one slot of a curve.
const SLOT_MS: u64 = 2_000;

/// `row`, the row of a job `age_ms` old, as the table charges it: when the job is partway into
/// a slot of its age, it passes into the next one within each slot of the table, so each slot is
/// charged the larger of the row there and at the next (the last slot, the tail, as it is); a
/// job on a slot's edge is charged its row as it is.
fn held_ahead(row: Vec<u64>, age_ms: u64) -> Vec<u64> {
    if age_ms.is_multiple_of(SLOT_MS) {
        return row;
    }
    let next = row.iter().skip(1).chain(row.last());
    row.iter()
        .zip(next)
        .map(|(here, next)| *here.max(next))
        .collect()
}

impl Engine {
    /// Whether the walk judges `host`'s memory by its jobs' curves when it has a fresh reading:
    /// the mode is on, the settings book it for memory and it books CPU by curve.
    fn books_memory_by_curve(&self, host: &HostId) -> bool {
        let named = self.curve.memory_hosts.books(host) & self.curve.hosts.books(host);
        (self.curves == Curves::On) & named
    }

    /// What `read` reads of the memory curve `key`'s class charges for a flat booking of `flat`
    /// at `now` (`None`: it books flat), the curve read once a walk.
    pub(super) fn with_memory_charge<T>(
        &mut self,
        (key, flat): (&Key, u64),
        now: FarmTime,
        read: impl FnOnce(Option<&MemoryCurve>) -> T,
    ) -> T {
        let sizes = &self.sizes;
        let cached = self.remaining.curves.entry((key.clone(), flat));
        let curve = cached.or_insert_with(|| sizes.memory_charge_of(key, flat, now));
        read(curve.as_ref())
    }

    /// The age-0 charge by remaining maximum of a job of `key`'s class (`None`: a job that named
    /// its memory) booking `flat` at `now`: its class's remaining maximum at age 0, or `flat`.
    pub(super) fn age0_charge(&mut self, key: Option<&Key>, flat: u64, now: FarmTime) -> u64 {
        let age0 = |curve: Option<&MemoryCurve>| curve.map_or(flat, MemoryCurve::age0);
        key.map_or(flat, |key| self.with_memory_charge((key, flat), now, age0))
    }

    /// What a job of `key`'s class (`None`: a job that named its memory) booking `flat`,
    /// `age_ms` old, is charged at each slot ahead at `now` ([`MemoryCurve::ahead`]), or `flat`
    /// at every slot when its class books flat; read once a walk for each age slot.
    fn memory_row(&mut self, key: Option<&Key>, flat: u64, age_ms: u64, now: FarmTime) -> Vec<u64> {
        let Some(key) = key else {
            return vec![flat; CURVE_SLOTS];
        };
        let cached = (key.clone(), flat, age_slot(age_ms));
        if let Some(row) = self.remaining.rows.get(&cached) {
            return row.clone();
        }
        let ahead = |curve: Option<&MemoryCurve>| {
            curve.map_or_else(|| vec![flat; CURVE_SLOTS], |curve| curve.ahead(age_ms))
        };
        let row = self.with_memory_charge((key, flat), now, ahead);
        self.remaining.rows.insert(cached, row.clone());
        row
    }

    /// Begins the memory booking's walk at `now` over `hosts`: the charge by remaining maximum of
    /// each host the room holds to a memory capacity and whose last reading is fresh, and, under
    /// `on`, the table of each such host the settings name, whose memory the room then leaves to
    /// it.
    pub(super) fn begin_remaining_walk(&mut self, hosts: &[&HostId], now: FarmTime) {
        self.remaining.curves.clear();
        self.remaining.rows.clear();
        self.remaining.judged.clear();
        let mut charges = BTreeMap::new();
        let mut rooms = BTreeMap::new();
        for host in hosts {
            let limit = self.room.memory_capacity(host);
            let used = self.fresh_reading(host, now);
            let Some(reading) = limit.zip(used) else {
                continue;
            };
            let live = self.live_on(host, now);
            let leases = self.leases_on(host, &live);
            charges.insert((*host).clone(), self.charge_of(&live, leases, reading, now));
            if self.books_memory_by_curve(host) {
                let read_ms = self
                    .memory_reading(host)
                    .map_or(0, |(at, _)| at.as_millis());
                let room = self.room_of(&live, (leases, read_ms), reading, now);
                rooms.insert((*host).clone(), room);
            }
        }
        for host in rooms.keys() {
            self.room.judge_memory(host);
            self.remaining.judged.insert(map::worker(host));
        }
        self.remaining.charges = charges;
        self.remaining.rooms = rooms;
    }

    /// The last reading of `host`, when it is at most [`FRESH_MS`] old at `now`: the memory it
    /// showed in use.
    fn fresh_reading(&self, host: &HostId, now: FarmTime) -> Option<u64> {
        let (at, used) = self.memory_reading(host)?;
        let age = now.as_millis().saturating_sub(at.as_millis());
        (age <= FRESH_MS).then_some(used)
    }

    /// The live jobs on `host` as the walk at `now` charges their memory.
    fn live_on(&self, host: &HostId, now: FarmTime) -> Vec<Live> {
        let here = self.book.live.values().filter(|held| held.host == *host);
        let live = here.map(|held| Live {
            key: held.memory_key.clone(),
            flat: held.memory_bytes,
            started_ms: held.started_ms,
            age: held.started_ms.map(|at| now.as_millis().saturating_sub(at)),
        });
        live.collect()
    }

    /// `L` of `host`, whose live jobs are `live`: the scheduler's sum of every lease's flat
    /// memory and the VMs' booked memory, less the flat bookings of the jobs.
    fn leases_on(&self, host: &HostId, live: &[Live]) -> u64 {
        let flat = live
            .iter()
            .map(|job| job.flat)
            .fold(0u64, u64::saturating_add);
        self.sched.load_view(&map::worker(host)).map_or(0, |view| {
            let all = view
                .predicted_memory_bytes
                .saturating_add(view.vm_memory_bytes);
            all.saturating_sub(flat)
        })
    }

    /// The charge by remaining maximum of a host running `live` beside `leases`, which can book
    /// `limit` and whose fresh reading showed `used`, as the walk at `now` finds it.
    fn charge_of(
        &mut self,
        live: &[Live],
        leases: u64,
        (limit, used): (u64, u64),
        now: FarmTime,
    ) -> HostCharge {
        let (mut jobs, mut seen) = (0u64, leases);
        for job in live {
            let read = |curve: Option<&MemoryCurve>| {
                let age = job.age.unwrap_or(0);
                let remaining = curve.map_or(job.flat, |curve| curve.remaining_max(age));
                let present = job
                    .age
                    .map_or(0, |age| curve.map_or(job.flat, |curve| curve.present(age)));
                (remaining, present)
            };
            let (remaining, present) = match &job.key {
                Some(key) => self.with_memory_charge((key, job.flat), now, read),
                None => read(None),
            };
            jobs = jobs.saturating_add(remaining);
            seen = seen.saturating_add(present);
        }
        HostCharge {
            jobs,
            leases,
            residual: used.saturating_sub(seen),
            limit,
        }
    }

    /// The table of a host running `live` beside `leases`, which can book `limit` and whose fresh
    /// reading, taken at `read_ms`, showed `used`, as the walk at `now` finds it: each job charged
    /// its row at its age (a job not started, its age-0 row), and the reading netted of slot 0 of
    /// the jobs that had started by the time it was taken (a job started since holds nothing the
    /// reading saw). A job partway into a slot of its age reaches the next one before the table's
    /// next slot, so each of its slots is charged the larger of its row there and at the next
    /// ([`held_ahead`]).
    fn room_of(
        &mut self,
        live: &[Live],
        (leases, read_ms): (u64, u64),
        (limit, used): (u64, u64),
        now: FarmTime,
    ) -> MemoryRoom {
        let mut room = MemoryRoom {
            jobs: vec![0; CURVE_SLOTS],
            leases,
            residual: 0,
            limit,
        };
        let mut seen = leases;
        for job in live {
            let age = job.age.unwrap_or(0);
            let row = held_ahead(self.memory_row(job.key.as_ref(), job.flat, age, now), age);
            let now_held = row.first().copied().unwrap_or(0);
            let read = job.started_ms.is_some_and(|started| started <= read_ms);
            seen = seen.saturating_add(if read { now_held } else { 0 });
            room.add(&row);
        }
        room.residual = used.saturating_sub(seen);
        room
    }

    /// The hosts of `free` whose memory `walker` fits by curve: those whose memory the walk does
    /// not judge by its jobs' curves, and those whose table it fits at every slot, by its own
    /// curve from age 0. Each host it does not fit is refused as `memory-curve` with the first
    /// slot over.
    pub(super) fn by_memory_curve<'a>(
        &mut self,
        walker: &Walker,
        free: Vec<&'a HostId>,
        now: FarmTime,
    ) -> Vec<&'a HostId> {
        if self.remaining.rooms.is_empty() {
            return free;
        }
        let row = self.queued_row(walker, now);
        let mut fitted = Vec::with_capacity(free.len());
        for host in free {
            let refusal = self
                .remaining
                .rooms
                .get(host)
                .and_then(|room| room.first_over(&row));
            match refusal {
                Some(refusal) => self.book_refusal(&walker.job, map::worker(host), refusal),
                None => fitted.push(host),
            }
        }
        fitted
    }

    /// What the queued `walker` is charged at each slot of its age from 0: its class's row at
    /// age 0 when it left its memory at 0, else its flat memory booking at every slot.
    fn queued_row(&mut self, walker: &Walker, now: FarmTime) -> Vec<u64> {
        let key = self.memory_key_of(&walker.job);
        self.memory_row(key.as_ref(), walker.charge.memory_bytes, 0, now)
    }

    /// Adds `walker`, placed on `host` at `now`, to the host's table at its age-0 row, when the
    /// walk judges the host's memory by its jobs' curves.
    pub(super) fn placed_by_memory_curve(&mut self, walker: &Walker, host: &HostId, now: FarmTime) {
        if !self.remaining.rooms.contains_key(host) {
            return;
        }
        let row = self.queued_row(walker, now);
        let room = self.remaining.rooms.get_mut(host);
        room.into_iter().for_each(|room| room.add(&row));
    }

    /// Tells the scheduler what the walk judges itself of `operation`: the CPU of the curve hosts
    /// of `cpu` ([`Engine::judge_cpu`]), and the memory of the hosts of `offered` (the hosts of
    /// both of its tries) whose memory the walk judges by its jobs' curves: the walk did
    /// ([`Engine::by_memory_curve`]).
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
#[path = "memory_full_curve_tests.rs"]
mod full_curve_tests;

#[cfg(test)]
#[path = "memory_room_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "memory_room_pass_tests.rs"]
mod pass_tests;
