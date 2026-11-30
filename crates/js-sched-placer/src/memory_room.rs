//! Memory booked by each running job's remaining maximum (`docs/design/memory-over-time.md`,
//! sections 2, 3 and 5): under `--placement-curves on`, on the memory curve hosts (every host that
//! books CPU by curve, unless `--memory-curve-hosts` narrows them:
//! [`crate::curves::MemoryCurveHosts`]), a host's memory is judged by its memory charge, not by
//! the sum of its jobs' flat memory bookings; under `shadow` and `on` the memory shadow counts
//! what that charge would have placed, on every host ([`super::memory_shadow`]).
//!
//! At each walk, each open host the room holds to a memory capacity and whose last reading is at
//! most [`FRESH_MS`] old has a charge `H = S + L + R` ([`HostCharge`]):
//! - `S`, its live jobs' remaining maxima ([`js_sizing::MemoryCurve::remaining_max`] at each job's
//!   age; the age-0 charge for a job placed and not started), each the job's flat memory booking
//!   when its class has kept no memory run ([`crate::sizes::JobSizes::memory_charge_of`]) or the
//!   job named its memory;
//! - `L`, the leases on the host that are not jobs (action leases and VMs), at the flat memory the
//!   scheduler charges them: its sum of every lease's flat memory and the VMs' booked memory, less
//!   the flat bookings of the host's jobs;
//! - `R`, what the reading showed beyond the started jobs' present figures
//!   ([`js_sizing::MemoryCurve::present`]) and `L`, never below 0. A job placed and not started
//!   holds nothing the reading saw, so it adds nothing to that sum.
//!
//! A job's present figure is never above its remaining maximum
//! ([`js_sizing::MemoryCurve::present`]), so `H` is never below the reading. The remaining
//! maximum is a 90th percentile of what the class's runs held (`docs/design/memory-over-time.md`,
//! section 2), so a job that holds more than it is charged shows in `R`.
//! The reading the placer is given holds no swap in use (the agents report it, but the registry
//! keeps it beside the load for the hosts listing), so `R` reads the non-file memory alone.
//!
//! On a memory curve host under `on`, the room holds the host's memory to
//! `(schedulable memory + F).saturating_sub(H)` for the rest of the pass, `F` being the flat
//! bookings its line held ([`crate::room::Room::judge_memory`]), and the store is handed the same
//! capacity ([`Engine::commit_capacity`]): the store's own test of its flat sum is then
//! `H + the walk's placements + the new flat booking <= schedulable memory`. A queued job is tested
//! by its flat booking, and a host it fills is refused as `memory-curve`. The scheduler is told
//! that it does not judge such a host's memory ([`js_sched::Scheduler::set_memory_judged`]): none
//! of its memory tests of the job is made there, the flat memory guard included. A memory curve
//! host with no fresh reading, a host the settings do not book for memory, and every host under
//! `shadow` keep the flat test. The
//! stored booking stays the flat one in every mode.

use std::collections::{BTreeMap, BTreeSet};

use js_sizing::{Key, MemoryCurve};
use js_types::HostId;
use js_types::sched::{FarmTime, OperationId, WorkerId};

use super::Engine;
use super::memory_shadow::FRESH_MS;
use crate::map;
use crate::sizes::Curves;

/// A host's memory charge by remaining maximum at a walk, `H = S + L + R`, and the memory it can
/// book.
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

/// What the remaining maximum keeps for the walk under way.
#[derive(Debug, Default)]
pub(super) struct RemainingBook {
    /// The memory curve each class charges by remaining maximum for a flat booking, as the walk
    /// read it (`None`: the class books flat).
    curves: BTreeMap<(Key, u64), Option<MemoryCurve>>,
    /// The charge of each host of the walk the room holds to a memory capacity and whose last
    /// reading is fresh.
    pub(super) charges: BTreeMap<HostId, HostCharge>,
    /// The hosts whose memory the walk judges by remaining maximum, as the scheduler names them.
    judged: BTreeSet<WorkerId>,
}

