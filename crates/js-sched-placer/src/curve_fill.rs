//! How full a host would be with a job added, by both curves, and from when a job's memory fits a
//! host whose memory the walk judges by curve.
//!
//! A job's **fill** of a host is the larger of the share of the host's CPU limit its fullest CPU
//! slot would take with the job ([`HostTable::fullest`]) and the share of its schedulable memory
//! its fullest memory slot would take, on a host whose memory the walk judges by curve
//! ([`HostCharge`]); a host whose memory the room judges counts its CPU alone. A job's **memory
//! start** on such a host is the first slot from now from which its memory charge from age 0 fits
//! the running jobs' memory charges at every slot ahead.
//!
//! A job that waits holds the host where it fits first, its CPU curve and its memory charge both
//! ([`Engine::reservation`]), and of the hosts with that start the one it would fill least; with no
//! host whose start it can tell, the curve host it would fill least. Held instead at start 0 on the
//! first curve host in the walk's order, as soon as no host had room for its memory now, each job
//! of much memory and little CPU that waited drained the same host: that host took nothing behind
//! it, its cores idled, and it came to hold the jobs of most memory one after another while the
//! other hosts ran the rest.
//!
//! A fill is compared exactly, as a fraction: a replay of the walk ranks the same way every time.

use std::cmp::Ordering;

use js_sizing::{MEMORY_SLOTS, START_SLOTS, memory_slot, memory_slot_ms};
use js_types::HostId;
use js_types::sched::FarmTime;

use super::super::jobs_walker::Walker;
use super::super::memory_room::HostCharge;
use super::{Engine, HostTable, booking_of};

/// `used / limit`, compared exactly; a limit of 0 is taken as 1.
#[derive(Clone, Copy, Debug)]
pub(in crate::engine) struct Fill {
    used: u64,
    limit: u64,
}

impl Fill {
    /// `used` of `limit`.
    fn new(used: u64, limit: u64) -> Self {
        Self {
            used,
            limit: limit.max(1),
        }
    }
}

impl Ord for Fill {
    fn cmp(&self, other: &Self) -> Ordering {
        // `a / b` against `c / d`, with `b` and `d` above 0, is `a * d` against `c * b`; a product
        // of two `u64`s fits a `u128`.
        (u128::from(self.used) * u128::from(other.limit))
            .cmp(&(u128::from(other.used) * u128::from(self.limit)))
    }
}

impl PartialOrd for Fill {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}

impl PartialEq for Fill {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}

impl Eq for Fill {}

impl HostTable {
    /// The share of the host's limit its fullest slot takes with `booking` added.
    fn fill(&self, booking: &[u64]) -> Fill {
        Fill::new(self.fullest(&self.held(booking)), self.limit)
    }
}

impl HostCharge {
    /// The share of the host's schedulable memory its fullest slot of `H(k) + B(k)` takes, `B`
    /// being `booking`; a slot past either reads the last of `H` and nothing of `B`.
    fn fill(&self, booking: &[u64]) -> Fill {
        let slots = 0..self.jobs.len().max(booking.len()).max(1);
        let at = |slot: usize| {
            let new = booking.get(slot).copied().unwrap_or(0);
            self.held_at(slot).saturating_add(new)
        };
        let fullest = slots.map(at).max().unwrap_or(0);
        Fill::new(fullest, self.limit)
    }

    /// The first slot from now, in slots of 2 s, from which a job charged `booking` at each slot
    /// of its age fits at every slot: `H` read over every slot each slot of `booking` overlaps
    /// once shifted (a slot past the last reads the last), plus `B` there, within the host's
    /// schedulable memory. `None` when it fits from no slot of the first 128 s.
    fn earliest(&self, booking: &[u64]) -> Option<usize> {
        let fits_from = |start: &usize| {
            let from_ms = memory_slot_ms(*start).0;
            let fits = |(slot, new): (usize, &u64)| {
                let (begin, end) = memory_slot_ms(slot);
                let first = memory_slot(from_ms.saturating_add(begin));
                let last = end.map_or(MEMORY_SLOTS - 1, |end| {
                    memory_slot(from_ms.saturating_add(end).saturating_sub(1))
                });
                let held = (first..=last).map(|slot| self.held_at(slot)).max();
                held.unwrap_or(0).saturating_add(*new) <= self.limit
            };
            booking.iter().enumerate().all(fits)
        };
        (0..START_SLOTS).find(fits_from)
    }
}

impl Engine {
    /// What `walker` is charged of memory at each slot from age 0 at `now`, its remaining row
    /// ([`Engine::remaining_age0`]), when the walk judges the memory of some host of `hosts`; empty
    /// when it judges none of theirs.
    pub(in crate::engine) fn memory_booking(
        &mut self,
        walker: &Walker,
        hosts: &[&HostId],
        now: FarmTime,
    ) -> Vec<u64> {
        if !hosts.iter().any(|host| self.judges_memory(host)) {
            return Vec::new();
        }
        let (row, _) = self.remaining_age0(&walker.job, walker.charge.memory_bytes, now);
        row
    }

    /// The first slot from now, in slots of 2 s, from which `memory`, what a job is charged at each
    /// slot of its age ([`Engine::memory_booking`]), fits `host`, on a host whose memory the walk
    /// judges ([`HostCharge`]); `None` when it fits from no slot of the first 128 s, and on a host
    /// the walk refuses for want of swap ([`Engine::refuses_unswapped`]). 0 on any other host,
    /// whose memory the room judges.
    pub(in crate::engine) fn memory_start(&self, host: &HostId, memory: &[u64]) -> Option<usize> {
        if self.refuses_unswapped(host) {
            return None;
        }
        let charge = self.remaining.charges.get(host);
        let charge = charge.filter(|_| self.judges_memory(host));
        charge.map_or(Some(0), |charge| charge.earliest(memory))
    }

    /// How full `host` would be with `walker` added (the module's doc), its memory charged
    /// `memory` at each slot ([`Engine::memory_booking`]): the larger of its CPU fill, on a host
    /// with a CPU table in this walk, and its memory fill, on a host whose memory the walk judges;
    /// empty on a host with neither.
    pub(in crate::engine) fn fill_of(
        &self,
        walker: &Walker,
        host: &HostId,
        memory: &[u64],
    ) -> Fill {
        let flat = walker.request.resources.cpu_millis;
        let own = walker.curve.as_ref().map(|own| &own.curve);
        let table = self.book.tables.get(host);
        let cpu = table.map(|table| table.fill(&booking_of(own, flat)));
        let charge = self.remaining.charges.get(host);
        let charge = charge.filter(|_| self.judges_memory(host));
        let memory = charge.map(|charge| charge.fill(memory));
        let fills = cpu.into_iter().chain(memory);
        fills.max().unwrap_or(Fill::new(0, 1))
    }
}

#[cfg(test)]
#[path = "curve_fill_tests.rs"]
mod tests;
