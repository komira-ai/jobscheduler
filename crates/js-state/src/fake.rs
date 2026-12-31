//! The in-memory backend: the executable spec of the contract and the backend the
//! scheduler's simulations run against.
//!
//! A [`Fake`] keeps a live copy of its data and a durable copy. Every sync (it costs
//! [`FAKE_SYNC_COST`] of the injected clock) makes durable equal to live, copying only the
//! rows and feed rows written or removed since the last sync, so a sync's cost follows what
//! was committed and not how much the store holds; [`Fake::restart`] is a
//! crash: it drops the live copy and reopens from the durable one. Group commit is
//! visible in the clock: a batch costs one sync however many transactions it holds.
//!
//! [`Flaw`] names deliberate defects, at least one per clause. A fake built with a flaw must fail
//! the clause it breaks, which is what proves the clause can fail.

use std::collections::{BTreeMap, BTreeSet};
use std::ops::Bound;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use crate::clock::{Clock, ManualClock, StoreTime};
use crate::conformance::{Backend, C1_RACERS, C8_SNAPSHOT_PREFIX, RACE_KEY};
use crate::store::{Claim, Span, Store, TxnRead, page_of};
use crate::types::{
    Change, Changes, Commit, CommitStats, Cond, Conflict, Direction, Event, Op, ResumeToken,
    Revision, ScanPage, ScanRange, StoreError, Txn, Version, Versioned,
};

/// How much store time one durable sync takes on the fake.
pub const FAKE_SYNC_COST: Duration = Duration::from_millis(2);

/// The longest [`Flaw::ScanReadsPerRow`] waits between two rows for a commit, in wall
/// time: the check it breaks keeps a writer committing, so the wait ends long before.
const PER_ROW_COMMIT_WAIT: Duration = Duration::from_secs(5);

/// A deliberate defect: at least one per clause the suite checks.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Flaw {
    /// A correct store.
    None,
    /// C1: compare-and-set checks its version, lets go of the lock, and writes later, so
    /// concurrent callers on one version all win. Only on [`RACE_KEY`].
    NonLinearizableCas,
    /// C2: preconditions are checked one operation at a time, as each applies, so a
    /// failure leaves the earlier operations written.
    PartialTxn,
    /// C2: a counter is bumped outside the transaction, as a database sequence is, so an
    /// increment in a transaction that aborts is kept.
    CounterSurvivesAbort,
    /// C3: counters are not part of what a sync makes durable, so a restart reissues values.
    CounterNotDurable,
    /// C4: expiry is judged by the clock reading taken when the store opened, standing in
    /// for a caller's clock, not the store's current one.
    CallerClockExpiry,
    /// C4: a key is still live at the reading that equals its expiry (the check is
    /// `now <= expires_at`, not `now < expires_at`).
    InclusiveExpiry,
    /// C5: the feed returns rows past a revision that has not committed yet.
    FeedPastPending,
    /// C5 prefix edges: a prefix scan of a prefix that ends in `char::MAX` reads every key
    /// at or past the prefix, as a scan that takes a last character with no successor for a
    /// prefix with no upper bound would.
    PrefixScanOpenPastMax,
    /// C6: a write is acknowledged without the sync, so a crash loses it.
    AckBeforeSync,
    /// C7: every transaction pays its own sync, even inside a batch.
    Ungrouped,
    /// C7: every batch pays two syncs, which costs too little store time to miss the
    /// commit window, so only the sync count shows it.
    DoubleSync,
    /// C8: a range scan returns every key of its range, however small the limit.
    ScanIgnoresLimit,
    /// C8: a range scan begins at the prefix whatever lower bound it is given.
    ScanIgnoresLower,
    /// C8: an excluded lower bound is treated as included, so resuming a forward scan
    /// from a token returns the last key of the previous page again.
    ScanResumesAtToken,
    /// C8: a range scan is not clipped to its prefix, only to its bounds.
    ScanPastPrefix,
    /// C8: a forward scan runs on past its upper bound to the end of the prefix.
    ScanIgnoresUpper,
    /// C8: a forward scan treats an excluded upper bound as included.
    ScanIncludesExcludedUpper,
    /// C8: a reverse scan reads the forward page from the lower bound and reverses it,
    /// so it returns the first keys of the range, not the last.
    ScanReversesForwardPage,
    /// C8: a reverse scan treats an excluded upper bound as included, so resuming it
    /// from a token returns the last key of the previous page again.
    ScanReverseResumesAtToken,
    /// C8: the limit is applied before the expiry filter (`LIMIT` in SQL, expiry checked
    /// on the rows it returns), so an expired key in the window takes a row's place and
    /// the page comes back short with no token.
    ScanCountsExpired,
    /// C8: every non-empty page carries a token, the last one too.
    ScanTokenOnLastPage,
    /// C8: a resumed page holds only keys that were live when the scan's first page was
    /// read, as a cursor over the first page's snapshot would, so a key committed ahead
    /// of the token since is skipped.
    ScanSkipsAhead,
    /// C8: a resumed page shows each key's value as of the scan's first page.
    ScanStaleValues,
    /// C8: a page's keys are found under one lock, then each row's value is read again by
    /// key under a lock of its own, so a commit between two rows lands inside the page.
    /// Only under [`C8_SNAPSHOT_PREFIX`], where it also waits for a commit between rows
    /// so the defect shows on every page of more than one row.
    ScanReadsPerRow,
    /// C5 trim: `changes` never reports a stale cursor, so a read below the floor
    /// returns the rows that remain as if they were the whole feed.
    TrimKeepsNoFloor,
    /// C5 trim: a trim deletes the row one revision past its bound.
    TrimPastCursor,
    /// C5 trim: a trim returns one more than the rows it deleted.
    TrimMiscounts,
}

