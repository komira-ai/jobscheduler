//! The profiles of every class, bounded by a budget of the bytes they hold ([`ProfileBudget`]):
//! each class's bytes are counted as it learns ([`class_bytes`]). The server sets the budget at
//! its start from the memory limit of its own process (`js-lease-server`'s `memory_limit`); a
//! placer given none (one built with the defaults, as the tests and the placement replay build
//! it) bounds nothing. A class goes in one of two ways, the one whose last run ended earliest
//! first, found through an index of the classes by the end of their last run in `O(log n)`:
//!
//! - **Released**, in the background ([`Classes::release`], at each pass over the queued jobs):
//!   once the classes hold more than nine tenths of the budget, until they hold four fifths of
//!   it, but never a class whose last run ended within the budget's keep window (the server's
//!   history retention, `--history-retention-days`). The release stops at the first such class:
//!   every class after it in the index ended later.
//! - **Evicted** at the budget ([`Classes::put`]): once a class puts the classes over the whole
//!   budget, until they are under it again, whenever their last run ended, so the budget is never
//!   passed. This one too, when its own last run ended before every other's.
//!
//! [`Classes::memory`] says what they hold, their budget and how many classes went each way, for
//! `/metrics`.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use js_sizing::Key;

use super::ClassProfile;
use crate::telemetry::ProfileMemory;

/// The share of the server's memory limit the class profiles may hold: one part in four. The
/// profiles are the one part of the server that grows with the farm's classes; the rest (the flat
/// summaries, bounded by `js_sizing::MAX_BYTES`, the job tables of a pass, the runtime) is bounded
/// by its own constants and the queue, and keeps three quarters, with room for the allocator's
/// rounding that [`class_bytes`] does not count. A start that finds no learned sizes in the store
/// teaches them into the teaching's copy (`Teaching`) while the live profiles it replaces are
/// empty (the passes hold their runs until it is taught), so the profiles are held once.
/// What the farm's classes hold and the bytes of one class are in
/// `docs/design/placement-profiles-live.md` (question 10): a class that keeps 64 runs of 128
/// seconds in each resource holds about 116 KB, and the most a class holds is about 132 KB.
const PROFILE_SHARE_OF_MEMORY: u64 = 4;

/// Milliseconds in a day.
const MILLIS_PER_DAY: u64 = 86_400_000;

/// What the class profiles may hold, and which classes the background release keeps.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct ProfileBudget {
    /// The most bytes the profiles hold, as the placer counts a class's bytes; `None` bounds
    /// nothing, as the default does.
    bytes: Option<u64>,
    /// How long after its last run ended a class is kept by the background release, in
    /// milliseconds.
    keep_ms: u64,
}

impl ProfileBudget {
    /// The budget of a server whose memory limit is `limit_bytes`: a quarter of it, rounded down,
    /// keeping from the background release every class whose last run ended within `keep_days`
    /// days (the server's history retention).
    #[must_use]
    pub fn of_memory_limit(limit_bytes: u64, keep_days: u64) -> Self {
        Self {
            bytes: Some(limit_bytes / PROFILE_SHARE_OF_MEMORY),
            keep_ms: keep_days.saturating_mul(MILLIS_PER_DAY),
        }
    }

    /// The most bytes the profiles hold; `None` when they are not bounded.
    #[must_use]
    pub fn bytes(&self) -> Option<u64> {
        self.bytes
    }

    /// The bound of the classes' bytes: the budget's, or the largest `usize` with none.
    fn bound(&self) -> usize {
        self.bytes.map_or(usize::MAX, |bytes| {
            usize::try_from(bytes).unwrap_or(usize::MAX)
        })
    }
}

/// The bytes the class `key` holds with its profiles `class`, which the bound counts: the class
/// itself, its key twice (in the map and in the index) with the names it holds, the end of its
/// last run in the index, and the buffers of its two profiles, the series of their runs, its memory
/// spans and its four windows. The allocator's rounding and the trees' spare slots are not counted.
pub(super) fn class_bytes(key: &Key, class: &ClassProfile) -> usize {
    2 * (size_of::<Key>() + key.heap_bytes())
        + size_of::<ClassProfile>()
        + size_of::<u64>()
        + class.cpu.heap_bytes()
        + class.cpu_curves.heap_bytes()
        + class.memory.heap_bytes()
        + class.memory_curves.heap_bytes()
        + class.memory_spans.heap_bytes()
        + class.series.heap_bytes()
        + class.held_out.heap_bytes()
        + class.memory_series.heap_bytes()
        + class.scored.heap_bytes()
}

/// How many classes went each way, counted once for every copy of the classes: a copy (a
/// teaching's history, [`Clone`]) and the classes a load puts in their place
/// ([`Classes::carry_from`]) count on the same counters, so the counts never go down when one
/// takes the other's place.
#[derive(Debug, Default)]
struct Dropped {
    /// The classes the background release let go ([`Classes::release`]).
    released: AtomicU64,
    /// The classes the budget evicted ([`Classes::put`]).
    evicted: AtomicU64,
}

/// The classes' profiles, the index of their last runs, and the bytes they hold.
#[derive(Debug)]
pub(super) struct Classes {
    map: BTreeMap<Key, ClassProfile>,
    /// Each class by the end of its last run, so the earliest comes first (of two that ended at
    /// once, the smaller key).
    by_end: BTreeSet<(u64, Key)>,
    /// The sum of [`class_bytes`] over the classes held.
    bytes: usize,
    /// The most bytes held once a class is put: the budget's ([`ProfileBudget::bound`]).
    bound: usize,
    /// The budget the bound and the keep window of the background release come from.
    budget: ProfileBudget,
    /// How many classes went each way, shared with every copy.
    dropped: Arc<Dropped>,
}

