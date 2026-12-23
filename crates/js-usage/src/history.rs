//! The record of every ended allocation: one state-store row per allocation, read back in
//! time order and kept for the history retention window.
//!
//! Key: `usage/ended/<ended-at>/<id>`, the end in milliseconds since the Unix epoch on the
//! registry's clock, zero-padded to 20 digits so a bytewise scan is in time order, and the
//! [`AllocationId`] (until allocations have job ids, the lease id's decimal text). Value: an
//! [`EndedRow`] in the layout of the `row` module, which starts with a version byte. A field
//! is added at the end of the layout under the same version, and a reader ignores bytes after
//! the fields it knows, so a row written by a later build reads here; a row whose version this
//! build does not read is skipped by [`EndedHistory::range`], not fatal.
//!
//! The row is the first form of the allocation record of the design (section 10.1, "Usage
//! history"): the registry writes one when a lease's booking ends (a stop, or a whole-node
//! prepare that failed), and the lease server writes the same row, under the same key, when
//! it frees a job's allocation. That writer takes the two rows from [`ended_writes`] and puts
//! them in the transaction that frees the allocation, so the free and its record commit
//! together; an allocation already freed is not freed again, so it is recorded once.
//!
//! The writer of a lease's row is an [`AllocationLog`]. The registry hands it a row after its own
//! lock is released, on the thread that ended the lease, so a log never blocks:
//! [`crate::UsageHub`], the log a server runs, adds what it measured of the lease and queues the
//! row, and its tick writes the queue through [`crate::UsageSink::allocation_ended`] where blocking
//! is allowed.
//!
//! **One row per allocation.** Beside each row, `usage/ended-id/<id>` holds the row's key,
//! and both are written in one transaction only if both are absent. An allocation recorded
//! once is not recorded again, whatever end a later write gives it (a lease put back after a
//! restart and stopped a second time ends later than it did the first time). The prune
//! removes the two together.
//!
//! **Reading.** A row is returned only if it decodes and its key is the one its own end and
//! id give; any other row under the prefix is skipped and counted. [`EndedHistory::range`]
//! reads a window of ends; [`EndedHistory::page`] reads one page of a listing that comes
//! back for the next, after a cursor ([`EndedKey`]) and with host and allocation filters.

use std::fmt;
use std::num::NonZeroUsize;
use std::ops::Bound;

use js_state::{Cond, ResumeToken, ScanRange, Store, Txn, Versioned};
use js_types::{CpuSeries, HostId, LeaseId, MemorySeries, Prediction};

use crate::error::UsageError;
use crate::key::ProfileKey;

mod page;
mod row;

pub use page::{EndedKey, EndedPage, EndedQuery};
pub use row::{ENDED_ROW_VERSION, EndedRowError};
pub(crate) use row::{decode, encode};

/// The key prefix of every ended-allocation row.
pub const ENDED_PREFIX: &str = "usage/ended/";

/// The key prefix of the index of the allocations recorded: `usage/ended-id/<id>` holds the
/// key of the allocation's row.
pub const ENDED_ID_PREFIX: &str = "usage/ended-id/";

/// The longest an [`AllocationId`] may be, in bytes.
pub const MAX_ALLOCATION_ID_LEN: usize = 63;

/// Rows per page of a scan.
const PAGE: NonZeroUsize = NonZeroUsize::MIN.saturating_add(255);

/// Why a string is not an [`AllocationId`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
#[error("an allocation id is 1 to {MAX_ALLOCATION_ID_LEN} bytes of [a-z0-9._-]")]
pub struct BadAllocationId;

/// What an ended allocation is named by in its row and its key: 1 to 63 bytes of
/// `[a-z0-9._-]`, the alphabet of a job id, so it is one state-store key component.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct AllocationId(String);

impl AllocationId {
    /// The id named `text`.
    ///
    /// # Errors
    /// [`BadAllocationId`] when `text` is empty, longer than [`MAX_ALLOCATION_ID_LEN`] bytes
    /// or holds a byte outside `[a-z0-9._-]`.
    pub fn parse(text: &str) -> Result<Self, BadAllocationId> {
        let fits = (1..=MAX_ALLOCATION_ID_LEN).contains(&text.len());
        let allowed = |b: u8| matches!(b, b'a'..=b'z' | b'0'..=b'9' | b'.' | b'_' | b'-');
        match fits & text.bytes().all(allowed) {
            true => Ok(Self(text.to_owned())),
            false => Err(BadAllocationId),
        }
    }