#[derive(Clone)]
struct Row {
    value: Vec<u8>,
    version: Version,
    expires_at: Option<StoreTime>,
}

impl Row {
    fn alive(&self, now: StoreTime) -> bool {
        self.expires_at.is_none_or(|at| at > now)
    }

    fn versioned(&self) -> Versioned {
        Versioned {
            value: self.value.clone(),
            version: self.version,
            expires_at: self.expires_at,
        }
    }
}

/// What the live copy changed since the last sync: the keys of the rows and the revisions
/// of the feed rows written or removed. A sync copies these alone to the durable copy; a
/// trim of the feed is copied by trimming the durable feed to the live floor.
#[derive(Clone, Default)]
struct Unsynced {
    rows: BTreeSet<String>,
    feed: BTreeSet<u64>,
}

#[derive(Clone, Default)]
struct Data {
    rows: BTreeMap<String, Row>,
    /// Every row of `rows` that has an expiry, by its expiry and key, so a reap reads only
    /// the rows that are due.
    expiring: BTreeSet<(StoreTime, String)>,
    /// Written by the live copy only; empty in the durable one.
    unsynced: Unsynced,
    counters: BTreeMap<String, u64>,
    feed: BTreeMap<u64, Change>,
    /// The highest revision handed out.
    head: u64,
    /// The highest revision a trim has removed the feed through. It is kept apart from
    /// the feed because the fake's revisions have gaps (a delete of an absent key takes
    /// one and writes no row), so the oldest row does not say where the floor is.
    trimmed: u64,
}

impl Data {
    /// Reserves `n` consecutive revisions and returns the first.
    fn alloc(&mut self, n: u64) -> u64 {
        let base = self.head + 1;
        self.head += n;
        base
    }

    /// Sets the row of `key` to `row`, or removes it when `row` is none, keeping
    /// `expiring` in step; the row it replaced.
    fn set_row(&mut self, key: &str, row: Option<Row>) -> Option<Row> {
        if let Some(at) = self.rows.get(key).and_then(|old| old.expires_at) {
            self.expiring.remove(&(at, key.to_owned()));
        }
        if let Some(at) = row.as_ref().and_then(|row| row.expires_at) {
            self.expiring.insert((at, key.to_owned()));
        }
        match row {
            Some(row) => self.rows.insert(key.to_owned(), row),
            None => self.rows.remove(key),
        }
    }

