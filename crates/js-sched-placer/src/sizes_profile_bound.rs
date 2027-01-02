//! The profiles of every class, bounded by a budget of the bytes they hold ([`ProfileBudget`]):
//! each class's bytes are counted as it learns ([`class_bytes`]). The server sets the budget at
//! its start from the memory limit of its own process (`js-lease-server`'s `memory_limit`); a
//! placer given none (one built with the defaults, as the tests and the placement replay build
//! it) bounds nothing.
//!
//! A class is **in use** while a job queued, placed or running names it: its own class, its
//! target class, its target kind class or its kind ([`Classes::name`]; the pass tells the classes
//! the jobs it holds name, and a job that ends or leaves the queue no longer names them). A class
//! in use is never let go, at the budget or over it. The classes not in use go in one of two
//! ways, the one whose last run ended earliest first, found through an index of those classes by
//! the end of their last run in `O(log n)` (a class in use is out of the index while it is in
//! use, so no class in use is looked past):
//!
//! - **Released**, in the background ([`Classes::release`], at each pass over the queued jobs):
//!   once the classes hold more than nine tenths of the budget, until they hold four fifths of
//!   it, but never a class whose last run ended within the budget's keep window (the server's
//!   history retention, `--history-retention-days`). The release stops at the first such class:
//!   every class after it in the index ended later.
//! - **Evicted** at the budget ([`Classes::put`]): once a class puts the classes over the whole
//!   budget, until they are under it again, whenever their last run ended. This one too, when
//!   its own last run ended before every other's and no job names it.
//!
//! When the classes in use alone hold more than the budget, they are kept: the classes hold more
//! than the budget, [`ProfileMemory::over_budget`] says so, each crossing of the budget is counted
//! and logged once, and nothing is let go until a job ends and its classes are no longer in use.
//!
//! [`Classes::memory`] says what they hold, their budget, how many classes went each way and
//! whether they are over it, for `/metrics`.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};

use js_jobs::JobId;
use js_sizing::Key;
use tracing::warn;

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
    /// Whether the classes held more than the budget at the last count ([`Classes::counted`]).
    over: AtomicBool,
    /// How many times the classes went over the budget, each time none of them could be let go.
    crossings: AtomicU64,
}

/// The stamp the next class put is given ([`Classes::stamp`]), counted over every set of classes and
/// every copy, so that no two puts give one stamp.
static NEXT_STAMP: AtomicU64 = AtomicU64::new(0);

/// The classes' profiles, the index of their last runs, and the bytes they hold.
#[derive(Debug)]
pub(super) struct Classes {
    map: BTreeMap<Key, ClassProfile>,
    /// The stamp each class was given when it was last put ([`Classes::stamp`]).
    stamps: BTreeMap<Key, u64>,
    /// Each class not in use by the end of its last run, so the earliest comes first (of two that
    /// ended at once, the smaller key). A class in use is not in it.
    by_end: BTreeSet<(u64, Key)>,
    /// The classes each job queued, placed or running names ([`Classes::name`]).
    named: BTreeMap<JobId, Vec<Key>>,
    /// How many of those jobs name each class: the classes in use.
    in_use: BTreeMap<Key, usize>,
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
            stamps: self.stamps.clone(),
            by_end: self.by_end.clone(),
            named: self.named.clone(),
            in_use: self.in_use.clone(),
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
            stamps: BTreeMap::new(),
            by_end: BTreeSet::new(),
            named: BTreeMap::new(),
            in_use: BTreeMap::new(),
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

