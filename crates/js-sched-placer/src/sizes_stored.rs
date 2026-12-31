//! The learned sizes a server keeps in its store, so that a start changes nothing about how jobs
//! are booked (`docs/design/sizing.md`, "Where the history lives"): the summary of every key the
//! history sizes from, the profiles of every class, and the job allocations live at the last
//! pass, in the rows of `js_jobs::SizesHead` and `sizes/row/`.
//!
//! - **Written after each pass** that changed them ([`SchedPlacer::write_sizes`]): the rows of
//!   the keys and classes a run taught since the last write, deletions for those an eviction
//!   dropped, and the head with the live allocations, in one transaction at the head's version.
//!   What is written is what the passes size from: while a start's teaching of the ended jobs
//!   is under way, its interim history. Nothing is written before the bounds of the hosts are
//!   known, while runs wait for them.
//! - **Loaded before the server listens** ([`SchedPlacer::load_sizes`]): a start takes the head
//!   over at the version it read (the server before it, whose next write then finds another
//!   version, writes no more), then reads every row and holds what they hold as its history,
//!   with the live allocations of the head as those of its last pass. Its first pass therefore
//!   sizes every job as the last server's next pass would have, and teaches the jobs freed since
//!   that server's last write as that pass would have. No ended job is read: the rows are at
//!   most one a key and one a class the history keeps, whatever the store's history, and the
//!   history is bounded by the bytes it holds (`js_sizing::MAX_BYTES`,
//!   `js_sizing::MAX_PINNED_BYTES`, and the profiles' budget in `sizes_profile_bound`, which the
//!   rows a start loads are held to once read).
//! - **A store with no head** (no server of this build wrote one) or one whose head this build
//!   cannot read loads nothing: the start teaches the sizes from the ended jobs as before, and
//!   writes what it sizes from, so the next start loads it.
//!
//! A row is named by its kind, `s` for a summary, `b` for the lower bounds beside it (a key whose
//! recent runs were cancelled or lost after their memory was measured,
//! [`js_sizing::Summary::encode_bounds`]; written with the summary, and deleted once it has none),
//! `c` for a class's profiles, `m` for what its
//! memory checks measured ([`js_sizing::StoredMemoryChecks`]), `t` for what its memory runs
//! held span by span after 128 s ([`js_sizing::StoredTailSpans`]) and `r` for the series its CPU
//! runs and its memory runs recorded ([`js_sizing::StoredRunCurves`]), all three written and
//! deleted with the class's row, and the hex of its key's stored form ([`js_sizing::Key::encode`]).
//! A row that does not decode is left out of the history (its key is cold) and deleted by the
//! next write, and so is a memory checks, spans or series row of a class with no row. A class with
//! no memory checks row (a server of a build before it kept none) starts its memory checks'
//! windows empty, and one with no spans row reads each of its memory runs at its peak after 128 s
//! in every span it reached, until its runs are learned again. A build before the `m`, `t`, `r` or
//! `b` kind reads such a row as one of no kind it writes, and deletes it. A `b` row is given to its
//! key's summary once every row is read; one whose key has no summary, or that does not decode, is
//! left out and deleted by the next write, and a summary with no `b` row (a build before it wrote
//! the summary) has no bound, so a build before the kind reads the summaries this one writes and
//! loses only the bounds.
//!
//! The `c`, `m` and `t` rows are written in the shapes the build before the `r` kind reads, so
//! that build reads what this one writes and only loses the series. A class with no `r` row (a
//! server of that build wrote the class), or whose row holds fewer runs than its profiles keep,
//! has the missing series converted from its profiles when the rows are loaded
//! ([`js_sizing::RunCurves::completed`]); a write then stores them, once, and they are replaced as
//! the class learns runs.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{
    Booked, IdSource, JobId, JobStore, JobStoreError, SizesHead, SizesWrite, StoredHead,
};
use js_sizing::{
    Key, StoredClass, StoredMemoryChecks, StoredRunCurves, StoredTailSpans, Summaries, Summary,
};
use js_state::{StoreTime, Version};
use tracing::{info, warn};