    /// [`Data::set_row`] for a write of the live copy, which the next sync copies.
    fn write_row(&mut self, key: &str, row: Option<Row>) -> Option<Row> {
        self.unsynced.rows.insert(key.to_owned());
        self.set_row(key, row)
    }

    /// Removes the feed row of `revision`, which the next sync copies.
    fn unfeed(&mut self, revision: u64) {
        self.unsynced.feed.insert(revision);
        self.feed.remove(&revision);
    }

    fn live_row(&self, key: &str, now: StoreTime) -> Option<&Row> {
        self.rows.get(key).filter(|row| row.alive(now))
    }

    fn check(&self, key: &str, cond: Cond, index: usize, now: StoreTime) -> Result<(), Conflict> {
        let row = self.live_row(key, now);
        let met = match cond {
            Cond::Any => true,
            Cond::Absent => row.is_none(),
            Cond::Version(version) => row.is_some_and(|row| row.version == version),
        };
        if met {
            Ok(())
        } else {
            Err(Conflict {
                index,
                key: key.to_owned(),
            })
        }
    }

    fn check_all(&self, txn: &Txn, now: StoreTime) -> Result<(), Conflict> {
        for (index, op) in txn.ops().iter().enumerate() {
            if let Some((key, cond)) = op.key_cond() {
                self.check(key, cond, index, now)?;
            }
        }
        Ok(())
    }

    /// Judges every precondition of `txn`, then writes it with the next revisions.
    fn commit_checked(&mut self, txn: &Txn, now: StoreTime) -> Result<Commit, Conflict> {
        self.check_all(txn, now)?;
        let base = self.alloc(txn.change_count());
        self.write(txn, now, base, false)
    }

    /// Increments the counter of each `Next` in `txn` (the C2 counter flaw).
    fn bump_counters(&mut self, txn: &Txn) {
        for op in txn.ops() {
            if let Op::Next { counter } = op {
                *self.counters.entry(counter.clone()).or_insert(0) += 1;
            }
        }
    }

    /// Deletes the feed rows at or below `bound` and raises the floor to it; how many.
    fn trim(&mut self, bound: u64) -> u64 {
        let keep = self.feed.split_off(&bound.saturating_add(1));
        let removed = std::mem::replace(&mut self.feed, keep).len() as u64;
        self.trimmed = self.trimmed.max(bound);
        removed
    }

    fn emit(&mut self, revision: u64, key: &str, event: Event) {
        let change = Change {
            revision: Revision(revision),
            key: key.to_owned(),
            event,
        };
        self.feed.insert(revision, change);
        self.unsynced.feed.insert(revision);
    }

    /// Removes the keys the clock has expired, one `Expire` row each in key order; returns
    /// how many.
    fn reap(&mut self, now: StoreTime) -> usize {
        // A row is expired at the reading that equals its expiry (see `Row::alive`).
        let due: BTreeSet<String> = self
            .expiring
            .iter()
            .take_while(|(at, _)| *at <= now)
            .map(|(_, key)| key.clone())
            .collect();
        for key in &due {
            let revision = self.alloc(1);
            self.write_row(key, None);
            self.emit(revision, key, Event::Expire);
        }
        due.len()
    }

    /// Makes `self`, the durable copy, equal to `live` by what `live` changed since the
    /// last sync, which it forgets; the counters are copied whole (there are few).
    fn sync_from(&mut self, live: &mut Data) {
        // The trim first: a feed row written below the floor after a trim is copied after.
        self.trim(live.trimmed);
        for key in std::mem::take(&mut live.unsynced.rows) {
            let row = live.rows.get(&key).cloned();
            self.set_row(&key, row);
        }
        for revision in std::mem::take(&mut live.unsynced.feed) {
            match live.feed.get(&revision) {
                Some(change) => self.feed.insert(revision, change.clone()),
                None => self.feed.remove(&revision),
            };
        }
        self.head = live.head;
        self.counters.clone_from(&live.counters);
    }

