//! The learned job sizes a server keeps in the store (`sizes/`), so that the next server sizes
//! every job from its first pass as the last one did (`docs/design/sizing.md`, "Where the history
//! lives"): one row for each thing its placer learned (`sizes/row/<name>`, each named and encoded
//! by the placer, which this crate does not read), and one head row (`sizes/head`, a
//! [`SizesHead`]) that names the server that writes them and holds the job allocations that were
//! live at its last pass, with what each booked, so that the next server's first pass teaches
//! the jobs freed since, as the last server's next pass would have.
//!
//! Every write ([`JobStore::write_sizes`]) puts the head last, at the version its writer read or
//! last wrote, in the transaction that writes the rows, so the rows and the head always agree,
//! and of two servers only one writes: a server that starts takes the head over at the version
//! it read ([`SizesWrite`] with no row), and the server before it, whose next write then finds
//! another version, writes no more. None of these rows is a job table: a pass does not read
//! them, and a write of them alone leaves [`JobStore::written`] as it was.
//!
//! The rows are additive: a store written before them has none, and a server then teaches its
//! sizes from the ended jobs as before; a build before them leaves them as they are.

use std::collections::BTreeMap;
use std::time::Duration;

use js_state::{Cond, Conflict, ResumeToken, ScanRange, Store, StoreTime, Txn, Version};

use super::{JobStore, MAX_PAGE};
use crate::error::JobStoreError;
use crate::ids::{IdSource, JobId};
use crate::keys;
use crate::record::Booked;

/// The version byte of a stored [`SizesHead`].
const HEAD_VERSION: u8 = 1;

/// The head of the learned sizes a server keeps ([`JobStore::write_sizes`]): the server that
/// writes them, and the job allocations live at its last pass.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SizesHead {
    /// When the writing server started, on the store's clock: a server that started later takes
    /// the rows over, and one that started earlier writes them no more.
    pub writer: StoreTime,
    /// Each job whose allocation was live at the writer's last pass, with what it booked: the
    /// jobs a server that loads these rows follows, so that its first pass teaches each one
    /// freed since.
    pub live: BTreeMap<JobId, Booked>,
}

impl SizesHead {
    /// The stored form: a version byte, the writer's start as nanoseconds (eight bytes,
    /// little-endian), the count of live jobs, and each job's id (its length in one byte and its
    /// bytes) and booking (0 and its CPU, memory, disk and accelerators as four eight-byte
    /// little-endian integers for a share of a host, 1 for the whole host), in id order.
    #[must_use]
    pub fn encode(&self) -> Vec<u8> {
        let nanos = u64::try_from(self.writer.as_duration().as_nanos()).unwrap_or(u64::MAX);
        let mut out = vec![HEAD_VERSION];
        out.extend_from_slice(&nanos.to_le_bytes());
        let count = u64::try_from(self.live.len()).unwrap_or(u64::MAX);
        out.extend_from_slice(&count.to_le_bytes());
        for (job, booked) in &self.live {
            let id = job.as_str().as_bytes();
            out.push(u8::try_from(id.len()).unwrap_or(u8::MAX));
            out.extend_from_slice(id);
            match booked {
                Booked::Shape {
                    cpu_millis,
                    memory_bytes,
                    disk_bytes,
                    accelerators,
                    // The head keeps what teaching reads of a live allocation; open files are
                    // learned from the run's result, not from what it booked.
                    open_files: _,
                } => {
                    out.push(0);
                    for value in [cpu_millis, memory_bytes, disk_bytes, accelerators] {
                        out.extend_from_slice(&value.to_le_bytes());
                    }
                }
                Booked::WholeHost => out.push(1),
            }
        }
        out
    }

    /// The head `bytes` hold; `None` for anything that is not exactly the bytes a head encodes
    /// to (another version, a record cut short or followed by more bytes, an id that is no job
    /// id, a booking of another kind, ids out of order or twice).
    #[must_use]
    pub fn decode(bytes: &[u8]) -> Option<Self> {
        let mut input = Input(bytes.get(1..)?);
        let writer = StoreTime::from_duration(Duration::from_nanos(input.u64()?));
        let count = input.u64()?;
        let mut live = BTreeMap::new();
        for _ in 0..count {
            let len = usize::from(input.take(1)?[0]);
            let id = std::str::from_utf8(input.take(len)?).ok()?;
            let job = JobId::parse(id).ok()?;
            let booked = match input.take(1)?[0] {
                0 => Booked::Shape {
                    cpu_millis: input.u64()?,
                    memory_bytes: input.u64()?,
                    disk_bytes: input.u64()?,
                    accelerators: input.u64()?,
                    open_files: 0,
                },
                _ => Booked::WholeHost,
            };
            live.insert(job, booked);
        }
        let head = Self { writer, live };
        Some(head).filter(|head| head.encode() == bytes)
    }
}

