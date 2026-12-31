//! The summaries of all keys and the estimate over them.

use std::collections::{BTreeMap, BTreeSet};

use crate::key::{Day, Instance, Key, Level};
use crate::run::{Bounds, CpuSample, Hint, Observed, Run};
use crate::summary::{MAX_DAY, N_MIN, Summary};

/// A key idle for more than this many days is stale: no estimate, dropped by
/// [`Summaries::expire`].
pub const STALE_DAYS: u32 = 60;
/// Most bytes the main map holds, every instance's keys together; beyond it the keys whose last
/// run is the oldest go. A key takes [`Summaries::entry_bytes`] (about 1.1 KB for a short client
/// and platform name), so this is about 240,000 keys.
pub const MAX_BYTES: usize = 256 << 20;
/// Most bytes one instance's keys may hold in that map: a quarter of it, so that one tenant
/// cannot flush the others. At about 1.1 KB a key that is about 60,000 keys, past the 27,579
/// classes the farm's one client ran in three days and near its whole week (each class is one
/// key; its kind and its client add a few hundred more).
pub const MAX_BYTES_PER_INSTANCE: usize = MAX_BYTES / 4;
/// Most bytes the safety map holds (see [`Summaries`]): about 4,000 keys.
pub const MAX_PINNED_BYTES: usize = 4 << 20;

/// Why there is no estimate. The caller books what it books today and counts the reason.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Fallback {
    /// No summary at either level.
    Missing,
    /// A summary exists but was last seen over [`STALE_DAYS`] days ago.
    Stale,
    /// Summaries exist but hold too few samples and no floor.
    Cold,
    /// A stored row did not decode (see [`Summaries::insert_encoded`]).
    Corrupt,
    /// The size would reach the memory of the largest matching node, which is a whole
    /// host: the caller books cold and the ladder and digest floors decide.
    OverCap,
}

/// A size for an action. Its memory is always strictly below `Bounds::host_memory`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Estimate {
    /// Memory to book, in bytes.
    pub memory_bytes: u64,
    /// CPU to book, in millicores.
    pub cpu_millis: u32,
    /// The level of the summary the sizes came from.
    pub level: Level,
    /// `L`, the key's life in minutes, from the level the sizes came from
    /// ([`Summary::life_minutes`]).
    pub life_minutes: u8,
}

/// How the CPU measurements of finished runs were treated, since the store was made.
/// Pure data: the caller exports it.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct CpuCounts {
    /// Kept because the node was quiet.
    pub kept: u64,
    /// Kept under pressure (or with no reading) because they exceeded the estimate.
    pub kept_under_pressure: u64,
    /// Dropped under pressure (or with no reading) for not exceeding the estimate.
    pub dropped: u64,
}

/// When a key last took a run, the order its table trims in: the day the store had reached, then
/// the order the runs came in. The store hands out each stamp once, so no two keys tie.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
struct Stamp {
    /// The latest day the store had seen when the key took its run; for a row loaded from the
    /// durable store, the day its summary was last seen.
    day: Day,
    /// How many stamps the store had handed out before this one.
    seq: u64,
}

/// A key's summary and its stamp.
#[derive(Clone, Debug)]
struct Entry {
    stamp: Stamp,
    summary: Summary,
}

/// The keys of one instance in a table: what they hold, and their stamps, oldest first.
#[derive(Clone, Debug, Default)]
struct Share {
    bytes: usize,
    stamps: BTreeSet<Stamp>,
}

/// Summaries keyed by `Key`, with the bytes they hold in all and per instance, and an index of
/// their stamps, so that the key with the oldest stamp (of all, or of one instance) is found in
/// `O(log n)`.
#[derive(Clone, Debug, Default)]
struct Table {
    map: BTreeMap<Key, Entry>,
    by_stamp: BTreeMap<Stamp, Key>,
    shares: BTreeMap<Instance, Share>,
    bytes: usize,
}

impl Table {
    fn get(&self, key: &Key) -> Option<&Summary> {
        self.map.get(key).map(|entry| &entry.summary)
    }

    fn get_mut(&mut self, key: &Key) -> Option<&mut Summary> {
        self.map.get_mut(key).map(|entry| &mut entry.summary)
    }