    /// Applies `txn` with the revisions from `base` on. With `check_each` a precondition
    /// is judged as its operation applies, not before the first one (the C2 flaw).
    fn write(
        &mut self,
        txn: &Txn,
        now: StoreTime,
        base: u64,
        check_each: bool,
    ) -> Result<Commit, Conflict> {
        let mut next_revision = base;
        let mut wrote = None;
        let mut counters = Vec::new();
        for (index, op) in txn.ops().iter().enumerate() {
            if check_each && let Some((key, cond)) = op.key_cond() {
                self.check(key, cond, index, now)?;
            }
            match op {
                Op::Put {
                    key, value, ttl, ..
                } => {
                    let revision = next_revision;
                    next_revision += 1;
                    let expires_at = ttl.map(|ttl| now.saturating_add(ttl));
                    let row = Row {
                        value: value.clone(),
                        version: Version(revision),
                        expires_at,
                    };
                    self.write_row(key, Some(row));
                    self.emit(revision, key, Event::Put(value.clone()));
                    wrote = Some(Revision(revision));
                }
                Op::Delete { key, .. } => {
                    let revision = next_revision;
                    next_revision += 1;
                    if self.write_row(key, None).is_some() {
                        self.emit(revision, key, Event::Delete);
                        wrote = Some(Revision(revision));
                    }
                }
                Op::Check { .. } => {}
                Op::Next { counter } => {
                    let value = self.counters.entry(counter.clone()).or_insert(0);
                    *value += 1;
                    counters.push(*value);
                }
            }
        }
        Ok(Commit {
            revision: wrote.unwrap_or(Revision(self.head)),
            counters,
        })
    }
}

/// What a decision of [`Fake::claim_decide`] reads: the live rows, under the lock it holds.
struct Seen<'a> {
    data: &'a Data,
    now: StoreTime,
}

impl TxnRead for Seen<'_> {
    fn get(&mut self, key: &str) -> Result<Option<Versioned>, StoreError> {
        Ok(self.data.live_row(key, self.now).map(Row::versioned))
    }

    fn scan_prefix(&mut self, prefix: &str) -> Result<Vec<(String, Versioned)>, StoreError> {
        Ok(self
            .data
            .rows
            .range::<str, _>((Bound::Included(prefix), Bound::Unbounded))
            .take_while(|(key, _)| key.starts_with(prefix))
            .filter(|(_, row)| row.alive(self.now))
            .map(|(key, row)| (key.clone(), row.versioned()))
            .collect())
    }
}

struct Inner {
    live: Data,
    durable: Data,
    /// The first revision of each transaction that has taken revisions and not yet
    /// committed (see [`Fake::prepare`]).
    pending: BTreeSet<u64>,
    stats: CommitStats,
}

impl Inner {
    fn reopened(durable: Data) -> Inner {
        Inner {
            live: durable.clone(),
            durable,
            pending: BTreeSet::new(),
            stats: CommitStats::default(),
        }
    }
}

/// Holds the callers of a racing compare-and-set until all have checked (the C1 flaw).
#[derive(Default)]
struct Gate {
    arrived: Mutex<usize>,
    all_here: Condvar,
}