/// The bytes of a stored head not read yet.
struct Input<'a>(&'a [u8]);

impl<'a> Input<'a> {
    /// The next `len` bytes; `None` when fewer remain.
    fn take(&mut self, len: usize) -> Option<&'a [u8]> {
        let (taken, rest) = self.0.split_at_checked(len)?;
        self.0 = rest;
        Some(taken)
    }

    /// The next eight bytes as a little-endian integer.
    fn u64(&mut self) -> Option<u64> {
        let bytes: [u8; 8] = self.take(8)?.try_into().ok()?;
        Some(u64::from_le_bytes(bytes))
    }
}

/// The head row as the store holds it ([`JobStore::sizes_head`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredHead {
    /// The head; `None` for a row this build cannot read (a later build's, or one damaged),
    /// whose rows a server loads none of.
    pub head: Option<SizesHead>,
    /// The version of the row, which a write that takes the head over commits against.
    pub version: Version,
}

/// A page of the rows of the learned sizes ([`JobStore::sizes_rows`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SizesPage {
    /// Each row's name and bytes, in name order.
    pub rows: Vec<(String, Vec<u8>)>,
    /// Where the next page begins; `None` after the last.
    pub resume: Option<ResumeToken>,
}

/// One write of the learned sizes ([`JobStore::write_sizes`]).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SizesWrite {
    /// Each row the write changes, by name: `Some` with the bytes it puts, `None` to delete it.
    pub rows: Vec<(String, Option<Vec<u8>>)>,
    /// The head it puts.
    pub head: SizesHead,
    /// The version of the head the writer read or last wrote; `None` when there was none, so the
    /// write commits only while there still is none.
    pub after: Option<Version>,
}

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// The head of the learned sizes the store holds, with its version; `None` when it holds
    /// none (a store no server of this build wrote to).
    ///
    /// # Errors
    /// [`JobStoreError::Store`] when the read fails.
    pub fn sizes_head(&self) -> Result<Option<StoredHead>, JobStoreError> {
        let row = self.store.get(keys::SIZES_HEAD)?;
        Ok(row.map(|row| StoredHead {
            head: SizesHead::decode(&row.value),
            version: row.version,
        }))
    }

    /// A page of at most [`MAX_PAGE`] rows of the learned sizes, in name order, from the first or
    /// from `resume`.
    ///
    /// # Errors
    /// [`JobStoreError::Store`] when the read fails.
    pub fn sizes_rows(&self, resume: Option<&ResumeToken>) -> Result<SizesPage, JobStoreError> {
        let scan = ScanRange::new(keys::SIZES_ROW, MAX_PAGE);
        let scan = match resume {
            Some(token) => scan.resume(token),
            None => scan,
        };
        let page = self.store.scan_range(scan)?;
        let rows = page
            .rows
            .into_iter()
            .map(|(key, row)| (name_of(&key).to_owned(), row.value))
            .collect();
        Ok(SizesPage {
            rows,
            resume: page.resume,
        })
    }

    /// Writes `write` in one transaction: each row it names put or deleted, then its head, at the
    /// version it names (or while there is none), so nothing is written when another server
    /// wrote the head since its writer read it. Answers the version of the head written, which
    /// the writer's next write commits against, or the conflict of a head that moved.
    ///
    /// # Errors
    /// [`JobStoreError::Store`] when the store fails.
    pub fn write_sizes(
        &self,
        write: &SizesWrite,
    ) -> Result<Result<Version, Conflict>, JobStoreError> {
        let mut txn = Txn::new();
        for (name, row) in &write.rows {
            let key = format!("{}{name}", keys::SIZES_ROW);
            txn = match row {
                Some(bytes) => txn.put(key, bytes.clone(), Cond::Any),
                None => txn.delete(key, Cond::Any),
            };
        }
        let cond = write.after.map_or(Cond::Absent, Cond::Version);
        let txn = txn.put(keys::SIZES_HEAD, write.head.encode(), cond);
        // The head is the transaction's last write, so its version is the commit's revision.
        let commit = self.store.txn(txn)?;
        Ok(commit.map(|commit| Version(commit.revision.0)))
    }
}

/// The name of the row `key`, a key under `sizes/row/`.
fn name_of(key: &str) -> &str {
    key.strip_prefix(keys::SIZES_ROW).unwrap_or(key)
}

#[cfg(test)]
#[path = "sizes_tests.rs"]
mod tests;
