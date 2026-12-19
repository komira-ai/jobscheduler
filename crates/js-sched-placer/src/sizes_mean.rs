//! The flat figure of the mean memory charge (`docs/design/memory-host-charge.md`, section 3.4):
//! what the memory shadow's mean charge (`crate::engine`'s `memory_mean`) charges a job of a
//! class that has kept no memory run, at every slot. Nothing books it.

use js_jobs::JobRecord;
use js_sizing::{Bounds, Day, Key};

use super::JobSizes;

/// What a job's rows and flat figure are read from: its class, its target class when it has one,
/// its fallback class when it names one, its client's whole history, and the operating system it
/// names, for the cold memory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MeanKeys {
    /// Its class's key ([`JobSizes::key_of`]).
    pub(crate) own: Key,
    /// Its target class's key ([`JobSizes::target_key_of`]): the class whose rows charge it while
    /// its own class has kept no memory run.
    pub(crate) target: Option<Key>,
    /// Its fallback class's key ([`JobSizes::fallback_key_of`]).
    pub(crate) fallback: Option<Key>,
    /// Its client's key ([`JobSizes::client_key_of`]).
    pub(crate) client: Key,
    /// The operating system it names, empty when it names none.
    pub(crate) os: String,
}

impl JobSizes {
    /// The keys `job`'s flat figure is read from.
    pub(crate) fn mean_keys_of(job: &JobRecord) -> MeanKeys {
        MeanKeys {
            own: Self::key_of(job),
            target: Self::target_key_of(job),
            fallback: Self::fallback_key_of(job),
            client: Self::client_key_of(job),
            os: job.spec.constraints.os.clone().unwrap_or_default(),
        }
    }

    /// The flat figure on `day` of a job whose figure `keys` read: the plain mean of its class's
    /// last 32 memory samples ([`js_sizing::Summaries::mean_memory`]), held at the most memory a
    /// host has (a figure there books the whole host); else the mean of its target class's, else
    /// of its fallback class's, else of its client's whole history, each only below that memory;
    /// else the cold memory set for its operating system, else the server's (`cold_memory_bytes`).
    /// No margin, step, least booking or kill floor. `None` while no host's bounds are known.
    pub(crate) fn mean_memory_of(&self, keys: &MeanKeys, day: Day) -> Option<u64> {
        let bounds = self.bounds.as_ref()?;
        Some(self.mean_memory_under(keys, day, bounds))
    }

    /// [`JobSizes::mean_memory_of`] under `bounds`, which the caller holds.
    pub(super) fn mean_memory_under(&self, keys: &MeanKeys, day: Day, bounds: &Bounds) -> u64 {
        let summaries = self.sizing();
        let mean = |key: &Key| summaries.mean_memory(key, day);
        let stand_in = |key: &Key| mean(key).filter(|memory| *memory < bounds.host_memory);
        let own = mean(&keys.own).map(|memory| memory.min(bounds.host_memory));
        own.or_else(|| keys.target.as_ref().and_then(stand_in))
            .or_else(|| keys.fallback.as_ref().and_then(stand_in))
            .or_else(|| stand_in(&keys.client))
            .unwrap_or_else(|| self.cold_memory_on(&keys.os, bounds))
    }

    /// The plain mean of the last 32 memory samples of `key`'s class on `day`, in bytes
    /// ([`js_sizing::Summaries::mean_memory`]): the first fresh level, the class's own, then its
    /// L2; `None` when neither holds a memory sample. Step A records the mean charge with this
    /// figure beside the walk's charge (`super::super::engine`'s `memory_held`). It books nothing.
    pub(crate) fn class_mean_memory_of(&self, key: &Key, day: Day) -> Option<u64> {
        self.sizing().mean_memory(key, day)
    }

    /// The cold memory a job that names `os` (empty: none) books under `bounds`: the one set for
    /// `os` ([`super::ColdMemoryOn`]) held at the most memory a host has, else the server's (held
    /// there already).
    pub(super) fn cold_memory_on(&self, os: &str, bounds: &Bounds) -> u64 {
        self.cold_on.of(os).map_or(bounds.default_memory, |memory| {
            memory.min(bounds.host_memory)
        })
    }
}

#[cfg(test)]
#[path = "sizes_mean_tests.rs"]
mod tests;