    fn take(&mut self, key: &Key) -> Option<Summary> {
        let entry = self.map.remove(key)?;
        let bytes = Summaries::entry_bytes(key);
        self.by_stamp.remove(&entry.stamp);
        self.bytes -= bytes;
        let share = self.shares.entry(key.instance().clone()).or_default();
        share.bytes -= bytes;
        share.stamps.remove(&entry.stamp);
        if share.stamps.is_empty() {
            self.shares.remove(key.instance());
        }
        Some(entry.summary)
    }

    /// Callers `take` a key before they `put` it, so a put is always a new key.
    fn put(&mut self, key: Key, summary: Summary, stamp: Stamp) {
        let bytes = Summaries::entry_bytes(&key);
        let share = self.shares.entry(key.instance().clone()).or_default();
        share.bytes += bytes;
        share.stamps.insert(stamp);
        self.bytes += bytes;
        self.by_stamp.insert(stamp, key.clone());
        self.map.insert(key, Entry { stamp, summary });
    }

    fn len(&self) -> usize {
        self.map.len()
    }

    /// The bytes the keys of `instance` hold.
    fn bytes_of(&self, instance: &Instance) -> usize {
        self.shares.get(instance).map_or(0, |share| share.bytes)
    }

    /// The key with the oldest stamp of those of `instance`, or of all with none, while they
    /// hold more than `limit` bytes.
    fn oldest_over(&self, instance: Option<&Instance>, limit: usize) -> Option<Key> {
        let (bytes, oldest) = match instance {
            Some(instance) => {
                let share = self.shares.get(instance);
                let oldest = share.and_then(|share| share.stamps.first());
                (self.bytes_of(instance), oldest)
            }
            None => (self.bytes, self.by_stamp.keys().next()),
        };
        let oldest = oldest.filter(|_| bytes > limit)?;
        self.by_stamp.get(oldest).cloned()
    }

    /// Drops the keys whose stamp is the oldest (of `instance` if given) until those in scope
    /// hold at most `limit` bytes.
    fn trim(&mut self, instance: Option<&Instance>, limit: usize) {
        while let Some(oldest) = self.oldest_over(instance, limit) {
            self.take(&oldest);
        }
    }

    fn expire(&mut self, now: Day) {
        let gone: Vec<Key> = self
            .map
            .iter_mut()
            .filter_map(|(key, entry)| {
                let summary = &mut entry.summary;
                let keep = fresh(summary, now) || summary.oom_floor() > 0;
                if !fresh(summary, now) {
                    summary.strip_samples();
                }
                (!keep).then(|| key.clone())
            })
            .collect();
        for key in &gone {
            self.take(key);
        }
    }
}

/// The summaries of every key.
///
/// Two tables, each bounded by the bytes its keys hold ([`Summaries::entry_bytes`]): the main
/// one drops the keys whose last run is the oldest, with a quota per instance so that one tenant
/// cannot flush another's keys; a key that holds safety state (a floor or a raise-only window)
/// lives in a separate small table that the main table's eviction never touches.
///
/// A key's last run is the latest run fed to it, in the order the runs came: a server feeds its
/// runs in the order they ended. The trim never reads the key's name, nor the day alone: of two
/// keys last run on one day, the one run earlier goes first. A row loaded from the durable store
/// ([`Summaries::insert_encoded`]) holds no time finer than the day its summary was last seen, so
/// it counts as run before every key run since on a later day, after every key run on an earlier
/// one, and after the rows loaded before it on its own day.
#[derive(Clone, Debug)]
pub struct Summaries {
    lru: Table,
    pinned: Table,
    max_bytes: usize,
    per_instance: usize,
    max_pinned: usize,
    /// The stamp the next key that takes a run gets: the latest day seen, and the stamps
    /// handed out.
    next: Stamp,
    unpinned: u64,
    cpu_counts: CpuCounts,
}

impl Default for Summaries {
    fn default() -> Self {
        Self::with_limits(MAX_BYTES, MAX_BYTES_PER_INSTANCE, MAX_PINNED_BYTES)
    }
}