impl Gate {
    fn arrive(&self, racers: usize) {
        let mut arrived = lock(&self.arrived);
        *arrived += 1;
        self.all_here.notify_all();
        let _released = self
            .all_here
            .wait_while(arrived, |arrived| *arrived < racers)
            .unwrap_or_else(PoisonError::into_inner);
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

fn races_on(txn: &Txn, race_key: &str) -> bool {
    txn.ops()
        .iter()
        .any(|op| matches!(op.key_cond(), Some((key, Cond::Version(_))) if key == race_key))
}

/// A transaction that has taken its revisions but not committed (see [`Fake::prepare`]).
pub struct Deferred {
    txn: Txn,
    base: u64,
}

/// The in-memory state store.
pub struct Fake {
    inner: Arc<Mutex<Inner>>,
    clock: Arc<ManualClock>,
    flaw: Flaw,
    /// The clock reading at open, for [`Flaw::CallerClockExpiry`].
    frozen: StoreTime,
    gate: Arc<Gate>,
    /// Signalled with `inner` locked after each commit, for [`Flaw::ScanReadsPerRow`].
    committed: Condvar,
    /// The live range at the last forward scan of a whole prefix, for
    /// [`Flaw::ScanSkipsAhead`] and [`Flaw::ScanStaleValues`].
    first_page: Arc<Mutex<BTreeMap<String, Versioned>>>,
}

impl Fake {
    /// An empty store on `clock` with `flaw`.
    #[must_use]
    pub fn with_flaw(clock: Arc<ManualClock>, flaw: Flaw) -> Fake {
        let frozen = clock.now();
        Fake {
            inner: Arc::new(Mutex::new(Inner::reopened(Data::default()))),
            clock,
            flaw,
            frozen,
            gate: Arc::new(Gate::default()),
            committed: Condvar::new(),
            first_page: Arc::default(),
        }
    }

    /// A crash and reopen: what was synced survives, the rest is gone.
    #[must_use]
    pub fn restart(self) -> Fake {
        let durable = lock(&self.inner).durable.clone();
        Fake {
            inner: Arc::new(Mutex::new(Inner::reopened(durable))),
            // A condition variable serves one mutex; the reopened store has a new one.
            committed: Condvar::new(),
            ..self
        }
    }

    /// Takes the revisions `txn` will write without committing it, as a second writer
    /// does in a store with concurrent transactions. The feed holds back every row from
    /// these revisions on until [`Fake::finish`] commits it.
    #[must_use]
    pub fn prepare(&self, txn: Txn) -> Deferred {
        let mut inner = lock(&self.inner);
        let base = inner.live.alloc(txn.change_count());
        inner.pending.insert(base);
        Deferred { txn, base }
    }

    /// Commits a prepared transaction.
    ///
    /// # Errors
    /// The [`Conflict`] of a precondition that no longer holds.
    pub fn finish(&self, deferred: Deferred) -> Result<Commit, Conflict> {
        let now = self.clock_now();
        let result = {
            let mut inner = lock(&self.inner);
            inner.live.reap(now);
            inner.pending.remove(&deferred.base);
            let checked = inner.live.check_all(&deferred.txn, now);
            let result =
                checked.and_then(|()| inner.live.write(&deferred.txn, now, deferred.base, false));
            if result.is_ok() {
                inner.stats.txns += 1;
                self.committed.notify_all();
            }
            result
        };
        if result.is_ok() {
            self.sync();
        }
        result
    }

    /// `scan` with the bound defects of the scan flaws applied.
    fn flawed<'a>(&self, scan: ScanRange<'a>) -> ScanRange<'a> {
        let included = |bound: Bound<&'a str>| match bound {
            Bound::Excluded(key) => Bound::Included(key),
            other => other,
        };
        let forward = scan.direction == Direction::Forward;
        match self.flaw {
            Flaw::ScanIgnoresLower => ScanRange {
                lower: Bound::Unbounded,
                ..scan
            },
            Flaw::ScanResumesAtToken => ScanRange {
                lower: included(scan.lower),
                ..scan
            },
            Flaw::ScanIgnoresUpper if forward => ScanRange {
                upper: Bound::Unbounded,
                ..scan
            },
            Flaw::ScanIncludesExcludedUpper if forward => ScanRange {
                upper: included(scan.upper),
                ..scan
            },
            Flaw::ScanReverseResumesAtToken if !forward => ScanRange {
                upper: included(scan.upper),
                ..scan
            },
            _ => scan,
        }
    }

    /// [`Flaw::ScanReadsPerRow`]: each of `rows` read again by key under its own lock
    /// acquisition, after waiting for a commit since the previous row was read.
    fn reread_each(
        &self,
        rows: Vec<(String, Versioned)>,
        now: StoreTime,
    ) -> Vec<(String, Versioned)> {
        let mut out = Vec::with_capacity(rows.len());
        let mut seen = None;
        for (key, found) in rows {
            let mut inner = lock(&self.inner);
            if let Some(seen) = seen {
                inner = self
                    .committed
                    .wait_timeout_while(inner, PER_ROW_COMMIT_WAIT, |inner| {
                        inner.stats.txns == seen
                    })
                    .unwrap_or_else(PoisonError::into_inner)
                    .0;
            }
            let value = inner.live.live_row(&key, now).map_or(found, Row::versioned);
            seen = Some(inner.stats.txns);
            out.push((key, value));
        }
        out
    }

    fn clock_now(&self) -> StoreTime {
        match self.flaw {
            Flaw::CallerClockExpiry => self.frozen,
            // One tick behind: a key is judged live at the reading that equals its expiry.
            Flaw::InclusiveExpiry => {
                let now = self.clock.now();
                StoreTime::from_duration(now.as_duration().saturating_sub(Duration::from_nanos(1)))
            }
            _ => self.clock.now(),
        }
    }

    /// Makes everything applied so far durable, for one sync's time.
    fn sync(&self) {
        if self.flaw == Flaw::AckBeforeSync {
            return;
        }
        let mut inner = lock(&self.inner);
        let syncs = if self.flaw == Flaw::DoubleSync { 2 } else { 1 };
        for _ in 0..syncs {
            self.clock.advance(FAKE_SYNC_COST);
            inner.stats.syncs += 1;
        }
        let Inner { live, durable, .. } = &mut *inner;
        durable.sync_from(live);
        if self.flaw == Flaw::CounterNotDurable {
            durable.counters.clear();
        }
    }

    fn apply_one(&self, txn: &Txn) -> Result<Commit, Conflict> {
        let now = self.clock_now();
        let racing = self.flaw == Flaw::NonLinearizableCas && races_on(txn, RACE_KEY);
        let mut inner = lock(&self.inner);
        inner.live.reap(now);
        if racing {
            // Check, let go, wait for the other racers, write without checking again.
            let verdict = inner.live.check_all(txn, now);
            drop(inner);
            self.gate.arrive(C1_RACERS);
            inner = lock(&self.inner);
            verdict?;
        } else if self.flaw != Flaw::PartialTxn {
            let verdict = inner.live.check_all(txn, now);
            if verdict.is_err() && self.flaw == Flaw::CounterSurvivesAbort {
                inner.live.bump_counters(txn);
            }
            verdict?;
        }
        let base = inner.live.alloc(txn.change_count());
        let commit = inner
            .live
            .write(txn, now, base, self.flaw == Flaw::PartialTxn)?;
        inner.stats.txns += 1;
        self.committed.notify_all();
        Ok(commit)
    }
}