use super::JobSizes;
use super::profile::{ClassProfile, Profiles};
use crate::place::SchedPlacer;

/// How many times a start reads the head again when another server wrote it between the read
/// and the start's take-over (a server writes once a pass, so twice is already rare); past it, the
/// start loads what the head holds then and writes nothing.
const TAKE_TRIES: usize = 8;

/// The first letter of a summary's row name.
const SUMMARY: char = 's';

/// The first letter of the row name of a summary's lower bounds.
const BOUNDS: char = 'b';

/// The first letter of a class's row name.
const CLASS: char = 'c';

/// The first letter of the row name of what a class's memory checks measured.
const MEMORY_CHECKS: char = 'm';

/// The first letter of the row name of what a class's memory runs held span by span after 128 s.
const TAIL_SPANS: char = 't';

/// The first letter of the row name of the series a class's CPU runs and memory runs recorded.
const RUN_CURVES: char = 'r';

/// What the store holds of the learned sizes, as far as this server wrote or read it, and what
/// changed since its last write.
#[derive(Debug, Default)]
pub(super) struct Stored {
    /// The server's start and the version of the head it last wrote or read: `Some` while it
    /// writes; `None` for sizes no server set up to write, and once another server took them
    /// over.
    writer: Option<Writer>,
    /// The keys whose summary has a row.
    summaries: BTreeSet<Key>,
    /// The keys whose summary's lower bounds have a row.
    bounds: BTreeSet<Key>,
    /// The keys whose class has a row of its profiles.
    classes: BTreeSet<Key>,
    /// The keys whose class has a row of what its memory checks measured.
    memory: BTreeSet<Key>,
    /// The keys whose class has a row of what its memory runs held span by span.
    spans: BTreeSet<Key>,
    /// The keys whose class has a row of the series its runs recorded.
    curves: BTreeSet<Key>,
    /// The keys whose summary changed since the last write.
    changed_summaries: BTreeSet<Key>,
    /// The keys whose class's profiles changed since the last write.
    changed_classes: BTreeSet<Key>,
    /// The keys whose series a load made from their profiles, which the next write stores in their
    /// `r` rows alone: the class's other rows are as they were read.
    changed_curves: BTreeSet<Key>,
    /// The rows a load read that did not decode, deleted by the next write.
    unread: BTreeSet<String>,
    /// The live allocations the last write named; `None` before the first.
    live: Option<BTreeMap<JobId, Booked>>,
}

/// A server that writes its sizes.
#[derive(Debug, Clone, Copy)]
struct Writer {
    /// When it started, on the store's clock.
    started: StoreTime,
    /// The version of the head it last wrote or read; `None` while the store holds none.
    after: Option<Version>,
}

impl Stored {
    /// Counts the summary of `key` changed, while this server writes.
    pub(super) fn summary_changed(&mut self, key: &Key) {
        if self.writer.is_some() {
            self.changed_summaries.insert(key.clone());
        }
    }

    /// Counts the profiles of the class `key` changed, while this server writes.
    pub(super) fn class_changed(&mut self, key: &Key) {
        if self.writer.is_some() {
            self.changed_classes.insert(key.clone());
        }
    }
}

/// A write of the sizes taken ([`JobSizes::take_write`]), with what it wrote, to be counted
/// written or changed again.
#[derive(Debug)]
pub(crate) struct Taken {
    started: StoreTime,
    write: SizesWrite,
    summaries: BTreeSet<Key>,
    /// The keys whose lower bounds row it deletes, counted stored again if it does not commit.
    bounds: BTreeSet<Key>,
    classes: BTreeSet<Key>,
    unread: BTreeSet<String>,
}

/// What a start loaded ([`SchedPlacer::load_sizes`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct LoadedSizes {
    /// The keys whose summary it loaded.
    pub summaries: usize,
    /// The classes whose profiles it loaded.
    pub classes: usize,
    /// The rows that did not decode, left out.
    pub unread: usize,
    /// The live allocations of the last server's last pass.
    pub live: usize,
    /// Whether this server writes the sizes from now on: it took the head over.
    pub writes: bool,
}