impl Summaries {
    /// Tables bounded by `max_bytes` (the main table, all instances), `per_instance` (one
    /// instance's keys in it) and `max_pinned` (the safety table), each in the bytes of
    /// [`Summaries::entry_bytes`]. A limit below one key's bytes holds no key of it: the main
    /// table drops each such key as it is taught, and the safety table takes none.
    pub fn with_limits(max_bytes: usize, per_instance: usize, max_pinned: usize) -> Self {
        Self {
            lru: Table::default(),
            pinned: Table::default(),
            max_bytes,
            per_instance,
            max_pinned,
            next: Stamp {
                day: Day(0),
                seq: 0,
            },
            unpinned: 0,
            cpu_counts: CpuCounts::default(),
        }
    }

    /// The bytes one key takes in a table, which its bounds count: its summary, its name twice
    /// (once in the table and once in the index of last runs) with the names of its instance and
    /// platform class, and its stamp in both indexes. Every summary is the same size, so it
    /// depends only on the names. The allocator's rounding and the trees' spare slots are not
    /// counted.
    #[must_use]
    pub fn entry_bytes(key: &Key) -> usize {
        2 * (size_of::<Key>() + key.heap_bytes()) + size_of::<Entry>() + 2 * size_of::<Stamp>()
    }

    /// Keys held, in both tables.
    pub fn len(&self) -> usize {
        self.lru.len() + self.pinned.len()
    }

    /// Whether no key is held.
    pub fn is_empty(&self) -> bool {
        self.len() == 0
    }

    /// The bytes held by the keys of the main table and of the safety table, as their bounds
    /// count them ([`Summaries::entry_bytes`]).
    #[cfg(test)]
    pub(crate) fn bytes(&self) -> (usize, usize) {
        (self.lru.bytes, self.pinned.bytes)
    }

    /// Every key that has a summary, those of the main table in key order and then those of
    /// the safety table in key order: what a server that keeps the summaries in its store
    /// compares with the rows it wrote, to delete the rows of the keys an eviction dropped.
    pub fn keys(&self) -> impl Iterator<Item = &Key> {
        self.lru.map.keys().chain(self.pinned.map.keys())
    }

    /// The summary of `key`, if held.
    pub fn get(&self, key: &Key) -> Option<&Summary> {
        self.lru.get(key).or_else(|| self.pinned.get(key))
    }

    /// Feeds a finished run into `key`'s summary and into its L2 summary, then trims the main
    /// table to its bounds. Returns what the L1 (or only) summary did with it.
    pub fn observe(&mut self, key: &Key, run: &Run, now: Day, bounds: &Bounds) -> Observed {
        let l2 = key.l2();
        if key.has_cfg() {
            self.apply(&l2, run, now, bounds);
        }
        let observed = self.apply(key, run, now, bounds);
        match observed.cpu {
            CpuSample::Kept => self.cpu_counts.kept += 1,
            CpuSample::Raised => self.cpu_counts.kept_under_pressure += 1,
            CpuSample::Dropped => self.cpu_counts.dropped += 1,
            CpuSample::Skipped => {}
        }
        self.evict(key.instance());
        observed
    }

    fn apply(&mut self, key: &Key, run: &Run, now: Day, bounds: &Bounds) -> Observed {
        let mut summary = self
            .lru
            .take(key)
            .or_else(|| self.pinned.take(key))
            .unwrap_or_else(|| Summary::new(key.basis(), now.min(Day(MAX_DAY))));
        let observed = summary.observe(run, now, bounds);
        let stamp = self.stamp(summary.last_seen());
        self.place(key.clone(), summary, stamp);
        observed
    }

    /// The stamp of a key that takes a run on `day`: the latest day the store has seen, and
    /// the next place in the order.
    fn stamp(&mut self, day: Day) -> Stamp {
        self.next.day = self.next.day.max(day);
        let stamp = self.next;
        self.next.seq += 1;
        stamp
    }

    /// Puts a summary where it belongs. A key with safety state goes to the safety
    /// table, which is never evicted from and holds at most a quarter of its bytes per
    /// instance; when the table or the instance's share is full the key stays in
    /// the main table (still answering, but evictable) and the refusal is counted in
    /// [`Summaries::unpinned`]: a floor is never dropped silently.
    fn place(&mut self, key: Key, summary: Summary, stamp: Stamp) {
        let bytes = Self::entry_bytes(&key);
        let room = self.pinned.bytes + bytes <= self.max_pinned
            && self.pinned.bytes_of(key.instance()) + bytes <= self.max_pinned / 4;
        if summary.holds_safety_state() && room {
            self.pinned.put(key, summary, stamp);
        } else {
            self.unpinned += u64::from(summary.holds_safety_state());
            self.lru.put(key, summary, stamp);
        }
    }