    /// The id of the allocation a lease's booking is: the lease id's decimal text
    /// (`<term>-<sequence>`), until allocations have job ids.
    #[must_use]
    pub fn of_lease(lease: &LeaseId) -> Self {
        Self(lease.to_string())
    }

    /// The id as text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for AllocationId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Why an allocation ended, as far as the code that ended it can tell; the row stores the
/// stable [`EndedReason::name`].
#[non_exhaustive]
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum EndedReason {
    /// The allocation was given back, or ended for a cause its writer cannot tell apart.
    Released,
    /// The lease's time to live ran out.
    Expired,
    /// The host was lost (silent past the grace) when the allocation ended.
    Lost,
    /// A whole-node request was cancelled while it waited for a host: nothing was booked.
    CancelledWhileWaiting,
    /// The work never started on the host (a whole-node prepare that failed).
    FailedToStart,
    /// The allocation ended at or after the latest end its wall limit allows.
    StoppedAtWallLimit,
}

/// Every reason, in the order of the enum.
const REASONS: [EndedReason; 6] = [
    EndedReason::Released,
    EndedReason::Expired,
    EndedReason::Lost,
    EndedReason::CancelledWhileWaiting,
    EndedReason::FailedToStart,
    EndedReason::StoppedAtWallLimit,
];

impl EndedReason {
    /// The name the row stores; it never changes once released.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Self::Released => "released",
            Self::Expired => "expired",
            Self::Lost => "lost",
            Self::CancelledWhileWaiting => "cancelled-while-waiting",
            Self::FailedToStart => "failed-to-start",
            Self::StoppedAtWallLimit => "stopped-at-wall-limit",
        }
    }

    /// The reason named `name`, or `None` for a name this build does not know.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        REASONS.into_iter().find(|reason| reason.name() == name)
    }
}

/// How the attempt an allocation booked for ended, as the job's record said when the
/// allocation was freed: the state the attempt ended in and the reason its result gives. The
/// row stores the stable names of both ([`OutcomeState::name`], [`OutcomeReason::name`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct JobOutcome {
    /// The state the attempt ended in.
    pub state: OutcomeState,
    /// The reason the attempt's result gives; `None` for an attempt without a result (one
    /// lost, or that failed to start) and for a reason this build does not know.
    pub reason: Option<OutcomeReason>,
}

/// The state an attempt ended in.
#[non_exhaustive]
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum OutcomeState {
    /// Its process exited 0.
    Succeeded,
    /// It exited nonzero, or was stopped at its wall limit or for memory.
    Failed,
    /// The client cancelled it.
    Cancelled,
    /// Its host was lost: it ended without a result.
    Lost,
    /// It did not get to run.
    FailedToStart,
}

/// Every outcome state, in the order of the enum.
const OUTCOME_STATES: [OutcomeState; 5] = [
    OutcomeState::Succeeded,
    OutcomeState::Failed,
    OutcomeState::Cancelled,
    OutcomeState::Lost,
    OutcomeState::FailedToStart,
];

impl OutcomeState {
    /// The name the row stores; it never changes once released.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Self::Succeeded => "succeeded",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
            Self::Lost => "lost",
            Self::FailedToStart => "failed-to-start",
        }
    }

    /// The state named `name`, or `None` for a name this build does not know.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        OUTCOME_STATES
            .into_iter()
            .find(|state| state.name() == name)
    }
}

/// The reason an attempt's result gives for its end.
#[non_exhaustive]
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum OutcomeReason {
    /// Its process exited by itself.
    Exit,
    /// It was stopped at its wall limit.
    WallLimit,
    /// It was stopped for its own memory.
    Memory,
    /// The client cancelled it.
    Cancelled,
    /// A host path or host port it named failed while it ran.
    InputFailed,
    /// The kernel ended it because its host ran short of memory.
    HostMemory,
}