/// The name of the row of `key` of the kind `kind`: the kind's letter and the hex of the key's
/// stored form.
fn row_name(kind: char, key: &Key) -> String {
    let mut name = String::from(kind);
    for byte in key.encode() {
        name.push_str(&format!("{byte:02x}"));
    }
    name
}

/// The kind and the key the row name `name` names; `None` for a name no row of this build has.
fn parse_name(name: &str) -> Option<(char, Key)> {
    let kind = name.chars().next()?;
    let hex = name.get(1..)?;
    let bytes = (0..hex.len() / 2)
        .map(|at| u8::from_str_radix(hex.get(at * 2..at * 2 + 2)?, 16).ok())
        .collect::<Option<Vec<u8>>>()?;
    let key = Key::decode(&bytes)?;
    Some((kind, key)).filter(|(kind, key)| row_name(*kind, key) == name)
}

/// What the rows of the learned sizes hold, read page by page.
#[derive(Default)]
struct Rows {
    summaries: Summaries,
    profiles: Profiles,
    summary_keys: BTreeSet<Key>,
    class_keys: BTreeSet<Key>,
    /// What the lower bounds rows held, until every row is read ([`Rows::settle`]).
    bounds: BTreeMap<Key, Vec<u8>>,
    bounds_keys: BTreeSet<Key>,
    /// What the memory checks rows held, until every row is read ([`Rows::settle`]).
    memory: BTreeMap<Key, StoredMemoryChecks>,
    memory_keys: BTreeSet<Key>,
    /// What the spans rows held, until every row is read ([`Rows::settle`]).
    spans: BTreeMap<Key, StoredTailSpans>,
    spans_keys: BTreeSet<Key>,
    /// What the series rows held, until every row is read ([`Rows::settle`]).
    curves: BTreeMap<Key, StoredRunCurves>,
    curve_keys: BTreeSet<Key>,
    /// The classes whose series a load made from their profiles, which the first write stores.
    converted: BTreeSet<Key>,
    unread: BTreeSet<String>,
}

impl Rows {
    /// Takes the row `name` holding `bytes`: a summary, its lower bounds, a class's profiles, its
    /// memory checks, its spans or its series, or a row that does not decode.
    fn take(&mut self, name: String, bytes: &[u8]) {
        let parsed = parse_name(&name);
        let taken = match parsed {
            Some((SUMMARY, key)) => {
                let taken = self.summaries.insert_encoded(&key, bytes).is_ok();
                taken.then(|| self.summary_keys.insert(key))
            }
            Some((BOUNDS, key)) => Some(self.bounds.insert(key, bytes.to_vec()).is_none()),
            Some((CLASS, key)) => StoredClass::decode(bytes).map(|class| {
                self.profiles
                    .insert(key.clone(), ClassProfile::of_stored(class));
                self.class_keys.insert(key)
            }),
            Some((MEMORY_CHECKS, key)) => StoredMemoryChecks::decode(bytes)
                .map(|checks| self.memory.insert(key, checks).is_none()),
            Some((TAIL_SPANS, key)) => {
                StoredTailSpans::decode(bytes).map(|spans| self.spans.insert(key, spans).is_none())
            }
            Some((RUN_CURVES, key)) => StoredRunCurves::decode(bytes)
                .map(|curves| self.curves.insert(key, curves).is_none()),
            _ => None,
        };
        if taken.is_none() {
            self.unread.insert(name);
        }
    }