    /// What happened to the CPU measurements of the runs fed in so far.
    pub fn cpu_counts(&self) -> CpuCounts {
        self.cpu_counts
    }

    /// Keys held (both levels) that have no CPU sample, so their CPU is not learned.
    pub fn unsampled_keys(&self) -> usize {
        [&self.lru, &self.pinned]
            .iter()
            .flat_map(|table| table.map.values())
            .filter(|entry| !entry.summary.has_cpu_sample())
            .count()
    }

    /// How many times a key with safety state could not be given a place in the safety
    /// table because it was full (an operator signal to raise the limit).
    pub fn unpinned(&self) -> u64 {
        self.unpinned
    }

    /// Trims the main table: `instance`'s keys to its quota, then every key to the table's
    /// bound, the keys whose last run is the oldest first.
    fn evict(&mut self, instance: &Instance) {
        self.lru.trim(Some(instance), self.per_instance);
        self.lru.trim(None, self.max_bytes);
    }

    /// Drops every summary idle for more than [`STALE_DAYS`] days on `now`, except
    /// that a summary holding a floor keeps the floor (safety state does not expire by
    /// idleness; it goes only by decay) and loses its samples.
    pub fn expire(&mut self, now: Day) {
        self.lru.expire(now);
        self.pinned.expire(now);
    }

    /// Stores a row read back from the durable store, replacing the in-memory row of
    /// the key unconditionally: the caller must not load a stored row over a newer
    /// in-memory floor. Its last run is the day its summary was last seen (the type docs),
    /// and the main table is trimmed to its bounds after it. A row that does not decode, or
    /// whose basis is not the key's, is not stored (the key stays cold) and is reported
    /// as [`Fallback::Corrupt`].
    pub fn insert_encoded(&mut self, key: &Key, bytes: &[u8]) -> Result<(), Fallback> {
        match Summary::decode(bytes) {
            Some(summary) if summary.basis() == key.basis() => {
                self.lru.take(key);
                self.pinned.take(key);
                let day = summary.last_seen();
                let stamp = Stamp {
                    day,
                    seq: self.stamp(day).seq,
                };
                self.place(key.clone(), summary, stamp);
                self.evict(key.instance());
                Ok(())
            }
            _ => Err(Fallback::Corrupt),
        }
    }

    /// Gives the summary of `key`, held, the lower bounds of a record read back from the durable
    /// store ([`Summary::encode_bounds`]) in place of its own; nothing else of it changes. A record
    /// that does not decode is not taken ([`Fallback::Corrupt`]), nor one of a key with no
    /// summary held ([`Fallback::Missing`]): its summary keeps the bounds it has.
    pub fn insert_encoded_bounds(&mut self, key: &Key, bytes: &[u8]) -> Result<(), Fallback> {
        let held = self.lru.get_mut(key);
        let summary = match held {
            Some(summary) => summary,
            None => self.pinned.get_mut(key).ok_or(Fallback::Missing)?,
        };
        *summary = summary.with_bounds(bytes).ok_or(Fallback::Corrupt)?;
        Ok(())
    }

    /// The memory floor to apply to every operation of `key`'s shape that is not yet
    /// granted, on every path, including when [`Summaries::estimate`] answers
    /// [`Fallback::Stale`] or [`Fallback::OverCap`]: the L2 floor, strictly below `bounds.host_memory`; 0 when none. A floor
    /// does not expire by idleness, only by decay.
    pub fn key_floor(&self, key: &Key, bounds: &Bounds) -> u64 {
        // Idleness does not expire a floor.
        self.get(&key.l2())
            .map_or(0, |summary| summary.floor(bounds))
    }