/// Every outcome reason, in the order of the enum.
const OUTCOME_REASONS: [OutcomeReason; 6] = [
    OutcomeReason::Exit,
    OutcomeReason::WallLimit,
    OutcomeReason::Memory,
    OutcomeReason::Cancelled,
    OutcomeReason::InputFailed,
    OutcomeReason::HostMemory,
];

impl OutcomeReason {
    /// The name the row stores; it never changes once released.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Self::Exit => "exit",
            Self::WallLimit => "wall-limit",
            Self::Memory => "memory",
            Self::Cancelled => "cancelled",
            Self::InputFailed => "input-failed",
            Self::HostMemory => "host-memory",
        }
    }

    /// The reason named `name`, or `None` for a name this build does not know.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        OUTCOME_REASONS
            .into_iter()
            .find(|reason| reason.name() == name)
    }
}

/// What became of the host a whole-node request had set aside for it (its mark), as far as
/// the allocation's writer saw it; the row stores the stable [`DrainOutcome::name`].
#[non_exhaustive]
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum DrainOutcome {
    /// Not a whole-node request: an ordinary lease is placed on arrival and drains nothing.
    None,
    /// A whole-node request that held no mark: it was placed on a host that needed no
    /// drain, or it was cancelled before any host was set aside for it.
    NoMark,
    /// A whole-node request placed on the host its mark set aside: the mark held to the end.
    MarkHeld,
    /// A whole-node request whose mark was dropped: it held a mark at some time while it
    /// waited, or gave a host up, and did not start on the host its mark set aside (it
    /// started elsewhere, or was cancelled).
    MarkDropped,
    /// A whole-node allocation put back after a restart: what its request went through was
    /// not kept.
    Unknown,
}

/// Every drain outcome, in the order of the enum.
const DRAINS: [DrainOutcome; 5] = [
    DrainOutcome::None,
    DrainOutcome::NoMark,
    DrainOutcome::MarkHeld,
    DrainOutcome::MarkDropped,
    DrainOutcome::Unknown,
];

impl DrainOutcome {
    /// The name the row stores; it never changes once released.
    #[must_use]
    pub fn name(self) -> &'static str {
        match self {
            Self::None => "none",
            Self::NoMark => "no-mark",
            Self::MarkHeld => "mark-held",
            Self::MarkDropped => "mark-dropped",
            Self::Unknown => "unknown",
        }
    }

    /// The outcome named `name`, or `None` for a name this build does not know.
    #[must_use]
    pub fn from_name(name: &str) -> Option<Self> {
        DRAINS.into_iter().find(|drain| drain.name() == name)
    }
}

/// What an allocation booked on its host.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Booked {
    /// Whether it booked the whole host, whatever the figures below add up to.
    pub whole_host: bool,
    /// The CPU it booked, in thousandths of a core.
    pub cpu_milli: u64,
    /// The memory it booked, in bytes.
    pub memory_bytes: u64,
}

/// What an allocation was measured to use, over the minutes measured: the highest minute of
/// CPU and of working set, and the CPU averaged over the minutes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Used {
    /// The highest mean CPU of a minute, in thousandths of a core.
    pub cpu_milli: u64,
    /// The highest working set of a minute, in bytes.
    pub memory_bytes: u64,
    /// The mean CPU of the minutes measured, in thousandths of a core (rounded down).
    pub cpu_mean_milli: u64,
}