    /// Gives each class read the memory checks, the spans and the series its rows held, once every
    /// row is read, the series completed from its profiles and spans (a class with no series row
    /// has them converted); a memory checks, spans or series row of a class with no row is left
    /// out, and deleted by the next write. Gives each summary read the lower bounds its row held;
    /// a lower bounds row of a key with no summary, or that does not decode, is left out, and
    /// deleted by the next write.
    fn settle(&mut self) {
        for (key, bytes) in std::mem::take(&mut self.bounds) {
            if self.summaries.insert_encoded_bounds(&key, &bytes).is_ok() {
                self.bounds_keys.insert(key);
            } else {
                self.unread.insert(row_name(BOUNDS, &key));
            }
        }
        for (key, checks) in std::mem::take(&mut self.memory) {
            if self.profiles.take_memory(&key, checks) {
                self.memory_keys.insert(key);
            } else {
                self.unread.insert(row_name(MEMORY_CHECKS, &key));
            }
        }
        for (key, spans) in std::mem::take(&mut self.spans) {
            if self.profiles.take_spans(&key, spans) {
                self.spans_keys.insert(key);
            } else {
                self.unread.insert(row_name(TAIL_SPANS, &key));
            }
        }
        let settled = self
            .profiles
            .settle_curves(std::mem::take(&mut self.curves));
        self.curve_keys = settled.kept;
        self.converted = settled.converted;
        let orphans = settled.orphans.iter();
        self.unread
            .extend(orphans.map(|key| row_name(RUN_CURVES, key)));
    }
}

impl JobSizes {
    /// The write of what changed since the last one, when this server writes its sizes and the
    /// bounds of the hosts are known: the rows of the keys and classes
    /// that changed (deleted when they are no longer held), deletions for those an eviction
    /// dropped and for the rows a load could not read, and the head with the live allocations;
    /// `None` when nothing changed. What it writes is counted stored at once; a write that does
    /// not commit counts it changed again ([`JobSizes::unwritten`]). The bounds are known once
    /// a walk knew a host, and from then on no run waits for them ([`JobSizes::set_bounds`]).
    pub(crate) fn take_write(&mut self) -> Option<Taken> {
        let writer = self.stored.writer?;
        // With bounds known no run waits for them: `JobSizes::set_bounds` taught every one.
        self.bounds?;
        let summaries = std::mem::take(&mut self.stored.changed_summaries);
        let classes = std::mem::take(&mut self.stored.changed_classes);
        let sizing = self
            .held
            .as_ref()
            .map_or(&self.summaries, |held| &held.interim);
        // The rows a load could not read are deleted first, so a row of the same name this write
        // puts is kept.
        let unread = std::mem::take(&mut self.stored.unread);
        let mut rows: Vec<(String, Option<Vec<u8>>)> =
            unread.iter().map(|name| (name.clone(), None)).collect();
        let bounds = bounds_rows(&summaries, (&mut self.stored.bounds, sizing), &mut rows);
        let summaries = changed_rows(
            (summaries, &mut self.stored.summaries, sizing.len()),
            (SUMMARY, |key| sizing.get(key).is_some()),
            |key| sizing.get(key).map(Summary::encode),
            &mut rows,
        );
        let profiles = self.profiles.as_ref();
        let held_classes = profiles.map_or(0, Profiles::len);
        let class_of = |key: &Key| profiles.and_then(|profiles| profiles.get(key));
        let memory = changed_rows(
            (classes.clone(), &mut self.stored.memory, held_classes),
            (MEMORY_CHECKS, |key| class_of(key).is_some()),
            |key| class_of(key).map(|class| class.stored_memory().encode()),
            &mut rows,
        );
        let spans = changed_rows(
            (classes.clone(), &mut self.stored.spans, held_classes),
            (TAIL_SPANS, |key| class_of(key).is_some()),
            |key| class_of(key).map(|class| class.stored_spans().encode()),
            &mut rows,
        );
        let mut converted = std::mem::take(&mut self.stored.changed_curves);
        converted.extend(classes.iter().cloned());
        let curves = changed_rows(
            (converted, &mut self.stored.curves, held_classes),
            (RUN_CURVES, |key| class_of(key).is_some()),
            |key| class_of(key).map(|class| class.stored_curves().encode()),
            &mut rows,
        );
        let mut classes = changed_rows(
            (classes, &mut self.stored.classes, held_classes),
            (CLASS, |key| class_of(key).is_some()),
            |key| class_of(key).map(|class| class.stored().encode()),
            &mut rows,
        );
        classes.extend(memory);
        classes.extend(spans);
        classes.extend(curves);
        let unchanged = self.stored.live.as_ref() == Some(&self.live);
        if rows.is_empty() & unchanged {
            return None;
        }
        let head = SizesHead {
            writer: writer.started,
            live: self.live.clone(),
        };
        Some(Taken {
            started: writer.started,
            write: SizesWrite {
                rows,
                head,
                after: writer.after,
            },
            summaries,
            bounds,
            classes,
            unread,
        })
    }