    /// The memory the high end of the recent samples of `key` asks for on `now`, whatever
    /// their number or dispersion: `round_up_256MiB(max(1.2 * max(p95, returning, held) +
    /// 128 MiB, floor))`, at least [`crate::MIN_MEMORY`], where `p95` is the nearest-rank 95th
    /// percentile of the last 32 samples (the largest under 20 samples, the second largest
    /// from 20 on), `returning` the heavy mode that came back over the last 256 or more runs
    /// (the second largest of their nine chunk maxima: what runs in two different chunks of 32
    /// reached) and `held` the largest held sample of those runs, over the fresh summaries of
    /// the key's levels (the larger of L1 and L2). One outlier run among 20 or more does not
    /// hold it up, nor does a heavy run older than the last 32 that no run of another chunk
    /// matched; a heavy mode that comes back after longer stretches of light runs, a run that
    /// reached its booking and a kill's floor do. `None` when no fresh summary holds a memory sample.
    /// It ignores the default booking, [`N_MIN`] and the mixed rule, and it can reach
    /// `bounds.host_memory`: the caller decides what that means.
    pub fn peak_memory(&self, key: &Key, now: Day, bounds: &Bounds) -> Option<u64> {
        let now = now.min(Day(MAX_DAY));
        let l1 = if key.has_cfg() { self.get(key) } else { None };
        [l1, self.get(&key.l2())]
            .into_iter()
            .flatten()
            .filter(|summary| fresh(summary, now))
            .filter_map(|summary| summary.peak_memory(bounds))
            .max()
    }

    /// The memory a typical recent sample of `key` asks for on `now`:
    /// `round_up_256MiB(1.2 * median + 128 MiB)` of the last 32 samples (the larger middle one
    /// for an even count), at least [`crate::MIN_MEMORY`], over the fresh summaries of the
    /// key's levels (the larger of L1 and L2). `None` when no fresh summary holds a memory
    /// sample. A key that stands in for another (a kind for a target with no run of its own)
    /// books the larger of this and the 90th percentile ([`Summaries::stand_in_memory`]). A
    /// level's kill floor counts only while that level is raise-only on `now`, that is while its
    /// kills are frequent (two own-limit kill events within [`crate::KILL_WINDOW_RUNS`] runs,
    /// for [`crate::RAISE_ONLY_DAYS`] days): one kill of one member raises that member's own key
    /// ([`Summaries::key_floor`]), not every key the level stands in for. It can reach
    /// `bounds.host_memory`.
    pub fn median_memory(&self, key: &Key, now: Day, bounds: &Bounds) -> Option<u64> {
        let now = now.min(Day(MAX_DAY));
        let l1 = if key.has_cfg() { self.get(key) } else { None };
        [l1, self.get(&key.l2())]
            .into_iter()
            .flatten()
            .filter(|summary| fresh(summary, now))
            .filter_map(|summary| summary.median_memory(bounds, now))
            .max()
    }

    /// What a job whose own class has no run of its own books from `key` on `now`, which stands
    /// in for it: the larger of [`Summaries::median_memory`] and the same figure with the
    /// nearest-rank [`crate::STAND_IN_PERMILLE`]th percentile of the last 32 samples (the
    /// `ceil(0.9 x n)`-th smallest) in place of their median,
    /// `round_up_256MiB(1.2 * p90 + 128 MiB)`, at least [`crate::MIN_MEMORY`], over the fresh
    /// summaries of the key's levels (the larger of L1 and L2), a level's kill floor only while
    /// that level is raise-only on `now`. `None` when no fresh summary holds a memory sample. It
    /// can reach `bounds.host_memory`.
    pub fn stand_in_memory(&self, key: &Key, now: Day, bounds: &Bounds) -> Option<u64> {
        let now = now.min(Day(MAX_DAY));
        let l1 = if key.has_cfg() { self.get(key) } else { None };
        [l1, self.get(&key.l2())]
            .into_iter()
            .flatten()
            .filter(|summary| fresh(summary, now))
            .filter_map(|summary| summary.stand_in_memory(bounds, now))
            .max()
    }

    /// The flat figure of the mean memory charge of `key` on `now`
    /// (`docs/design/memory-host-charge.md`, section 3.4), in bytes: the plain mean of the last
    /// 32 memory samples of the first fresh level (L1, then L2) that holds a memory sample
    /// ([`Summary`]'s ring), with no margin, step, least booking or floor; `None` when no fresh
    /// level holds one. It can reach `bounds.host_memory`: the caller decides what that means.
    #[must_use]
    pub fn mean_memory(&self, key: &Key, now: Day) -> Option<u64> {
        self.first_fresh_memory(key, now, Summary::mean_memory)
    }

