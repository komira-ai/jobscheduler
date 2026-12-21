//! How full a host would be with a job added, by both sums, and from when a job's memory fits a
//! host whose memory the walk judges by its sum.
//!
//! A job's **fill** of a host is the larger of the share of the host's CPU limit its sum would take
//! at its fullest with the job ([`HostTable::fullest`]) and the share of its schedulable memory
//! its memory sum would take at its fullest with the job, on a host whose memory the walk judges
//! ([`HostCharge::fullest`]); a host whose memory the room judges counts its CPU alone. A job's
//! **memory start** on such a host is the first moment from now from which its memory curve fits the
//! host's memory sum at every point of it above 0 ([`HostCharge::earliest`]); its **start** on a
//! host is the first moment from which both curves fit their sums ([`Engine::start_on`]).
//!
//! A job that waits holds the host where it fits first, its CPU curve and its memory curve both
//! ([`Engine::reservation`]), and of the hosts with that start the one it would fill least; with no
//! host whose start it can tell, the curve host it would fill least. Held instead at start 0 on the
//! first curve host in the walk's order, as soon as no host had room for its memory now, each job
//! of much memory and little CPU that waited drained the same host: that host took nothing behind
//! it, its cores idled, and it came to hold the jobs of most memory one after another while the
//! other hosts ran the rest.
//!
//! A fill is compared exactly, as a fraction: a replay of the walk ranks the same way every time.
//!
//! [`HostCharge::fullest`]: super::super::memory_room::HostCharge::fullest
//! [`HostCharge::earliest`]: super::super::memory_room::HostCharge::earliest

use std::cmp::Ordering;

use js_sizing::JobCurve;
use js_types::HostId;

use super::super::jobs_walker::Walker;
use super::{CpuStart, Engine, HostTable};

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
    /// The share of the host's limit its sum takes at its fullest with `term` added.
    fn fill(&self, term: &JobCurve) -> Fill {
        Fill::new(self.fullest(term), self.limit())
    }
}

impl Engine {
    /// The first start at or after `from_ms`, in milliseconds from now, from which `walker`'s
    /// memory curve fits `host`, on a host whose memory the walk judges
    /// ([`HostCharge::earliest`](super::super::memory_room::HostCharge::earliest)); `None` when it
    /// fits from no start, and on a host the walk refuses for want of swap
    /// ([`Engine::refuses_unswapped`]). `from_ms` itself on any other host, whose memory the room
    /// judges.
    pub(in crate::engine) fn memory_start(
        &self,
        host: &HostId,
        walker: &Walker,
        from_ms: u64,
    ) -> Option<u64> {
        if self.refuses_unswapped(host) {
            return None;
        }
        let charge = self.remaining.charges.get(host);
        let charge = charge.filter(|_| self.judges_memory(host));
        charge.map_or(Some(from_ms), |charge| {
            charge.earliest(&walker.memory, from_ms)
        })
    }

    /// Whether `host` books by curve in this walk, and the first start, in milliseconds from now,
    /// from which `walker` fits it by both curves at once: the CPU curve in the host's CPU sum
    /// ([`Engine::cpu_start`]) and, on a host whose memory the walk judges, the memory curve in
    /// its memory sum ([`Engine::memory_start`]). The start is where the fit test would first
    /// accept the job were it offered the host then, which is neither resource's own earliest
    /// start alone: when the CPU first fits at 4 s and the memory at 5 s, but the CPU does not fit
    /// at 5 s and fits again only from 12 s, where the memory fits too, it is 12 s. `None` when the job fits from no start by either, and on a host that
    /// books no CPU by curve.
    pub(in crate::engine) fn start_on(
        &self,
        walker: &Walker,
        host: &HostId,
    ) -> (bool, Option<u64>) {
        let mut from = 0;
        loop {
            let cpu = match self.cpu_start(walker, host, from) {
                CpuStart::At(at) => at,
                CpuStart::Never => return (true, None),
                CpuStart::NotCurved => return (false, None),
            };
            let Some(memory) = self.memory_start(host, walker, cpu) else {
                return (true, None);
            };
            if memory == cpu {
                return (true, Some(cpu));
            }
            from = memory;
        }
    }

    /// How full `host` would be with `walker` added (the module's doc): the larger of its CPU
    /// fill, on a host with a CPU table in this walk, and its memory fill, on a host whose memory
    /// the walk judges; empty on a host with neither.
    pub(in crate::engine) fn fill_of(&self, walker: &Walker, host: &HostId) -> Fill {
        let table = self.book.tables.get(host);
        let cpu = table.map(|table| table.fill(&walker.cpu_term()));
        let charge = self.remaining.charges.get(host);
        let charge = charge.filter(|_| self.judges_memory(host));
        let memory = charge.map(|charge| Fill::new(charge.fullest(&walker.memory), charge.limit()));
        let fills = cpu.into_iter().chain(memory);
        fills.max().unwrap_or(Fill::new(0, 1))
    }
}

#[cfg(test)]
#[path = "curve_fill_tests.rs"]
mod tests;