    /// Counts `taken` written, its head at `version`.
    pub(crate) fn written(&mut self, taken: Taken, version: Version) {
        self.stored.writer = Some(Writer {
            started: taken.started,
            after: Some(version),
        });
        self.stored.live = Some(taken.write.head.live);
    }

    /// Counts what `taken` would have written changed again, so the next write writes it.
    pub(crate) fn unwritten(&mut self, taken: &Taken) {
        let stored = &mut self.stored;
        stored
            .changed_summaries
            .extend(taken.summaries.iter().cloned());
        stored.changed_classes.extend(taken.classes.iter().cloned());
        stored.bounds.extend(taken.bounds.iter().cloned());
        stored.unread.extend(taken.unread.iter().cloned());
    }

    /// Counts every key and class the passes size from changed: what a teaching does when the
    /// history it taught takes the place of the one the passes sized from, and what a write does
    /// after another server's write, to write over its rows.
    pub(super) fn all_changed(&mut self) {
        let keys: Vec<Key> = self.sizing().keys().cloned().collect();
        keys.iter().for_each(|key| self.stored.summary_changed(key));
        let profiles = self.profiles.iter();
        let classes: Vec<Key> = profiles
            .flat_map(|profiles| profiles.keys())
            .cloned()
            .collect();
        classes
            .iter()
            .for_each(|key| self.stored.class_changed(key));
    }

    /// Takes the head the store holds after a write of this server, which started at `started`,
    /// did not commit, and the rows it holds (`rows`): a head written by a server that started
    /// after this one means this one writes no more; any other is the head the next write commits
    /// against, and the next write writes every row over the ones the store holds and deletes
    /// those this history does not hold.
    fn heard(&mut self, started: StoreTime, stored: Option<StoredHead>, rows: Rows) {
        let later = stored
            .as_ref()
            .and_then(|stored| stored.head.as_ref())
            .is_some_and(|head| head.writer > started);
        if later {
            self.stored = Stored::default();
            info!("another server took the stored job sizes over: this server writes them no more");
            return;
        }
        self.stored.writer = Some(Writer {
            started,
            after: stored.map(|stored| stored.version),
        });
        self.stored.summaries.extend(rows.summary_keys);
        self.stored.bounds.extend(rows.bounds_keys);
        self.stored.classes.extend(rows.class_keys);
        self.stored.memory.extend(rows.memory_keys);
        self.stored.spans.extend(rows.spans_keys);
        self.stored.curves.extend(rows.curve_keys);
        self.stored.unread.extend(rows.unread);
        self.stored.live = None;
        self.all_changed();
    }

    /// Holds what `rows` and `head` hold as this history, which writes from now on as `writer`
    /// says.
    fn hold(&mut self, rows: Rows, live: BTreeMap<JobId, Booked>, writer: Option<Writer>) {
        self.summaries = rows.summaries;
        let keeps_profiles = self.profiles.is_some();
        // The loaded profiles are held to the budget of those they replace, and count what goes
        // on their counters.
        if let Some(replaced) = self.profiles.as_ref() {
            let mut profiles = rows.profiles;
            profiles.carry_from(replaced);
            self.profiles = Some(profiles);
        }
        self.live = live.clone();
        self.stored = Stored {
            writer,
            summaries: rows.summary_keys,
            bounds: rows.bounds_keys,
            classes: rows.class_keys,
            memory: rows.memory_keys,
            spans: rows.spans_keys,
            curves: rows.curve_keys,
            // The series a load made from the profiles are stored by the first write; a server
            // that keeps no profiles has none to store (a row it deletes was read).
            changed_curves: if keeps_profiles {
                rows.converted
            } else {
                BTreeSet::new()
            },
            unread: rows.unread,
            live: Some(live),
            ..Stored::default()
        };
    }
}