    /// The flat figure of the memory charge of a job whose own class has no run of its own, read
    /// from `key` on `now`, which stands in for it, in bytes: the larger of
    /// [`Summaries::mean_memory`] and the nearest-rank [`crate::STAND_IN_PERMILLE`]th percentile
    /// of the same last 32 memory samples (the `ceil(0.9 x n)`-th smallest), with no margin, step,
    /// least booking or floor; `None` when no fresh level holds a memory sample. It can reach
    /// `bounds.host_memory`: the caller decides what that means.
    #[must_use]
    pub fn stand_in_memory_charge(&self, key: &Key, now: Day) -> Option<u64> {
        self.first_fresh_memory(key, now, Summary::stand_in_charge)
    }

    /// The highest measured memory in the summary of `key` on `now`, in bytes: the larger of the
    /// largest of the last 32 memory samples (each a run's peak; kills and held samples as
    /// recorded) and the largest lower bound of a recent run that ended cancelled or lost
    /// ([`Summary::memory_lower_bound`]), of the first fresh level (L1, then L2) that holds either,
    /// with no margin, step, least booking or floor. `None` when no fresh level holds one (no run
    /// of `key` measured its memory, or none recently enough). It can reach `bounds.host_memory`:
    /// the caller decides what that means.
    #[must_use]
    pub fn max_memory(&self, key: &Key, now: Day) -> Option<u64> {
        self.first_fresh_memory(key, now, |summary| {
            summary.max_memory().max(summary.memory_lower_bound())
        })
    }

    /// `read` of the first fresh level of `key` on `now` (L1, then L2) for which it gives a
    /// figure; `None` when none does.
    fn first_fresh_memory(
        &self,
        key: &Key,
        now: Day,
        read: fn(&Summary) -> Option<u64>,
    ) -> Option<u64> {
        let now = now.min(Day(MAX_DAY));
        let l1 = if key.has_cfg() { self.get(key) } else { None };
        [l1, self.get(&key.l2())]
            .into_iter()
            .flatten()
            .filter(|summary| fresh(summary, now))
            .find_map(read)
    }

    /// The largest lower bound of the memory of `key` on `now`, in bytes
    /// ([`Summary::memory_lower_bound`]: the peak plus the swap peak of a recent run of it that
    /// ended cancelled or lost after its memory was measured, below the host, with no margin),
    /// from the first fresh level (L1, then L2) that holds one; `None` when no fresh level does.
    /// It is no estimate, mean or curve: the caller charges at least it.
    #[must_use]
    pub fn memory_lower_bound(&self, key: &Key, now: Day) -> Option<u64> {
        let now = now.min(Day(MAX_DAY));
        let l1 = if key.has_cfg() { self.get(key) } else { None };
        [l1, self.get(&key.l2())]
            .into_iter()
            .flatten()
            .filter(|summary| fresh(summary, now))
            .find_map(Summary::memory_lower_bound)
    }

    /// The CPU estimate of `key` on `now`, in millicores, from the first fresh level (L1,
    /// then L2) that holds a CPU sample, whatever its number of memory samples; `None` when
    /// no fresh level holds one (the caller books its own unlearned CPU).
    pub fn cpu(&self, key: &Key, now: Day, bounds: &Bounds) -> Option<u32> {
        self.first_fresh_cpu((key, now, bounds), Summary::cpu)
    }

    /// What a job whose own class has no CPU sample of its own books from `key` on `now`, which
    /// stands in for it, in millicores: the larger of [`Summaries::cpu`] and the same figure with
    /// the nearest-rank [`crate::STAND_IN_PERMILLE`]th percentile of the recent runs' means in
    /// place of their median; `None` when no fresh level holds a CPU sample.
    pub fn stand_in_cpu(&self, key: &Key, now: Day, bounds: &Bounds) -> Option<u32> {
        self.first_fresh_cpu((key, now, bounds), Summary::stand_in_cpu)
    }

