//! The mean memory charge (`docs/design/memory-host-charge.md`, section 1): each host's memory
//! charged as the recency-weighted mean of what its jobs' classes recently used, with no margin
//! of any kind. It is the one memory charge: every host whose memory the walk judges slot by slot
//! and whose agent reported a swap behind it is charged by it ([`super::memory_room`]), and under
//! `--placement-curves shadow` and `on` every other host with a memory capacity and a fresh
//! reading has it computed for the memory shadow's counts ([`super::memory_shadow`]).
//!
//! At each walk, each open host the room holds to a memory capacity and whose last reading is at
//! most [`FRESH_MS`](super::memory_shadow::FRESH_MS) old (or, on a host whose memory the walk
//! judges, whose last reading is of any age) has a charge
//! `H(k) = L + R + sum_j b_j(k)` at each of the [`MEMORY_SLOTS`] slots `k` ahead
//! ([`HostCharge`]):
//! - `b_j(k)`, what its live job `j` (running, or placed and not started) is charged over the
//!   rest of its life ([`Read::Remaining`]): for a job of a class with a kept memory run,
//!   `max(r_j(k), h_j x s_j(k))` ([`js_sizing::MemoryCurve::remaining_charge`]): `r_j` the largest,
//!   over the ages of the job that slot `k` covers, of the mean by run of what the kept runs that
//!   reached its age and were still running at that age held there, `h_j` what it reports holding
//!   by a fresh report from the host (0 without one), `s_j` the share by weight of those runs still
//!   running; what it reports at every slot when no kept run reached its age, its flat figure when
//!   it has no fresh report; the larger of its flat figure and its report at every slot when its
//!   class has kept no memory run (its flat figure when it has no fresh report), so no job charged
//!   by its class is charged below what it reports holding; what it named at every slot when it
//!   named its memory. No class floor raises it. A job whose class has kept no memory
//!   run is charged its target class's runs in their place, when that class has kept one (the
//!   class its `size-class` label names beside its history key: its target and kind, whose runs
//!   are its sibling actions'). The flat figure is the mean of its class's last 32 peaks, else of
//!   its target class's, else of its fallback class's, else of its client's, else the server's
//!   cold memory ([`crate::sizes::JobSizes::mean_memory_of`]); its flat booking while no host's
//!   bounds are known.
//! - `L`, the host's leases that are not jobs, at the flat memory the scheduler charges them, as
//!   the memory charge counts them ([`super::memory_room`]).
//! - `R`, what the reading showed beyond `L` and what the jobs it saw hold, carried to every slot:
//!   each job that started by the reading counts its fresh report, at most its mean row now
//!   ([`Read::Instant`]: what its class's runs held at its age), else its mean row now. So `H(0)`
//!   is never below the reading.
//!
//! A queued job is tested by its own remaining row from age 0 ([`Engine::remaining_age0`]):
//! `r(k)`, at each age `k` the mean by run of what its class's kept runs still running there held
//! ([`js_sizing::MemoryCurve::remaining_charge`]), the row it is charged by once placed. A host
//! fits it when `H(k) + r(k)` is within the host's schedulable memory at every slot. A placement
//! then adds the same row to its host's `H`, at once, as the walks after charge it there.
//!
//! So a job is admitted only when the jobs already on the host, each second by second over the rest
//! of its life, and the new job's own row fit the limit together at every slot, and no placement
//! puts `H` over the limit at a slot by the row it is then charged. A slot
//! charges each running job what the runs of its class that lived to the age it will be there held
//! at that age, so the growth a job makes later is charged at the slots it is made in, a run that
//! ended does not lower what the runs still running hold, and the late peaks of jobs that reach
//! them at different times are not summed at one slot. The mean row, below the remaining row
//! where some runs had ended, nets the reading alone: it is what a job holds now, not what it is
//! charged ahead.

use js_jobs::JobId;
use js_sizing::MEMORY_SLOTS;
use js_types::HostId;
use js_types::sched::FarmTime;

use super::Engine;
use super::curve_room::LiveJob;
use super::memory_room::HostCharge;
use super::memory_terms::Part;
use crate::map;
use crate::sizes::{MeanKeys, day_of};

/// Which of its class's rows a job is charged by ([`Engine::row_of`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum Read {
    /// Its mean row: what the runs held at each age ahead
    /// ([`js_sizing::MemoryCurve::mean_charge`]). The reading is netted by it.
    Instant,
    /// Its remaining row: what the runs still running at each age ahead held there
    /// ([`js_sizing::MemoryCurve::remaining_charge`]). A job on a host, the walk's placements
    /// included, is charged by it, and a queued job is tested by it.
    Remaining,
}