    /// The stamp the class `key` was given when it was last put, if it has profiles: a class is
    /// changed only by being taken and put back, and a put gives a stamp no other put gave, so two
    /// reads of a class that found one stamp read the same profiles.
    pub(super) fn stamp(&self, key: &Key) -> Option<u64> {
        self.stamps.get(key).copied()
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

    /// Bounds the classes at the bytes of those whose last run ended after `ended_ms`, and puts the
    /// class whose last run ended latest back, so that [`Classes::put`] drops the classes whose
    /// last run ended by then, the earliest first, as a farm's profiles drop a class idle for hours
    /// while busier classes learn. The classes hold at least one class.
    #[cfg(test)]
    pub(super) fn bound_to_ended_after(&mut self, ended_ms: u64) {
        let later = self
            .map
            .iter()
            .filter(|(_, class)| class.last_ended_ms > ended_ms);
        self.bound = later.map(|(key, class)| class_bytes(key, class)).sum();
        let (_, latest) = self.by_end.last().cloned().expect("a class");
        let class = self.take(&latest).expect("the latest class");
        self.put(latest, class);
    }

    /// Takes the class `key` out, with its bytes; `None` when it has no profiles. A caller that
    /// changes a class takes it, changes it and [`Classes::put`]s it back, so its bytes are
    /// counted again as they now stand.
    pub(super) fn take(&mut self, key: &Key) -> Option<ClassProfile> {
        let class = self.map.remove(key)?;
        self.stamps.remove(key);
        self.by_end.remove(&(class.last_ended_ms, key.clone()));
        self.bytes -= class_bytes(key, &class);
        Some(class)
    }

    /// Holds `class` as the profiles of `key`, which has none (it was taken or is new), then
    /// evicts the classes not in use whose last run ended earliest while the classes hold more
    /// than the bound: `class` too, when no job names it and its own last run ended before every
    /// other's.
    pub(super) fn put(&mut self, key: Key, class: ClassProfile) {
        self.bytes += class_bytes(&key, &class);
        if !self.in_use.contains_key(&key) {
            self.by_end.insert((class.last_ended_ms, key.clone()));
        }
        let stamp = NEXT_STAMP.fetch_add(1, Ordering::Relaxed);
        self.stamps.insert(key.clone(), stamp);
        self.map.insert(key, class);
        self.evict_over_bound();
    }

    /// Whether `job` is named: its classes are in use ([`Classes::name`]).
    pub(super) fn is_named(&self, job: &JobId) -> bool {
        self.named.contains_key(job)
    }

    /// Names `keys` as the classes the job `job`, queued, placed or running, reads its curves
    /// from: they are in use until [`Classes::retain_named`] lets the job go. A job already named
    /// names nothing more.
    pub(super) fn name(&mut self, job: JobId, mut keys: Vec<Key>) {
        if self.named.contains_key(&job) {
            return;
        }
        keys.sort();
        keys.dedup();
        for key in &keys {
            let jobs = self.in_use.entry(key.clone()).or_default();
            *jobs += 1;
            let first = *jobs == 1;
            let ended = self.map.get(key).map(|class| class.last_ended_ms);
            if let Some(ended) = ended.filter(|_| first) {
                self.by_end.remove(&(ended, key.clone()));
            }
        }
        self.named.insert(job, keys);
    }

    /// Lets go the jobs `keep` does not say are still queued, placed or running: the classes
    /// only they named are no longer in use, and go by the order of their last run when the
    /// classes hold more than the bound.
    pub(super) fn retain_named(&mut self, keep: impl Fn(&JobId) -> bool) {
        let gone: Vec<JobId> = self
            .named
            .keys()
            .filter(|job| !keep(job))
            .cloned()
            .collect();
        if gone.is_empty() {
            return;
        }
        for job in gone {
            for key in self.named.remove(&job).unwrap_or_default() {
                let jobs = self.in_use.entry(key.clone()).or_insert(1);
                *jobs -= 1;
                if *jobs == 0 {
                    self.in_use.remove(&key);
                    if let Some(class) = self.map.get(&key) {
                        self.by_end.insert((class.last_ended_ms, key));
                    }
                }
            }
        }
        self.evict_over_bound();
    }

    /// Bounds the classes by `budget` from now on, evicting at once the classes whose last run
    /// ended earliest while they hold more than it.
    pub(super) fn set_budget(&mut self, budget: ProfileBudget) {
        self.budget = budget;
        self.bound = budget.bound();
        self.evict_over_bound();
    }

    /// Takes the place of `replaced`: names the classes its jobs name, bounds these classes by its
    /// budget, evicting at once while they hold more than it, and counts on its counters from now
    /// on.
    pub(super) fn carry_from(&mut self, replaced: &Classes) {
        self.dropped = Arc::clone(&replaced.dropped);
        self.named.clone_from(&replaced.named);
        self.in_use.clone_from(&replaced.in_use);
        self.by_end = self
            .map
            .iter()
            .filter(|(key, _)| !self.in_use.contains_key(*key))
            .map(|(key, class)| (class.last_ended_ms, key.clone()))
            .collect();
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
        self.counted();
        released
    }

    /// What the classes hold, their budget and how many went each way, for `/metrics`.
    pub(super) fn memory(&self) -> ProfileMemory {
        ProfileMemory {
            held_bytes: self.bytes as u64,
            budget_bytes: self.budget.bytes,
            released: self.dropped.released.load(Ordering::Relaxed),
            evicted: self.dropped.evicted.load(Ordering::Relaxed),
            over_budget: self.bytes > self.bound,
            over_budget_total: self.dropped.crossings.load(Ordering::Relaxed),
        }
    }

    /// Evicts the classes not in use whose last run ended earliest while the classes hold more
    /// than the bound, counting each; when none is left to evict and they still hold more, they
    /// are over the budget ([`Classes::counted`]).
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
        self.counted();
    }

    /// Counts a crossing of the budget, and logs it once, when the classes hold more than the
    /// bound where the last count found them under it; the classes in use are all that is left
    /// to let go, and they are kept.
    fn counted(&self) {
        let over = self.bytes > self.bound;
        let was = self.dropped.over.swap(over, Ordering::Relaxed);
        if over && !was {
            self.dropped.crossings.fetch_add(1, Ordering::Relaxed);
            warn!(
                held_bytes = self.bytes,
                budget_bytes = self.budget.bytes.unwrap_or_default(),
                classes_in_use = self.map.len() - self.by_end.len(),
                "the class profiles hold more than their budget, every class left is one a job \
                 names, so none is let go"
            );
        }
    }
}

#[cfg(test)]
#[path = "sizes_profile_bound_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "sizes_profile_budget_tests.rs"]
mod budget_tests;

#[cfg(test)]
#[path = "sizes_profile_named_tests.rs"]
mod named_tests;