    /// `read` under `bounds` of the first fresh level of `key` on `now` (L1, then L2) that holds
    /// a CPU sample; `None` when none does. One function pointer type, so every reading runs the
    /// same code.
    fn first_fresh_cpu(
        &self,
        (key, now, bounds): (&Key, Day, &Bounds),
        read: fn(&Summary, &Bounds) -> u32,
    ) -> Option<u32> {
        let now = now.min(Day(MAX_DAY));
        let l1 = if key.has_cfg() { self.get(key) } else { None };
        [l1, self.get(&key.l2())]
            .into_iter()
            .flatten()
            .find(|summary| fresh(summary, now) && summary.has_cpu_sample())
            .map(|summary| read(summary, bounds))
    }

    /// What a job of `key` is charged flat by a curve host on `now`, in millicores
    /// ([`Summary::curve_cpu_millis`]), from the first fresh level (L1, then L2) that holds a CPU
    /// sample; `None` when no fresh level holds one (the caller charges its own unlearned CPU).
    #[must_use]
    pub fn curve_cpu_millis(&self, key: &Key, now: Day, bounds: &Bounds) -> Option<u32> {
        self.first_fresh_cpu((key, now, bounds), Summary::curve_cpu_millis)
    }

    /// What a job whose own class has no CPU sample of its own is charged flat by a curve host from
    /// `key` on `now`, which stands in for it, in millicores
    /// ([`Summary::stand_in_curve_cpu_millis`]: the larger of the median and the nearest-rank
    /// [`crate::STAND_IN_PERMILLE`]th percentile of the recent runs' means, as sampled), from the
    /// first fresh level (L1, then L2) that holds a CPU sample; `None` when no fresh level holds
    /// one.
    #[must_use]
    pub fn stand_in_curve_cpu_millis(&self, key: &Key, now: Day, bounds: &Bounds) -> Option<u32> {
        self.first_fresh_cpu((key, now, bounds), Summary::stand_in_curve_cpu_millis)
    }

    /// The size to book for an action of `key` on `now`, or why there is none.
    ///
    /// The first level with at least [`N_MIN`] samples answers; failing that the first
    /// with enough samples to raise (the estimate is then at least the default
    /// booking). Both levels' floors apply, and a raise-only state at either level
    /// forbids lowering. The client's `hint` is never lowered. A result that would
    /// reach `bounds.host_memory` (hint included) is [`Fallback::OverCap`]: the crate
    /// never returns a whole-host booking.
    pub fn estimate(
        &self,
        key: &Key,
        now: Day,
        bounds: &Bounds,
        hint: &Hint,
    ) -> Result<Estimate, Fallback> {
        let now = now.min(Day(MAX_DAY));
        let l1 = if key.has_cfg() { self.get(key) } else { None };
        let l2 = self.get(&key.l2());
        let levels = [(Level::L1, l1), (Level::L2, l2)]
            .map(|(level, summary)| (level, summary.filter(|s| fresh(s, now))));
        if levels.iter().all(|(_, summary)| summary.is_none()) {
            return Err(if l1.or(l2).is_some() {
                Fallback::Stale
            } else {
                Fallback::Missing
            });
        }
        let enough = |summary: &Summary| summary.samples() >= N_MIN;
        let (level, chosen) = levels
            .iter()
            .find_map(|(level, s)| s.filter(|s| enough(s)).map(|s| (*level, s)))
            .or_else(|| {
                levels
                    .iter()
                    .find_map(|(level, s)| s.filter(|s| s.usable()).map(|s| (*level, s)))
            })
            .ok_or(Fallback::Cold)?;
        let held = levels.iter().filter_map(|(_, summary)| *summary);
        let raise_only = held.clone().any(|summary| summary.raise_only(now));
        let floor = held.map(|summary| summary.floor(bounds)).fold(0, u64::max);
        let memory = chosen
            .memory(bounds, raise_only)
            .max(floor)
            .max(hint.memory_bytes.unwrap_or(0));
        if memory >= bounds.host_memory {
            return Err(Fallback::OverCap);
        }
        Ok(Estimate {
            memory_bytes: memory,
            cpu_millis: chosen.cpu(bounds).max(hint.cpu_millis.unwrap_or(0)),
            level,
            life_minutes: chosen.life_minutes(),
        })
    }
}

fn fresh(summary: &Summary, now: Day) -> bool {
    now.0.saturating_sub(summary.last_seen().0) <= STALE_DAYS
}
