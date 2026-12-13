//! The mean memory charge (`docs/design/memory-host-charge.md`, section 1): each host's memory
//! charged as the recency-weighted mean of what its jobs' classes recently used, with no margin
//! of any kind.
//!
//! It places on the hosts whose memory the walk judges slot by slot and whose agent reported swap
//! and zswap on (section 6, step C, [`super::memory_room`]): there the walk's charge of the host
//! is [`Engine::mean_charge_of`]'s, and a queued job is tested by [`Engine::mean_age0`]. On every
//! other host it is the shadow of step B below: under `--placement-curves shadow` and `on`,
//! beside today's memory test, what it would have placed; nothing that shadow computes reaches a
//! placement, a refusal or an agent.
//!
//! At each walk, each open host the room holds to a memory capacity and whose last reading is at
//! most [`FRESH_MS`](super::memory_shadow::FRESH_MS) old has a charge
//! `H(k) = L + R + sum_j b_j(k)` at each of the [`MEMORY_SLOTS`] slots `k` ahead
//! ([`HostCharge`]):
//! - `b_j(k)`, what its live job `j` is charged ([`Engine::mean_row_of`]): for a job of a class
//!   with a kept memory run, `max(m_j(k), h_j x s_j(k))`
//!   ([`js_sizing::MemoryCurve::mean_charge`]): `m_j` its mean row by run over the kept runs that
//!   reached its age, `h_j` what it reports holding by a fresh report from the host (0 without
//!   one), `s_j` the share by weight of those runs still running; what it reports at every slot
//!   when no kept run reached its age, its flat figure when it has no fresh report; its flat
//!   figure at every slot when its class has kept no memory run; what it named at every slot
//!   when it named its memory. No class floor raises it. The flat figure is the mean of its
//!   class's last 32 peaks, else of its fallback class's, else of its client's, else the
//!   server's cold memory ([`crate::sizes::JobSizes::mean_memory_of`]); its flat booking while
//!   no host's bounds are known.
//! - `L`, the host's leases that are not jobs, at the flat memory the scheduler charges them, as
//!   the memory charge counts them ([`super::memory_room`]).
//! - `R`, what the reading showed beyond `L` and what the jobs it saw hold, carried to every slot:
//!   each job that started by the reading counts its fresh report, at most its charge now, else
//!   its charge now. So `H(0)` is never below the reading.
//!
//! A queued job is charged `b(k)` from age 0, and a host fits it when `H(k) + b(k)` is within the
//! host's schedulable memory at every slot. Each placement is one of three: `later` when its host
//! has a charge `H` the job does not fit; `sooner` when, at an earlier walk, the job was placed
//! nowhere while it fitted the charge of a host today's memory test refused (by the flat booking,
//! or by the memory charge on a host the walk judges by it); else `same`. A job placed nowhere
//! while it fits such a host is one the mean charge would have placed. A placement adds the job's
//! charge from age 0 to its host's `H`, at once; a job only the mean charge would have placed
//! adds nothing. Each walk that counted anything logs one line: its placements sooner (with the
//! milliseconds they waited), later and same, and the jobs the mean charge would have placed with
//! their charge now.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{Booked, JobId};
use js_sizing::MEMORY_SLOTS;
use js_types::HostId;
use js_types::sched::FarmTime;
use tracing::info;

use super::Engine;
use super::curve_room::LiveJob;
use super::jobs_walker::Walker;
use super::memory_room::HostCharge;
use super::memory_terms::Part;
use crate::map;
use crate::sizes::{MeanKeys, day_of};

/// One mebibyte, the unit of the line.
const MIB: u64 = 1 << 20;

/// What the mean charge keeps beside the scheduler.
#[derive(Debug, Default)]
pub(super) struct MeanBook {
    /// The charge `H` of each host of the walk under way the room holds to a memory capacity and
    /// whose last reading is fresh, with the walk's placements on it.
    pub(super) charges: BTreeMap<HostId, HostCharge>,
    /// Each queued job placed nowhere while its mean charge fitted a host today's memory test
    /// refused, with the walk time of the first such round.
    since: BTreeMap<JobId, FarmTime>,
    /// What the walk under way, or the last walk, counted.
    pub(super) pass: MeanPass,
}

/// What a walk counted of the mean charge, for its line.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(super) struct MeanPass {
    /// Placements the mean charge would have made at an earlier walk.
    pub(super) sooner: u64,
    /// The milliseconds those placements waited since the mean charge would have made them.
    pub(super) sooner_ms: u64,
    /// Placements on a host whose charge `H` the job does not fit.
    pub(super) later: u64,
    /// Every other placement.
    pub(super) same: u64,
    /// Jobs placed nowhere that fit the charge of a host today's memory test refused.
    pub(super) would_place: u64,
    /// Their charge now (at slot 0), together.
    pub(super) would_place_bytes: u64,
}