impl Store for Fake {
    fn apply_batch(&self, batch: Vec<Txn>) -> Result<Vec<Result<Commit, Conflict>>, StoreError> {
        let mut results = Vec::with_capacity(batch.len());
        for txn in &batch {
            let result = self.apply_one(txn);
            if self.flaw == Flaw::Ungrouped && result.is_ok() {
                self.sync();
            }
            results.push(result);
        }
        if self.flaw != Flaw::Ungrouped && results.iter().any(Result::is_ok) {
            self.sync();
        }
        Ok(results)
    }

    fn head(&self) -> Result<Option<Revision>, StoreError> {
        Ok(Some(Revision(lock(&self.inner).live.head)))
    }

    fn claim_decide(
        &self,
        claim: &[String],
        decide: &mut dyn FnMut(&mut dyn TxnRead) -> Option<Txn>,
    ) -> Result<Claim, StoreError> {
        let now = self.clock_now();
        let mut inner = lock(&self.inner);
        inner.live.reap(now);
        if claim
            .iter()
            .any(|key| inner.live.live_row(key, now).is_none())
        {
            return Ok(Claim::Held);
        }
        // Decided and written under the one lock, so no other writer runs between.
        let Some(txn) = decide(&mut Seen {
            data: &inner.live,
            now,
        }) else {
            return Ok(Claim::Declined);
        };
        let commit = match inner.live.commit_checked(&txn, now) {
            Ok(commit) => commit,
            Err(conflict) => return Ok(Claim::Conflict(conflict)),
        };
        inner.stats.txns += 1;
        self.committed.notify_all();
        drop(inner);
        self.sync();
        Ok(Claim::Committed(commit))
    }