impl Engine {
    /// The mean charge of `host`, which can book `limit` and whose reading showed `used`,
    /// as the walk at `now` finds it. With it, each of the host's jobs' part in `S`, for what a
    /// refusal of the host says filled its charge ([`Part`]): its remaining row before its report
    /// raised it as the base.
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
            let ((row, curved), base, instant) = match &held.mean_keys {
                Some(keys) => {
                    let booked = held.memory_bytes;
                    let by = |read| (keys, read, booked);
                    let row = self.row_of(by(Read::Remaining), (age, now_held), now);
                    let (base, _) = self.row_of(by(Read::Remaining), (age, None), now);
                    let instant = self.mean_row_of(keys, (age, now_held), booked, now);
                    (row, base, instant)
                }
                None => (flat_row(), flat_row().0, flat_row().0),
            };
            // Only a job the reading saw is netted from it: one started since holds memory the
            // reading does not show yet. It is netted by what it holds now, its report, else its
            // mean row now: not by what it is charged to hold later.
            let seen = held.started_ms.zip(read_ms);
            if seen.is_some_and(|(at, read)| at <= read) {
                let charged = instant.first().copied().unwrap_or(0);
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
    /// started), that reports holding `now_held` by a fresh report and books `booked` flat, holds
    /// at each slot ahead at `now` by its mean row ([`Read::Instant`], the module docs): the
    /// reading is netted by its first slot.
    pub(super) fn mean_row_of(
        &mut self,
        keys: &MeanKeys,
        (age_ms, now_held): (u64, Option<u64>),
        booked: u64,
        now: FarmTime,
    ) -> Vec<u64> {
        let by = (keys, Read::Instant, booked);
        self.row_of(by, (age_ms, now_held), now).0
    }

    /// What a job whose flat figure `keys` read, `age_ms` old, that reports holding `now_held`
    /// and books `booked` flat, is charged at each slot ahead at `now` by `read`, with whether the
    /// row is its class's (else its report or its flat figure at every slot): the class's row
    /// when a kept run reached its age; its report, else its flat figure, at every slot when it
    /// has outlived every kept run; when its class has kept none, the larger of its flat figure
    /// and its report at every slot, so it is never charged below what it reports holding. A
    /// class that has kept no memory run reads its target class's runs in their place.
    pub(super) fn row_of(
        &mut self,
        (keys, read, booked): (&MeanKeys, Read, u64),
        (age_ms, now_held): (u64, Option<u64>),
        now: FarmTime,
    ) -> (Vec<u64>, bool) {
        let flat = self.sizes.mean_memory_of(keys, day_of(now));
        let flat = flat.unwrap_or(booked);
        let curve = match (self.memory_charge(&keys.own, booked, now), &keys.target) {
            (None, Some(target)) => self.memory_charge(target, booked, now),
            (own, _) => own,
        };
        let row = curve.map(|curve| match read {
            Read::Instant => curve.mean_charge(age_ms, now_held),
            Read::Remaining => curve.remaining_charge(age_ms, now_held),
        });
        match row {
            Some(Some(row)) => (row, true),
            // It has outlived every kept run of its class: what it holds says more of what it
            // will hold than the peaks of runs that ended younger.
            Some(None) => (vec![now_held.unwrap_or(flat); MEMORY_SLOTS], false),
            // No kept run of its class or its target class: its flat figure stands for its row,
            // and its report, carried ahead, raises it as it raises a row.
            None => {
                let charge = now_held.map_or(flat, |held| held.max(flat));
                (vec![charge; MEMORY_SLOTS], false)
            }
        }
    }

    /// What the queued `job` of the walk under way, booking `booked` flat, is charged at each slot
    /// from age 0 at `now` once placed, and is tested by before: its remaining row from age 0
    /// ([`Read::Remaining`]) when it left its memory at 0 ([`Engine::row_of`]), else `booked` at
    /// every slot. With it, whether the row is a class's: its own, or its target class's.
    pub(super) fn remaining_age0(
        &mut self,
        job: &JobId,
        booked: u64,
        now: FarmTime,
    ) -> (Vec<u64>, bool) {
        match self.mean_keys_of(job) {
            Some(keys) => {
                let by = (&keys, Read::Remaining, booked);
                self.row_of(by, (0, None), now)
            }
            None => (vec![booked; MEMORY_SLOTS], false),
        }
    }
}

#[cfg(test)]
#[path = "memory_mean_tests.rs"]
mod tests;