/// How a round's job fares by the mean charge, judged before the round places it.
#[derive(Debug)]
pub(super) struct MeanJudged {
    /// Its charge at each slot from age 0, which a placement adds to its host's `H`.
    pub(super) row: Vec<u64>,
    /// Whether it fits the charge of a host today's memory test refuses it.
    fits: bool,
}

impl Engine {
    /// Begins the mean charge's walk at `now` over `hosts`: the charge of each host the room
    /// holds to a memory capacity and whose last reading is fresh. The walk's counts start at 0.
    pub(super) fn begin_mean_walk(&mut self, hosts: &[&HostId], now: FarmTime) {
        self.memory.mean.pass = MeanPass::default();
        let mut charges = BTreeMap::new();
        for host in hosts {
            let limit = self.room.memory_capacity(host);
            let used = self.fresh_reading(host, now);
            if let Some((limit, used)) = limit.zip(used) {
                let (charge, _) = self.mean_charge_of(host, (limit, used), now);
                charges.insert((*host).clone(), charge);
            }
        }
        self.memory.mean.charges = charges;
    }

    /// Forgets the time of each job the queue no longer holds: each not in `queued`.
    pub(super) fn keep_mean_since(&mut self, queued: &BTreeSet<&JobId>) {
        self.memory.mean.since.retain(|job, _| queued.contains(job));
    }

    /// The mean charge of `host`, which can book `limit` and whose fresh reading showed `used`,
    /// as the walk at `now` finds it. With it, each of the host's jobs' part in `S`, for what a
    /// refusal of the host says filled its charge ([`Part`]): its mean row before its report
    /// raised it as the base, and no class floor.
    pub(super) fn mean_charge_of(
        &mut self,
        host: &HostId,
        (limit, used): (u64, u64),
        now: FarmTime,
    ) -> (HostCharge, Vec<Part>) {
        let here = self.book.live.iter().filter(|(_, held)| held.host == *host);
        let jobs: Vec<((JobId, LiveJob), Option<u64>)> = here
            .map(|(job, held)| {
                let now_held = self.held_now(job, host, now);
                ((job.clone(), held.clone()), now_held)
            })
            .collect();
        let read_ms = self.memory_reading(host).map(|(at, _)| at.as_millis());
        let mut charge = HostCharge {
            jobs: vec![0; MEMORY_SLOTS],
            leases: 0,
            residual: 0,
            limit,
        };
        let (mut flat, mut present) = (0u64, 0u64);
        let mut parts = Vec::new();
        for ((job, held), now_held) in jobs {
            let age = held
                .started_ms
                .map_or(0, |at| now.as_millis().saturating_sub(at));
            let flat_row = || (vec![held.memory_bytes; MEMORY_SLOTS], false);
            let ((row, curved), base) = match &held.mean_keys {
                Some(keys) => {
                    let booked = held.memory_bytes;
                    let row = self.mean_row_by(keys, (age, now_held), booked, now);
                    let (base, _) = self.mean_row_by(keys, (age, None), booked, now);
                    (row, base)
                }
                None => (flat_row(), flat_row().0),
            };
            // Only a job the reading saw is netted from it: one started since holds memory the
            // reading does not show yet.
            let seen = held.started_ms.zip(read_ms);
            if seen.is_some_and(|(at, read)| at <= read) {
                let charged = row.first().copied().unwrap_or(0);
                let holds = now_held.map_or(charged, |held| held.min(charged));
                present = present.saturating_add(holds);
            }
            flat = flat.saturating_add(held.memory_bytes);
            charge.add(&row);
            parts.push(Part {
                job,
                class: held.memory_class.clone(),
                age_ms: held.started_ms.map(|_| age),
                ahead: row,
                base,
                curved,
                held: now_held,
                floors: false,
            });
        }
        charge.leases = self.sched.load_view(&map::worker(host)).map_or(0, |view| {
            let all = view
                .predicted_memory_bytes
                .saturating_add(view.vm_memory_bytes);
            all.saturating_sub(flat)
        });
        charge.residual = used.saturating_sub(present.saturating_add(charge.leases));
        (charge, parts)
    }

    /// What a job whose flat figure `keys` read, `age_ms` old (0: queued, or placed and not
    /// started), that reports holding `now_held` by a fresh report and books `booked` flat, is
    /// charged at each slot ahead at `now` (the module docs).
    pub(super) fn mean_row_of(
        &mut self,
        keys: &MeanKeys,
        (age_ms, now_held): (u64, Option<u64>),
        booked: u64,
        now: FarmTime,
    ) -> Vec<u64> {
        self.mean_row_by(keys, (age_ms, now_held), booked, now).0
    }

    /// [`Engine::mean_row_of`], with whether the row is its class's mean row (else its report or
    /// its flat figure at every slot).
    fn mean_row_by(
        &mut self,
        keys: &MeanKeys,
        (age_ms, now_held): (u64, Option<u64>),
        booked: u64,
        now: FarmTime,
    ) -> (Vec<u64>, bool) {
        let flat = self.sizes.mean_memory_of(keys, day_of(now));
        let flat = flat.unwrap_or(booked);
        let curve = self.memory_charge(&keys.own, booked, now);
        match curve.map(|curve| curve.mean_charge(age_ms, now_held)) {
            Some(Some(row)) => (row, true),
            // It has outlived every kept run of its class.
            Some(None) => (vec![now_held.unwrap_or(flat); MEMORY_SLOTS], false),
            None => (vec![flat; MEMORY_SLOTS], false),
        }
    }