    fn get(&self, key: &str) -> Result<Option<Versioned>, StoreError> {
        let now = self.clock_now();
        let inner = lock(&self.inner);
        Ok(inner.live.live_row(key, now).map(Row::versioned))
    }

    fn scan_prefix(&self, prefix: &str) -> Result<Vec<(String, Versioned)>, StoreError> {
        let now = self.clock_now();
        let inner = lock(&self.inner);
        let open = self.flaw == Flaw::PrefixScanOpenPastMax && prefix.ends_with(char::MAX);
        Ok(inner
            .live
            .rows
            .range::<str, _>((Bound::Included(prefix), Bound::Unbounded))
            .take_while(|(key, _)| open || key.starts_with(prefix))
            .filter(|(_, row)| row.alive(now))
            .map(|(key, row)| (key.clone(), row.versioned()))
            .collect())
    }

    fn scan_range(&self, scan: ScanRange<'_>) -> Result<ScanPage, StoreError> {
        let now = self.clock_now();
        let reverse = scan.direction == Direction::Reverse;
        // The forward page of the reverse flaw is the reverse request run forward.
        let walk_reverse = reverse && self.flaw != Flaw::ScanReversesForwardPage;
        let mut scan = self.flawed(scan);
        if self.flaw == Flaw::ScanPastPrefix {
            // Clipped below by the prefix, never above.
            if scan.lower == Bound::Unbounded {
                scan.lower = Bound::Included(scan.prefix);
            }
            scan.prefix = "";
        }
        let Some(span) = Span::of(&scan) else {
            return Ok(ScanPage {
                rows: Vec::new(),
                resume: None,
            });
        };
        let take = if self.flaw == Flaw::ScanIgnoresLimit {
            usize::MAX
        } else {
            scan.limit.get().saturating_add(1)
        };
        let inner = lock(&self.inner);
        let range = inner.live.rows.range::<str, _>(span.bounds());
        let walk: Box<dyn Iterator<Item = (&String, &Row)>> = if walk_reverse {
            Box::new(range.rev())
        } else {
            Box::new(range)
        };
        let mut rows: Vec<(String, Versioned)> = if self.flaw == Flaw::ScanCountsExpired {
            walk.take(take)
                .filter(|(_, row)| row.alive(now))
                .map(|(key, row)| (key.clone(), row.versioned()))
                .collect()
        } else {
            walk.filter(|(_, row)| row.alive(now))
                .take(take)
                .map(|(key, row)| (key.clone(), row.versioned()))
                .collect()
        };
        if reverse && !walk_reverse {
            rows.reverse();
        }
        if self.flaw == Flaw::ScanReadsPerRow && scan.prefix == C8_SNAPSHOT_PREFIX {
            drop(inner);
            return Ok(page_of(self.reread_each(rows, now), scan.limit));
        }
        // The cursor flaws hold a snapshot per forward scan of a whole prefix and serve
        // its resumed pages (an excluded lower bound) from it.
        let whole = scan.direction == Direction::Forward && scan.upper == Bound::Unbounded;
        if whole && matches!(self.flaw, Flaw::ScanSkipsAhead | Flaw::ScanStaleValues) {
            let mut first_page = lock(&self.first_page);
            match (scan.lower, self.flaw) {
                (Bound::Unbounded, _) => {
                    *first_page = inner
                        .live
                        .rows
                        .range::<str, _>(span.bounds())
                        .filter(|(_, row)| row.alive(now))
                        .map(|(key, row)| (key.clone(), row.versioned()))
                        .collect();
                }
                (Bound::Excluded(_), Flaw::ScanSkipsAhead) => {
                    rows.retain(|(key, _)| first_page.contains_key(key));
                }
                (Bound::Excluded(_), _) => {
                    for (key, value) in &mut rows {
                        if let Some(then) = first_page.get(key) {
                            value.clone_from(then);
                        }
                    }
                }
                (Bound::Included(_), _) => {}
            }
        }
        if self.flaw == Flaw::ScanIgnoresLimit {
            return Ok(ScanPage { rows, resume: None });
        }
        let mut page = page_of(rows, scan.limit);
        if self.flaw == Flaw::ScanTokenOnLastPage && page.resume.is_none() {
            page.resume = page
                .rows
                .last()
                .map(|(key, _)| ResumeToken::after(key.clone()));
        }
        Ok(page)
    }