/// What a live job adds to its host's charge: its remaining maximum to `S`, and, once started,
/// its present figure to the sum `R` is measured beyond.
struct Held {
    remaining: u64,
    present: u64,
    flat: u64,
}

impl Engine {
    /// Whether the walk judges `host`'s memory by remaining maximum when it has a fresh reading:
    /// the mode is on, the settings book it for memory and it books CPU by curve.
    fn books_memory_by_curve(&self, host: &HostId) -> bool {
        let named = self.curve.memory_hosts.books(host) & self.curve.hosts.books(host);
        (self.curves == Curves::On) & named
    }

    /// The memory curve `key`'s class charges by remaining maximum for a flat booking of `flat`
    /// at `now`, read once a walk; `None` when it books flat.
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

    /// The age-0 charge of a job of `key`'s class (`None`: a job that named its memory) booking
    /// `flat` at `now`: its class's remaining maximum at age 0, or `flat`.
    pub(super) fn age0_charge(&mut self, key: Option<&Key>, flat: u64, now: FarmTime) -> u64 {
        let curve = key.and_then(|key| self.memory_charge(key, flat, now));
        curve.map_or(flat, |curve| curve.age0())
    }

    /// Begins the remaining maximum's walk at `now` over `hosts`: the charge of each host the room
    /// holds to a memory capacity and whose last reading is fresh, and, under `on`, the room
    /// holding each such host the settings name to its charge.
    pub(super) fn begin_remaining_walk(&mut self, hosts: &[&HostId], now: FarmTime) {
        self.remaining.curves.clear();
        self.remaining.judged.clear();
        let mut charges = BTreeMap::new();
        for host in hosts {
            let limit = self.room.memory_capacity(host);
            let used = self.fresh_reading(host, now);
            if let Some((limit, used)) = limit.zip(used) {
                charges.insert((*host).clone(), self.charge_of(host, (limit, used), now));
            }
        }
        for (host, charge) in &charges {
            if self.books_memory_by_curve(host) {
                self.room.judge_memory(host, charge.held());
                self.remaining.judged.insert(map::worker(host));
            }
        }
        self.remaining.charges = charges;
    }

    /// The last reading of `host`, when it is at most [`FRESH_MS`] old at `now`: the memory it
    /// showed in use.
    fn fresh_reading(&self, host: &HostId, now: FarmTime) -> Option<u64> {
        let (at, used) = self.memory_reading(host)?;
        let age = now.as_millis().saturating_sub(at.as_millis());
        (age <= FRESH_MS).then_some(used)
    }

    /// The charge of `host`, which can book `limit` and whose fresh reading showed `used`, as the
    /// walk at `now` finds it.
    fn charge_of(&mut self, host: &HostId, (limit, used): (u64, u64), now: FarmTime) -> HostCharge {
        let here = self.book.live.values().filter(|held| held.host == *host);
        let jobs: Vec<(Option<Key>, u64, Option<u64>)> = here
            .map(|held| {
                let age = held.started_ms.map(|at| now.as_millis().saturating_sub(at));
                (held.memory_key.clone(), held.memory_bytes, age)
            })
            .collect();
        let mut held = Vec::with_capacity(jobs.len());
        for (key, flat, age) in jobs {
            let curve = key.and_then(|key| self.memory_charge(&key, flat, now));
            let remaining = curve
                .as_ref()
                .map_or(flat, |curve| curve.remaining_max(age.unwrap_or(0)));
            let present = age.map_or(0, |age| {
                curve.as_ref().map_or(flat, |curve| curve.present(age))
            });
            held.push(Held {
                remaining,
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
        HostCharge {
            jobs: sum(|held| held.remaining),
            leases,
            residual: used.saturating_sub(seen),
            limit,
        }
    }

    /// Tells the scheduler what the walk judges itself of `operation`: the CPU of the curve hosts
    /// of `cpu` ([`Engine::judge_cpu`]), and the memory of the hosts of `offered` (the hosts of
    /// both of its tries) whose memory the walk judges by remaining maximum: the room did
    /// ([`Engine::room_fits`]).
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
#[path = "memory_room_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "memory_room_pass_tests.rs"]
mod pass_tests;