/// A copy counts its own bytes: a cloned buffer holds only what it keeps, often less than the
/// original's, and [`Classes::take`] subtracts what the copy's class counts now.
impl Clone for Classes {
    fn clone(&self) -> Self {
        let map = self.map.clone();
        let bytes = map.iter().map(|(key, class)| class_bytes(key, class)).sum();
        Self {
            map,
            by_end: self.by_end.clone(),
            bytes,
            bound: self.bound,
            budget: self.budget,
            dropped: Arc::clone(&self.dropped),
        }
    }
}

/// No class, bounded by no budget.
impl Default for Classes {
    fn default() -> Self {
        Self::with_bound(usize::MAX)
    }
}

impl Classes {
    /// No class, bounded at `bound` bytes.
    pub(super) fn with_bound(bound: usize) -> Self {
        Self {
            map: BTreeMap::new(),
            by_end: BTreeSet::new(),
            bytes: 0,
            bound,
            budget: ProfileBudget::default(),
            dropped: Arc::default(),
        }
    }

    /// The profiles of the class `key`, if it has them.
    pub(super) fn get(&self, key: &Key) -> Option<&ClassProfile> {
        self.map.get(key)
    }

    /// How many classes have profiles.
    pub(super) fn len(&self) -> usize {
        self.map.len()
    }

    /// Every class that has profiles, in key order.
    pub(super) fn keys(&self) -> impl Iterator<Item = &Key> {
        self.map.keys()
    }

    /// Every class's profiles, in key order.
    pub(super) fn values(&self) -> impl Iterator<Item = &ClassProfile> + Clone {
        self.map.values()
    }

    /// The bytes the classes held count ([`class_bytes`]).
    #[cfg(test)]
    pub(super) fn bytes(&self) -> usize {
        self.bytes
    }

    /// The classes bounded at `bound` bytes from the next [`Classes::put`] on.
    #[cfg(test)]
    pub(super) fn set_bound(&mut self, bound: usize) {
        self.bound = bound;
    }

    /// Takes the class `key` out, with its bytes; `None` when it has no profiles. A caller that
    /// changes a class takes it, changes it and [`Classes::put`]s it back, so its bytes are
    /// counted again as they now stand.
    pub(super) fn take(&mut self, key: &Key) -> Option<ClassProfile> {
        let class = self.map.remove(key)?;
        self.by_end.remove(&(class.last_ended_ms, key.clone()));
        self.bytes -= class_bytes(key, &class);
        Some(class)
    }

    /// Holds `class` as the profiles of `key`, which has none (it was taken or is new), then
    /// evicts the classes whose last run ended earliest while the classes hold more than the
    /// bound: `class` too, when its own last run ended before every other's.
    pub(super) fn put(&mut self, key: Key, class: ClassProfile) {
        self.bytes += class_bytes(&key, &class);
        self.by_end.insert((class.last_ended_ms, key.clone()));
        self.map.insert(key, class);
        self.evict_over_bound();
    }

    /// Bounds the classes by `budget` from now on, evicting at once the classes whose last run
    /// ended earliest while they hold more than it.
    pub(super) fn set_budget(&mut self, budget: ProfileBudget) {
        self.budget = budget;
        self.bound = budget.bound();
        self.evict_over_bound();
    }

    /// Takes the place of `replaced`: bounds these classes by its budget, evicting at once while
    /// they hold more than it, and counts on its counters from now on.
    pub(super) fn carry_from(&mut self, replaced: &Classes) {
        self.dropped = Arc::clone(&replaced.dropped);
        self.set_budget(replaced.budget);
    }

    /// The background release at `now_ms` (the module docs): when the classes hold more than nine
    /// tenths of the bound, lets the classes whose last run ended earliest go until they hold
    /// four fifths of it, stopping at the first class whose last run ended within the budget's
    /// keep window. Answers how many went.
    pub(super) fn release(&mut self, now_ms: u64) -> usize {
        if self.bytes <= self.bound - self.bound / 10 {
            return 0;
        }
        let low = self.bound - self.bound / 5;
        let kept_from = now_ms.saturating_sub(self.budget.keep_ms);
        let mut released = 0;
        while let Some((_, oldest)) = self
            .by_end
            .first()
            .filter(|(ended, _)| self.bytes > low && *ended < kept_from)
            .cloned()
        {
            self.take(&oldest);
            released += 1;
        }
        self.dropped
            .released
            .fetch_add(released as u64, Ordering::Relaxed);
        released
    }

    /// What the classes hold, their budget and how many went each way, for `/metrics`.
    pub(super) fn memory(&self) -> ProfileMemory {
        ProfileMemory {
            held_bytes: self.bytes as u64,
            budget_bytes: self.budget.bytes,
            released: self.dropped.released.load(Ordering::Relaxed),
            evicted: self.dropped.evicted.load(Ordering::Relaxed),
        }
    }

    /// Evicts the classes whose last run ended earliest while the classes hold more than the
    /// bound, counting each.
    fn evict_over_bound(&mut self) {
        while let Some((_, oldest)) = self
            .by_end
            .first()
            .filter(|_| self.bytes > self.bound)
            .cloned()
        {
            self.take(&oldest);
            self.dropped.evicted.fetch_add(1, Ordering::Relaxed);
        }
    }
}

#[cfg(test)]
#[path = "sizes_profile_bound_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "sizes_profile_budget_tests.rs"]
mod budget_tests;