    fn changes(&self, after: Revision, limit: usize) -> Result<Changes, StoreError> {
        let inner = lock(&self.inner);
        // Rows from the first revision that can still commit on are not yet the poller's.
        let horizon = if self.flaw == Flaw::FeedPastPending {
            inner.live.head
        } else {
            inner
                .pending
                .first()
                .map_or(inner.live.head, |first| first - 1)
        };
        if inner.live.trimmed > after.0 && self.flaw != Flaw::TrimKeepsNoFloor {
            return Err(StoreError::StaleCursor {
                after,
                floor: Revision(inner.live.trimmed),
            });
        }
        // The feed is keyed by revision, so the rows after `after` to the horizon are a range.
        let first = after.0.saturating_add(1);
        let rows: Vec<Change> = if first > horizon {
            Vec::new()
        } else {
            inner
                .live
                .feed
                .range(first..=horizon)
                .map(|(_, change)| change.clone())
                .take(limit)
                .collect()
        };
        let cursor = if rows.len() >= limit {
            rows.last().map_or(after, |change| change.revision)
        } else {
            Revision(horizon.max(after.0))
        };
        Ok(Changes { rows, cursor })
    }

    fn trim_feed(&self, before: Revision) -> Result<u64, StoreError> {
        let mut inner = lock(&self.inner);
        let horizon = inner
            .pending
            .first()
            .map_or(inner.live.head, |first| first - 1);
        let bound = before.0.min(horizon);
        let floor = inner.live.trimmed;
        let removed = inner.live.trim(bound);
        if self.flaw == Flaw::TrimPastCursor {
            // The row past the bound goes too, uncounted and with the floor left behind.
            inner.live.unfeed(bound + 1);
        }
        let changed = removed > 0 || inner.live.trimmed != floor;
        drop(inner);
        if changed {
            self.sync();
        }
        Ok(if self.flaw == Flaw::TrimMiscounts {
            removed + 1
        } else {
            removed
        })
    }

    fn reap_expired(&self) -> Result<usize, StoreError> {
        let now = self.clock_now();
        let reaped = lock(&self.inner).live.reap(now);
        if reaped > 0 {
            self.sync();
        }
        Ok(reaped)
    }

    fn commit_stats(&self) -> CommitStats {
        lock(&self.inner).stats
    }

    fn now(&self) -> Result<StoreTime, StoreError> {
        Ok(self.clock.now())
    }
}

/// The suite's factory for the fake, with the flaw to build it with.
#[derive(Clone, Copy, Debug)]
pub struct FakeBackend {
    flaw: Flaw,
}

impl FakeBackend {
    /// A factory for fakes with `flaw`.
    #[must_use]
    pub fn new(flaw: Flaw) -> FakeBackend {
        FakeBackend { flaw }
    }
}

impl Backend for FakeBackend {
    type Store = Fake;

    fn open(&self, clock: Arc<ManualClock>) -> Fake {
        Fake::with_flaw(clock, self.flaw)
    }

    fn restart(&self, store: Fake) -> Fake {
        store.restart()
    }

    fn commit_out_of_order(
        &self,
        store: &Fake,
        first: Txn,
        second: Txn,
        between: &mut dyn FnMut(),
    ) -> Result<(), Conflict> {
        let first = store.prepare(first);
        let second = store.prepare(second);
        store.finish(second)?;
        between();
        store.finish(first)?;
        Ok(())
    }
}