    /// What the queued `job` of the walk under way, booking `booked` flat, is charged at each slot
    /// from age 0 at `now` by the mean charge: its mean row from age 0 when it left its memory at
    /// 0 ([`Engine::mean_row_of`]), else `booked` at every slot.
    pub(super) fn mean_age0(&mut self, job: &JobId, booked: u64, now: FarmTime) -> Vec<u64> {
        match self.mean_keys_of(job) {
            Some(keys) => self.mean_row_of(&keys, (0, None), booked, now),
            None => vec![booked; MEMORY_SLOTS],
        }
    }

    /// How `walker` fares by the mean charge on the hosts of `room` in `capable` where no
    /// allocation holds a host port it declares, `age0` being its memory charge from age 0: its
    /// mean charge from age 0, and whether that fits the charge `H` of a host that has room for
    /// it on every other axis and that today's memory test refuses.
    pub(super) fn judge_mean(
        &mut self,
        walker: &Walker,
        (room, capable): (&BTreeSet<HostId>, &BTreeSet<&HostId>),
        age0: &[u64],
        now: FarmTime,
    ) -> MeanJudged {
        let row = self.mean_age0(&walker.job, walker.charge.memory_bytes, now);
        let hosts = room.iter().filter(|host| capable.contains(host));
        let hosts = hosts.filter(|host| !self.port_held_on(host, &walker.host_ports));
        let mut refused = hosts
            .filter(|host| self.room.fits_without_memory(host, walker.booked))
            .filter(|host| self.refused_today(host, walker.booked, (age0, &row)));
        let charges = &self.memory.mean.charges;
        let fits = refused.any(|host| charges.get(host).is_some_and(|charge| charge.fits(&row)));
        MeanJudged { row, fits }
    }

    /// Whether the memory test the walk makes refuses a job that books `booked` and is charged
    /// `age0` from age 0 by today's charge and `row` by the mean charge on `host`: the flat
    /// booking ([`crate::room::Room::memory_refusal`]), or, on a host the walk judges by the memory
    /// charge, that charge, by `row` on a host it charges by the mean charge.
    fn refused_today(&self, host: &HostId, booked: Booked, (age0, row): (&[u64], &[u64])) -> bool {
        let flat = self.room.memory_refusal(host, booked).is_some();
        let own = if self.charged_by_mean(host) {
            row
        } else {
            age0
        };
        let charge = self.remaining.charges.get(host);
        let fits = charge.is_some_and(|charge| charge.fits(own));
        flat | (self.judges_memory(host) & !fits)
    }

    /// Records the round of `job` that `judged` judged and that placed it on `host` (`None`:
    /// nowhere) at `now`, by the mean charge (the module docs).
    pub(super) fn mean_decided(
        &mut self,
        job: &JobId,
        judged: &MeanJudged,
        host: Option<&HostId>,
        now: FarmTime,
    ) {
        let book = &mut self.memory.mean;
        let Some(host) = host else {
            if judged.fits {
                book.since.entry(job.clone()).or_insert(now);
                let pass = &mut book.pass;
                pass.would_place = pass.would_place.saturating_add(1);
                let charged = judged.row.first().copied().unwrap_or(0);
                pass.would_place_bytes = pass.would_place_bytes.saturating_add(charged);
            }
            return;
        };
        let since = book.since.remove(job);
        let over = book.charges.get_mut(host).is_some_and(|charge| {
            let over = !charge.fits(&judged.row);
            charge.add(&judged.row);
            over
        });
        let pass = &mut book.pass;
        match (over, since) {
            (true, _) => pass.later = pass.later.saturating_add(1),
            (false, Some(since)) => {
                let waited = now.as_millis().saturating_sub(since.as_millis());
                pass.sooner = pass.sooner.saturating_add(1);
                pass.sooner_ms = pass.sooner_ms.saturating_add(waited);
            }
            (false, None) => pass.same = pass.same.saturating_add(1),
        }
    }

    /// Ends the mean charge's walk: logs what it counted, when it counted anything.
    pub(super) fn end_mean_walk(&self) {
        let pass = self.memory.mean.pass;
        if pass == MeanPass::default() {
            return;
        }
        info!(
            target: "js_sched_placer::sizes::profile",
            sooner = pass.sooner,
            sooner_ms = pass.sooner_ms,
            later = pass.later,
            same = pass.same,
            would_place = pass.would_place,
            would_place_mib = pass.would_place_bytes / MIB,
            "placement curves: what the mean memory charge would have placed in this pass"
        );
    }
}

#[cfg(test)]
#[path = "memory_mean_tests.rs"]
mod tests;