/// Adds to `rows` the lower bounds row of each key of `changed` whose summary in `sizing` has a
/// bound, and a deletion for each key of `stored` (the keys whose bounds have a row) whose summary
/// is gone or has none, and counts them in `stored`; answers the keys whose row it deletes, to
/// count stored again if the write does not commit. A key with neither a bound nor a row writes
/// nothing: most keys have no bound, and a summary's write deletes no row it never had.
fn bounds_rows(
    changed: &BTreeSet<Key>,
    (stored, sizing): (&mut BTreeSet<Key>, &Summaries),
    rows: &mut Vec<(String, Option<Vec<u8>>)>,
) -> BTreeSet<Key> {
    for key in changed {
        if let Some(bytes) = sizing.get(key).and_then(Summary::encode_bounds) {
            stored.insert(key.clone());
            rows.push((row_name(BOUNDS, key), Some(bytes)));
        }
    }
    let bound = |key: &Key| sizing.get(key).and_then(Summary::memory_lower_bound);
    let gone: BTreeSet<Key> = stored
        .iter()
        .filter(|key| bound(key).is_none())
        .cloned()
        .collect();
    for key in &gone {
        stored.remove(key);
        rows.push((row_name(BOUNDS, key), None));
    }
    gone
}

/// Adds to `rows` the row of each key of `changed` (`encode` gives its bytes, `None` for a key no
/// longer held, whose row is deleted) and a deletion for each key of `stored` an eviction dropped
/// (when `stored`, once changed, holds more than the `held` keys, `holds` saying which are), and
/// counts them in `stored`; answers the keys it wrote, to count changed again if the write does
/// not commit.
fn changed_rows(
    (changed, stored, held): (BTreeSet<Key>, &mut BTreeSet<Key>, usize),
    (kind, holds): (char, impl Fn(&Key) -> bool),
    encode: impl Fn(&Key) -> Option<Vec<u8>>,
    rows: &mut Vec<(String, Option<Vec<u8>>)>,
) -> BTreeSet<Key> {
    let mut wrote = changed;
    for key in &wrote {
        let bytes = encode(key);
        match &bytes {
            Some(_) => stored.insert(key.clone()),
            None => stored.remove(key),
        };
        rows.push((row_name(kind, key), bytes));
    }
    if stored.len() > held {
        let gone: Vec<Key> = stored.iter().filter(|key| !holds(key)).cloned().collect();
        for key in gone {
            stored.remove(&key);
            rows.push((row_name(kind, &key), None));
            wrote.insert(key);
        }
    }
    wrote
}

