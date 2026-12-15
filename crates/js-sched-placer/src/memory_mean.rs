//! The mean memory charge (`docs/design/memory-host-charge.md`, section 1): each host's memory
//! charged as the recency-weighted mean of what its jobs' classes recently used, with no margin
//! of any kind. It is the one memory charge: every host whose memory the walk judges slot by slot
//! and whose agent reported a swap behind it is charged by it ([`super::memory_room`]), and under
//! `--placement-curves shadow` and `on` every other host with a memory capacity and a fresh
//! reading has it computed for the memory shadow's counts ([`super::memory_shadow`]).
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
//! A queued job is charged `b(k)` from age 0 ([`Engine::mean_age0`]), and a host fits it when
//! `H(k) + b(k)` is within the host's schedulable memory at every slot. A placement adds the job's
//! charge from age 0 to its host's `H`, at once.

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

impl Engine {
    /// The mean charge of `host`, which can book `limit` and whose fresh reading showed `used`,
    /// as the walk at `now` finds it. With it, each of the host's jobs' part in `S`, for what a
    /// refusal of the host says filled its charge ([`Part`]): its mean row before its report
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
}

#[cfg(test)]
#[path = "memory_mean_tests.rs"]
mod tests;