/// The record of one ended allocation: the fields of the design's usage history (section
/// 10.1). Times are milliseconds on the clock of the code that wrote the row (the registry's
/// for a lease), ends since the Unix epoch.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EndedRow {
    /// The allocation: until allocations have job ids, the lease id's text.
    pub id: AllocationId,
    /// The profile key a run of the allocation named, if one did: the first a run of it was
    /// queued with.
    pub profile: Option<ProfileKey>,
    /// The host it was booked on; `None` for a request cancelled before it had one.
    pub host: Option<HostId>,
    /// What it booked; `None` when it had no host.
    pub booked: Option<Booked>,
    /// How long it waited for its host: for a whole-node request, from when it was first
    /// presented to the start of its lease; zero for an ordinary lease, which is placed on
    /// arrival. `None` when it is not known (an allocation put back after a restart).
    pub queued_ms: Option<u64>,
    /// From its start to its end: zero for a request cancelled before it had a host; `None`
    /// when the start is not known (a lease put back after a restart with no start kept).
    pub run_ms: Option<u64>,
    /// Why it ended.
    pub ended_reason: EndedReason,
    /// What became of the host set aside for a whole-node request.
    pub drain_outcome: DrainOutcome,
    /// How many hosts a whole-node request gave up waiting for (drain give-ups); `None` for
    /// an ordinary lease, and when it is not known.
    pub give_up_outcome: Option<u32>,
    /// The end the estimate feed gave it, if the feed had one.
    pub estimated_end: Option<u64>,
    /// When it ended: the key's time.
    pub actual_end: u64,
    /// `actual_end` less `estimated_end`, positive for an allocation that outlived its
    /// estimate; `None` without an estimate.
    pub error_ms: Option<i64>,
    /// What it was measured to use; `None` when nothing was measured.
    pub used: Option<Used>,
    /// What it used second by second over its run, as its host reported it, when it did and
    /// the series is well formed ([`CpuSeries::is_well_formed`]); `None` otherwise. Stored
    /// after `used` and written only when present, so a row without one is the bytes it was
    /// before the field.
    pub cpu_series: Option<CpuSeries>,
    /// The name of the class the allocation's job was sized as, as the scheduler names it
    /// (for a job, its history key as its client sent it: up to 512 bytes of printable ASCII,
    /// spaces, slashes and colons kept); `None` for an allocation of no job. Unlike
    /// [`Self::profile`] it is any text, so a class that is no profile key is kept too. Stored
    /// after the series and written only when present, so a row without one is the bytes it
    /// was before the field.
    pub class: Option<String>,
    /// The attempt of the job the allocation booked for, when it is not the first
    /// (`docs/design/job-retry-and-completion-callback.md`, section 3.7): `None` for a first
    /// attempt and for an allocation of no job. Stored after the class and written only when
    /// present, so the row of a first attempt is the bytes it was before the field.
    pub attempt: Option<u32>,
    /// The job's non-file memory second by second over its run (what its control group held
    /// that the kernel cannot drop: anonymous, unreclaimable kernel, shared memory and tmpfs
    /// pages, and no page cache or reclaimable slab), as its host reported it, when it did
    /// and the series is well formed ([`MemorySeries::is_well_formed`]); `None` otherwise. Stored after the attempt and
    /// written only when present, so a row without one is the bytes it was before the field.
    pub memory_series: Option<MemorySeries>,
    /// When the attempt started, in milliseconds since the epoch, when it did; `None`
    /// otherwise. Stored after the memory series and written only when present or when the
    /// row has a prediction or an outcome, so a row without any is the bytes it was before the
    /// field.
    pub started_ms: Option<u64>,
    /// What the placer predicted when it placed the allocation (the job's own CPU and memory
    /// and its host's projection over the next 128 seconds), when it recorded one; `None`
    /// otherwise, and when the stored bytes are not a prediction this build reads. Stored
    /// after `started_ms` and written only when present or when the row has an outcome (as a
    /// byte 0 then), so a row without either is the bytes it was before the field.
    pub prediction: Option<Prediction>,
    /// How the attempt the allocation booked for ended, as the job's record said when the
    /// allocation was freed; `None` when its writer could not tell (no job, a job whose row
    /// was gone, an end its record does not say) and for a row from before the field, whose
    /// [`Self::ended_reason`] is then all that says how it ended. Stored after the prediction
    /// and written only when present, so a row without one is the bytes it was before the
    /// field.
    pub end: Option<JobOutcome>,
}

/// The key of the row of allocation `id`, which ended at `ended_at_ms`.
#[must_use]
pub fn ended_key(ended_at_ms: u64, id: &AllocationId) -> String {
    format!("{ENDED_PREFIX}{ended_at_ms:020}/{id}")
}

/// The key of the index entry of allocation `id`.
#[must_use]
pub fn ended_id_key(id: &AllocationId) -> String {
    format!("{ENDED_ID_PREFIX}{id}")
}