impl SchedPlacer {
    /// Loads the learned sizes `jobs` holds as this placer's history, before the server listens
    /// (the module docs): takes the head over at the version read (again, at most
    /// [`TAKE_TRIES`] times, when another server wrote it in between), then reads every row.
    /// Answers what it loaded; `None` when the store holds no head, or one this build cannot
    /// read, and the server teaches its sizes from the ended jobs instead (this placer writes
    /// what it sizes from, taking such a head over). A head a server that started later wrote
    /// is loaded and not taken over, and this placer writes nothing.
    ///
    /// # Errors
    /// The [`JobStoreError`] of a read or of the take-over: nothing is loaded, and this placer
    /// writes nothing.
    pub fn load_sizes<S: js_state::Store, I: IdSource>(
        &self,
        jobs: &JobStore<S, I>,
    ) -> Result<Option<LoadedSizes>, JobStoreError> {
        let started = jobs.now()?;
        let mut head = jobs.sizes_head()?;
        let mut writer = None;
        for _ in 0..TAKE_TRIES {
            let Some(stored) = &head else {
                writer = Some(Writer {
                    started,
                    after: None,
                });
                break;
            };
            let later = stored
                .head
                .as_ref()
                .is_some_and(|head| head.writer > started);
            if later {
                break;
            }
            let live = stored.head.as_ref().map(|head| head.live.clone());
            let take = SizesWrite {
                rows: Vec::new(),
                head: SizesHead {
                    writer: started,
                    live: live.unwrap_or_default(),
                },
                after: Some(stored.version),
            };
            if let Ok(version) = jobs.write_sizes(&take)? {
                writer = Some(Writer {
                    started,
                    after: Some(version),
                });
                break;
            }
            head = jobs.sizes_head()?;
        }
        let rows = self.read_rows(jobs)?;
        let Some(read) = head.and_then(|stored| stored.head) else {
            // No head this build reads: the rows are another build's, deleted by the first write.
            let mut engine = self.engine();
            let stored = &mut engine.sizes().stored;
            stored.writer = writer;
            stored.unread = rows.unread;
            stored
                .unread
                .extend(rows.summary_keys.iter().map(|key| row_name(SUMMARY, key)));
            let bounds = rows.bounds_keys.iter();
            stored
                .unread
                .extend(bounds.map(|key| row_name(BOUNDS, key)));
            stored
                .unread
                .extend(rows.class_keys.iter().map(|key| row_name(CLASS, key)));
            let memory = rows.memory_keys.iter();
            stored
                .unread
                .extend(memory.map(|key| row_name(MEMORY_CHECKS, key)));
            let spans = rows.spans_keys.iter();
            stored
                .unread
                .extend(spans.map(|key| row_name(TAIL_SPANS, key)));
            let curves = rows.curve_keys.iter();
            stored
                .unread
                .extend(curves.map(|key| row_name(RUN_CURVES, key)));
            return Ok(None);
        };
        let loaded = LoadedSizes {
            summaries: rows.summary_keys.len(),
            classes: rows.class_keys.len(),
            unread: rows.unread.len(),
            live: read.live.len(),
            writes: writer.is_some(),
        };
        self.engine().sizes().hold(rows, read.live, writer);
        Ok(Some(loaded))
    }

    /// Every row of the learned sizes `jobs` holds, read a page at a time.
    fn read_rows<S: js_state::Store, I: IdSource>(
        &self,
        jobs: &JobStore<S, I>,
    ) -> Result<Rows, JobStoreError> {
        let mut rows = Rows::default();
        let mut resume = None;
        loop {
            let page = jobs.sizes_rows(resume.as_ref())?;
            for (name, bytes) in page.rows {
                rows.take(name, &bytes);
            }
            resume = page.resume;
            if resume.is_none() {
                rows.settle();
                return Ok(rows);
            }
        }
    }

    /// Writes what changed in the sizes since the last write to `jobs` (the module docs), after a
    /// pass. A write that does not commit writes nothing, and the next one writes it; one that
    /// finds the head written by a server that started later ends this placer's writes. Neither,
    /// nor a store that fails, changes the pass: the write is logged and let go.
    pub(crate) fn write_sizes<S: js_state::Store, I: IdSource>(&self, jobs: &JobStore<S, I>) {
        let Some(taken) = self.engine().sizes().take_write() else {
            return;
        };
        match jobs.write_sizes(&taken.write) {
            Ok(Ok(version)) => self.engine().sizes().written(taken, version),
            Ok(Err(_)) => {
                let read = jobs
                    .sizes_head()
                    .and_then(|head| Ok((head, self.read_rows(jobs)?)));
                let mut engine = self.engine();
                let sizes = engine.sizes();
                sizes.unwritten(&taken);
                match read {
                    Ok((head, rows)) => sizes.heard(taken.started, head, rows),
                    Err(error) => warn!(%error, "the stored job sizes were not read again"),
                }
            }
            Err(error) => {
                warn!(%error, "the job sizes were not written to the store; the next pass writes them");
                self.engine().sizes().unwritten(&taken);
            }
        }
    }
}

#[cfg(test)]
#[path = "sizes_stored_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "sizes_stored_curves_tests.rs"]
mod curves_tests;

#[cfg(test)]
#[path = "sizes_stored_bounds_tests.rs"]
mod bounds_tests;

#[cfg(test)]
#[path = "sizes_stored_budget_tests.rs"]
mod budget_tests;
