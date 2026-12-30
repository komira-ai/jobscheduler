//! The flat figure of a job's memory term (`docs/design/memory-host-charge.md`, section 3.4): what
//! a host's memory sum (`crate::engine`'s `memory_sum`) charges, for as long as it runs, a job none
//! of whose class, target class, target kind class and kind has a memory curve with a point at its
//! age, or whose chain of those classes ends, before any curve, at a class whose runs measured a
//! memory figure and whose profile keeps no run ([`JobSizes::measured_memory`]).

use js_jobs::JobRecord;
use js_sizing::{Bounds, Day, Key};

use super::JobSizes;

/// What a job's rows and flat figure are read from: its class, its target class and its target
/// kind class when it has them, its fallback class when it names one, its client's whole history,
/// and the operating system it names, for the cold memory.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MeanKeys {
    /// Its class's key ([`JobSizes::key_of`]).
    pub(crate) own: Key,
    /// Its target class's key ([`JobSizes::target_key_of`]): the class whose rows charge it while
    /// its own class has kept no memory run and measured no memory figure (for memory).
    pub(crate) target: Option<Key>,
    /// Its target kind class's key ([`JobSizes::target_kind_key_of`]): the class whose rows charge
    /// it while neither its own class nor its target class has kept a memory run or measured a
    /// memory figure (for memory).
    pub(crate) target_kind: Option<Key>,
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
            target_kind: Self::target_kind_key_of(job),
            fallback: Self::fallback_key_of(job),
            client: Self::client_key_of(job),
            os: job.spec.constraints.os.clone().unwrap_or_default(),
        }
    }

    /// The flat figure on `day` of a job whose figure `keys` read, under `bounds`, which the
    /// caller holds: the plain mean of its class's last 32 memory samples
    /// ([`js_sizing::Summaries::mean_memory`]), held at the most memory a host has (a figure there
    /// books the whole host); else the mean of its target class's, else of its target kind
    /// class's, else of its fallback class's, else of its client's whole history, each only below
    /// that memory; else the cold memory set for its operating system, else the server's
    /// (`cold_memory_bytes`). No margin, step, least booking or kill floor.
    pub(super) fn mean_memory_under(&self, keys: &MeanKeys, day: Day, bounds: &Bounds) -> u64 {
        let chain = [
            Some(&keys.own),
            keys.target.as_ref(),
            keys.target_kind.as_ref(),
            keys.fallback.as_ref(),
            Some(&keys.client),
        ];
        let mut chain = chain.into_iter().flatten();
        chain
            .find_map(|key| self.measured_memory(keys, key, day, bounds))
            .unwrap_or_else(|| self.cold_memory_on(&keys.os, bounds))
    }

    /// The flat figure the class `key`, one of the classes `keys` name, gives on `day` under
    /// `bounds`, as [`JobSizes::mean_memory_under`] reads it: the plain mean of its last 32 memory
    /// samples ([`js_sizing::Summaries::mean_memory`]), held at the most memory a host has for the
    /// job's own class and only below that memory for any other. `None` when its fresh summary
    /// holds no such figure: no run of the class measured a memory the job may be charged.
    pub(super) fn measured_memory(
        &self,
        keys: &MeanKeys,
        key: &Key,
        day: Day,
        bounds: &Bounds,
    ) -> Option<u64> {
        let mean = self.sizing().mean_memory(key, day);
        if *key == keys.own {
            mean.map(|memory| memory.min(bounds.host_memory))
        } else {
            mean.filter(|memory| *memory < bounds.host_memory)
        }
    }

    /// The plain mean of the last 32 memory samples of `key`'s class on `day`, in bytes
    /// ([`js_sizing::Summaries::mean_memory`]): the first fresh level, the class's own, then its
    /// L2; `None` when neither holds a memory sample. The tests read the figure the history keeps
    /// of a class with it; nothing books by it.
    #[cfg(test)]
    pub(crate) fn class_mean_memory_of(&self, key: &Key, day: Day) -> Option<u64> {
        self.sizing().mean_memory(key, day)
    }

    /// The largest of the last 32 memory samples of `key`'s class on `day`, in bytes
    /// ([`js_sizing::Summaries::max_memory`]), from the level the mean reads; `None` when neither
    /// level holds a memory sample. The tests read the figure a job whose memory chain ends at the
    /// class is charged ([`JobSizes::ahead_of`]).
    #[cfg(test)]
    pub(crate) fn class_max_memory_of(&self, key: &Key, day: Day) -> Option<u64> {
        self.sizing().max_memory(key, day)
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