/// The two rows that record `row`, as `(key, value)`: its index entry
/// ([`ended_id_key`], whose value is the row's key) and the row itself ([`ended_key`]). They
/// are what [`EndedHistory::put`] writes, for a writer that records the end in the same
/// transaction as the change that ended the allocation.
#[must_use]
pub fn ended_writes(row: &EndedRow) -> [(String, Vec<u8>); 2] {
    let key = ended_key(row.actual_end, &row.id);
    [
        (ended_id_key(&row.id), key.clone().into_bytes()),
        (key, encode(row)),
    ]
}

/// Where the record of each ended allocation goes.
///
/// [`AllocationLog::ended`] is called on the thread that ended the allocation, after the
/// caller's own lock is released, and must neither block nor fail: a log that cannot keep a
/// row counts the loss itself.
pub trait AllocationLog: Send + Sync {
    /// Takes the record of an allocation that ended.
    fn ended(&self, row: EndedRow);
}

/// The log that keeps nothing.
#[derive(Clone, Copy, Debug, Default)]
pub struct NoLog;

impl AllocationLog for NoLog {
    fn ended(&self, _: EndedRow) {}
}

/// The rows [`EndedHistory::range`] read, and how many it skipped.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct EndedRead {
    /// The rows, oldest end first.
    pub rows: Vec<EndedRow>,
    /// Rows in the range this build does not read (a later version, or bytes that do not
    /// decode); they are left in place.
    pub skipped: u64,
}

/// The ended-allocation rows, over a state store.
pub struct EndedHistory<'a> {
    store: &'a dyn Store,
}

impl<'a> EndedHistory<'a> {
    /// The rows kept in `store`.
    #[must_use]
    pub fn new(store: &'a dyn Store) -> Self {
        Self { store }
    }

    /// Writes `row` and its index entry unless the allocation is recorded already (under
    /// any end); whether it wrote. A row written again, a retry after a write whose answer
    /// was lost or a second stop of the same allocation, changes nothing.
    ///
    /// # Errors
    /// [`UsageError::Store`] when the store fails; nothing is written.
    pub fn put(&self, row: &EndedRow) -> Result<bool, UsageError> {
        let txn = ended_writes(row)
            .into_iter()
            .fold(Txn::new(), |txn, (key, value)| {
                txn.put(key, value, Cond::Absent)
            });
        Ok(self.store.txn(txn)?.is_ok())
    }

    /// At most `limit` rows of the allocations that ended from `from_ms` to `to_ms`, both
    /// included, oldest end first (rows of one end in id order). A row this build does not
    /// read, or whose key is not the one its end and id give, is skipped and counted, and
    /// does not count towards `limit`.
    ///
    /// # Errors
    /// [`UsageError::Store`] when the store fails.
    pub fn range(
        &self,
        from_ms: u64,
        to_ms: u64,
        limit: NonZeroUsize,
    ) -> Result<EndedRead, UsageError> {
        let mut read = EndedRead::default();
        // A `from_ms` after `to_ms` gives bounds that cross, which scan nothing.
        let lower = format!("{ENDED_PREFIX}{from_ms:020}/");
        // Every key of an end at `to_ms` sorts before this one, since `/` sorts before `0`,
        // and every key of a later end after it.
        let upper = format!("{ENDED_PREFIX}{to_ms:020}0");
        let mut token: Option<ResumeToken> = None;
        loop {
            let mut scan = ScanRange {
                lower: Bound::Included(&lower),
                upper: Bound::Excluded(&upper),
                ..ScanRange::new(ENDED_PREFIX, PAGE)
            };
            if let Some(token) = &token {
                scan = scan.resume(token);
            }
            let page = self.store.scan_range(scan)?;
            for (key, held) in &page.rows {
                let row = decode(&held.value).ok();
                let row = row.filter(|row| ended_key(row.actual_end, &row.id) == *key);
                match row {
                    Some(row) => read.rows.push(row),
                    None => read.skipped += 1,
                }
            }
            match page.resume {
                Some(next) if read.rows.len() < limit.get() => token = Some(next),
                _ => break,
            }
        }
        read.rows.truncate(limit.get());
        Ok(read)
    }

