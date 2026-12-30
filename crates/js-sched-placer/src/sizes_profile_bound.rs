//! The profiles of every class, bounded by the bytes they hold ([`PROFILE_BYTES`]): each class's
//! bytes are counted as it learns ([`class_bytes`]), and once a class puts the store over its
//! bound the classes whose last run ended earliest go until it is under it again. An index of
//! the classes by the end of their last run finds the earliest in `O(log n)`.

use std::collections::{BTreeMap, BTreeSet};

use js_sizing::Key;

use super::ClassProfile;

/// The most bytes the profiles of all classes hold ([`class_bytes`]). A class that learned one
/// run holds about 1 KB, one that keeps 64 runs of 128 s or more about 44 KB, and one whose 64
/// runs also last past 1888 s (each holding all 56 of its memory spans after 128 s) under 61 KB,
/// all without the series of its runs (below). The 27,579 classes the farm ran in three days needed
/// about 140 MiB before the spans and the series were kept, and all 70,219 its job store kept over
/// seven days about 273 MiB, a third of them classes that no job names any more. That 140 MiB
/// counts neither the spans nor the series, so it is not known whether 256 MiB still holds the
/// three days: the classes' mix of runs and lengths is not measured with them, and a class the bound
/// drops loses its history. Each run a class keeps also keeps its series of each resource: at
/// most 128 points of 4 bytes and a record of 48 bytes, so 64 runs add at most about 72 KB for
/// both: a class of runs of 128 points in each resource holds about 116 KB (116,114 bytes
/// measured) and the most a class holds is about 132 KB (131,730 bytes measured, runs past 1888 s
/// with their spans too): about 2,000 such classes in the bound, where the most a class held
/// before the series was 61 KB, 4,400 classes, three times the 1,467 classes that ran 24 times or
/// more in a day. The bound is not changed for the series: that is the most a class holds, not a
/// measure of the farm's classes.
pub const PROFILE_BYTES: usize = 256 << 20;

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

/// The classes' profiles, the index of their last runs, and the bytes they hold.
#[derive(Debug)]
pub(super) struct Classes {
    map: BTreeMap<Key, ClassProfile>,
    /// Each class by the end of its last run, so the earliest comes first (of two that ended at
    /// once, the smaller key).
    by_end: BTreeSet<(u64, Key)>,
    /// The sum of [`class_bytes`] over the classes held.
    bytes: usize,
    /// The most bytes held once a class is put.
    bound: usize,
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
        }
    }
}

impl Default for Classes {
    fn default() -> Self {
        Self::with_bound(PROFILE_BYTES)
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
        self.by_end.remove(&(class.last_ended_ms, key.clone()));
        self.bytes -= class_bytes(key, &class);
        Some(class)
    }

    /// Holds `class` as the profiles of `key`, which has none (it was taken or is new), then
    /// removes the classes whose last run ended earliest while the classes hold more than the
    /// bound: `class` too, when its own last run ended before every other's.
    pub(super) fn put(&mut self, key: Key, class: ClassProfile) {
        self.bytes += class_bytes(&key, &class);
        self.by_end.insert((class.last_ended_ms, key.clone()));
        self.map.insert(key, class);
        while let Some((_, oldest)) = self
            .by_end
            .first()
            .filter(|_| self.bytes > self.bound)
            .cloned()
        {
            self.take(&oldest);
        }
    }
}

#[cfg(test)]
#[path = "sizes_profile_bound_tests.rs"]
mod tests;