    /// Deletes every row of an allocation that ended before `now_ms` less `retention_ms`,
    /// with its index entry; a row that ended exactly then is kept. Run it from the daily
    /// prune. How many rows it deleted; a row rewritten between the scan and its delete is
    /// left, with its index entry, for the next prune.
    ///
    /// # Errors
    /// [`UsageError::Store`] when a scan or a delete fails; rows already deleted stay so.
    pub fn prune(&self, now_ms: u64, retention_ms: u64) -> Result<u64, UsageError> {
        let upper = prune_upper(now_ms, retention_ms);
        let mut deleted = 0;
        let mut token: Option<ResumeToken> = None;
        loop {
            let mut scan = ScanRange {
                upper: Bound::Excluded(&upper),
                ..ScanRange::new(ENDED_PREFIX, PAGE)
            };
            if let Some(token) = &token {
                scan = scan.resume(token);
            }
            let page = self.store.scan_range(scan)?;
            deleted += self.delete_rows(page.rows)?;
            match page.resume {
                Some(next) => token = Some(next),
                None => return Ok(deleted),
            }
        }
    }

    /// Deletes the oldest of the rows [`EndedHistory::prune`] deletes: at most `limit` rows of
    /// allocations that ended before `now_ms` less `retention_ms`, oldest end first, each with
    /// its index entry, in one store batch, which a store commits as one transaction. It is
    /// one page of the prune, for a caller that spreads a prune over many calls (a tick) so
    /// that no call holds more than `limit` rows' deletes. Each row is deleted at the version
    /// read, so a row rewritten between the read and the delete is kept for a later call.
    ///
    /// # Errors
    /// [`UsageError::Store`] when the scan or the batch fails; nothing of the page is deleted.
    pub fn prune_page(
        &self,
        now_ms: u64,
        retention_ms: u64,
        limit: NonZeroUsize,
    ) -> Result<Pruned, UsageError> {
        let upper = prune_upper(now_ms, retention_ms);
        let scan = ScanRange {
            upper: Bound::Excluded(&upper),
            ..ScanRange::new(ENDED_PREFIX, limit)
        };
        let page = self.store.scan_range(scan)?;
        let more = page.resume.is_some();
        let deleted = self.delete_rows(page.rows)?;
        Ok(Pruned { deleted, more })
    }

    /// Deletes `rows` of the ended prefix, each with its index entry, in one batch of one
    /// transaction per row, each judged on its own version; how many it deleted.
    fn delete_rows(&self, rows: Vec<(String, Versioned)>) -> Result<u64, UsageError> {
        // The id is the last component of the row's key.
        let delete = |(key, held): (String, Versioned)| {
            let id = key.rsplit('/').next().unwrap_or_default();
            let index = format!("{ENDED_ID_PREFIX}{id}");
            Txn::new()
                .delete(index, Cond::Any)
                .delete(key, Cond::Version(held.version))
        };
        let txns: Vec<Txn> = rows.into_iter().map(delete).collect();
        if txns.is_empty() {
            return Ok(0);
        }
        let done = self.store.apply_batch(txns)?;
        Ok(done.iter().filter(|result| result.is_ok()).count() as u64)
    }
}

/// What one call of [`EndedHistory::prune_page`] did.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Pruned {
    /// The rows it deleted, each with its index entry.
    pub deleted: u64,
    /// Whether its page was full, so rows past the cutoff may be left for the next call.
    pub more: bool,
}

/// The first key past the rows a prune at `now_ms` keeping `retention_ms` deletes: every key
/// of an end before the cutoff sorts before it, and every key of an end at the cutoff or later
/// after it.
fn prune_upper(now_ms: u64, retention_ms: u64) -> String {
    let cutoff = now_ms.saturating_sub(retention_ms);
    format!("{ENDED_PREFIX}{cutoff:020}/")
}

#[cfg(test)]
#[path = "history/attempt_tests.rs"]
mod attempt_tests;
#[cfg(test)]
mod class_tests;
#[cfg(test)]
mod memory_series_tests;
#[cfg(test)]
mod outcome_tests;
#[cfg(test)]
mod prediction_tests;
#[cfg(test)]
mod prune_page_tests;
#[cfg(test)]
mod series_tests;
#[cfg(test)]
pub(crate) mod tests;
