//! [`JobStore`]: the job, allocation, mark, taint and cordon tables over a state [`Store`].

use std::collections::{BTreeMap, BTreeSet};
use std::num::NonZeroUsize;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

use js_state::{Cond, ResumeToken, ScanRange, Store, StoreTime, Txn, TxnRead, Version, Versioned};
use js_types::HostId;

use crate::attempt::AttemptTrail;
use crate::class::JobClass;
use crate::codec::{Carried, DecodeError, decode_allocation, decode_job};
use crate::error::JobStoreError;
use crate::ids::{AllocationId, ClientName, IdSource, JobId, RandomIds};
use crate::keys;
use crate::queue::QueueTrail;
use crate::record::{
    AllocationRecord, AllocationStep, Booked, EndReason, HostBooking, JobRecord, JobSpec, JobState,
    may_move,
};
use crate::result::{JobEnd, Output, Retention};
use crate::wake::Wake;

mod attempts;
mod callbacks;
mod cordons;
mod dispatch;
mod duties;
mod ending;
mod ends;
mod freed;
mod guard;
mod held;
mod host_rows;
mod hosts;
mod index;
mod live;
mod marks;
mod nodes;
mod queue;
mod sizes;
mod status;
mod table_changes;
mod taints;
mod unclean;
mod whole;
mod written;

pub use cordons::{CordonWrite, UncordonWrite};
#[cfg(any(test, feature = "test-support"))]
pub(crate) use ending::SWEEP_PAGES;
pub use ends::EndTold;
pub use freed::FreedPage;
pub use held::{HeldRequeue, RequeuedFor};
pub use hosts::JobRows;

pub use index::Backfill;
pub use live::LiveFilter;
pub use queue::queue_order;
pub use sizes::{SizesHead, SizesPage, SizesWrite, StoredHead};
pub use table_changes::{MOST_TABLE_CHANGES, TableChanges};

pub use whole::{FailedPrepare, Placement};

// The suite pages its orphan rows as the tick does.
#[cfg(any(test, feature = "test-support"))]
pub(crate) use ending::ORPHAN_PAGE;

// The suite asserts the size of a store batch; nothing else outside `written` reads it.
#[cfg(any(test, feature = "test-support"))]
pub(crate) use written::GROUP;
pub use written::{Step, Written};

/// The schema version of the rows this build writes.
pub const SCHEMA_VERSION: u32 = 1;

/// How many ids [`JobStore::insert_queued`] mints for a job without one before it gives up.
pub const MINT_TRIES: usize = 8;

/// The most jobs one [`JobStore::list_jobs`] page holds, whatever limit is asked for.
pub const MAX_PAGE: NonZeroUsize = NonZeroUsize::MIN.saturating_add(999);

/// A job to record: its id if the client gave one, the job, its priority, and the client
/// that submits it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct NewJob {
    /// The client's id, or `None` for the store to mint one.
    pub id: Option<JobId>,
    /// The job.
    pub spec: JobSpec,
    /// Its priority.
    pub priority: i32,
    /// The client that submits it, recorded on a new job ([`JobRecord::client`]); not
    /// compared with a stored job of the same id.
    pub client: Option<ClientName>,
}

/// What [`JobStore::insert_queued`] did.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Inserted {
    /// The job's record: the new one, or the one already stored, as it is now.
    pub record: JobRecord,
    /// Whether this call recorded it.
    pub created: bool,
    /// The step this call's commit made, when it recorded the job ([`Step::after`]).
    pub step: Option<Step>,
}

/// A page of [`JobStore::list_jobs`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct JobPage {
    /// The jobs of the page that pass the filter, in key order.
    pub jobs: Vec<JobRecord>,
    /// The keys of the page's rows a later build wrote, left out (and logged).
    pub skipped: Vec<String>,
    /// Where the next page begins; `None` on the last page.
    pub resume: Option<ResumeToken>,
}

/// The job, allocation and mark tables over a state store. Every operation that writes is one
/// [`Store::txn`]: it commits fully or returns an error having written nothing, and the
/// record it returns is what it committed. Nothing is cached: each operation reads the rows
/// it needs, decides, and commits with the versions it read as preconditions, so a row that
/// changed in between makes the operation [`JobStoreError::Stale`].
///
/// Every write of its job tables is counted, and the store's head and feed are read
/// ([`JobStore::written`]), so a caller that read the tables can tell that they have not changed
/// since, by this server or by another over the same store, without reading them again; a
/// heartbeat's write of its host's node row is not a change of the tables.
///
/// A job store made by [`JobStore::guarded`] is a view of one that shares its store, its ids
/// and its write count, and adds to every transaction it writes a check that a host's node row
/// is still at the version given; a write that finds the row moved is
/// [`JobStoreError::NodeMoved`] and writes nothing.
pub struct JobStore<S, I = RandomIds> {
    store: Arc<S>,
    ids: I,
    schema: u32,
    /// The number of this job store among those this process made ([`Written`]).
    instance: u64,
    /// How many writes of the job tables this job store has sent to the store since it was
    /// made, whatever each answered ([`JobStore::written`]); a write of a host's node row is not
    /// one.
    writes: Arc<AtomicU64>,
    /// The store's head as [`JobStore::written`] last read it, and the head at the last commit
    /// that changed a job table, as far as the feed told: shared with the guarded views.
    heads: Arc<std::sync::Mutex<written::Heads>>,
    /// The hosts whose node row said their last listing was not clean, as of a head of the
    /// store ([`JobStore::unclean_nodes`]): shared with the guarded views.
    unclean: Arc<std::sync::Mutex<unclean::Unclean>>,
    /// The node row every write of this job store is conditional on ([`JobStore::guarded`]);
    /// `None` for a job store that is not a guarded view.
    guard: Option<guard::Guard>,
    /// How long an ended job is kept: applied when a job ends.
    retention: Retention,
    /// How long a freed allocation's row is kept after its free: applied by the tick.
    allocation_retention: Retention,
    /// Where the tick's search for attempt rows whose job's row is gone goes on from: shared
    /// with the guarded views.
    orphans: Arc<std::sync::Mutex<Option<ResumeToken>>>,
    /// Where the tick's retention sweep and its collection of freed allocations go on from in
    /// their index spaces ([`JobStore::tick`]): shared with the guarded views.
    sweeps: Arc<std::sync::Mutex<ending::Sweeps>>,
    /// Whom each end a commit makes is told ([`JobStore::tell_ends`]): shared with the guarded
    /// views.
    ends: Arc<OnceLock<Arc<EndTold>>>,
}

/// The number the next job store this process makes gets ([`Written`]).
static INSTANCES: AtomicU64 = AtomicU64::new(0);

/// `Err(error)` unless `ok`.
fn ensure(ok: bool, error: JobStoreError) -> Result<(), JobStoreError> {
    if ok { Ok(()) } else { Err(error) }
}

/// One row a caller writes beside a free: its key and its value.
pub type Row = (String, Vec<u8>);

/// What gives the rows written beside a free ([`JobStore::free_with`],
/// [`JobStore::end_and_free_with`]), from the allocation as it is freed.
pub type Beside<'a> = dyn Fn(&AllocationRecord) -> Vec<Row> + 'a;

/// `txn` with a put of each of `rows`, whatever its key holds.
fn with_rows(txn: Txn, rows: Vec<Row>) -> Txn {
    rows.into_iter()
        .fold(txn, |txn, (key, value)| txn.put(key, value, Cond::Any))
}

/// The schema version a `meta/jobs/schema` row holds.
fn schema_of(row: Option<Versioned>) -> Result<u32, JobStoreError> {
    let corrupt = |why| JobStoreError::Corrupt {
        key: keys::SCHEMA.to_owned(),
        why,
    };
    let value = row.ok_or(corrupt(DecodeError::Missing { tag: 0 }))?.value;
    let bytes: [u8; 4] = value
        .as_slice()
        .try_into()
        .map_err(|_| corrupt(DecodeError::BadLength { tag: 0 }))?;
    Ok(u32::from_be_bytes(bytes))
}

/// `record`, read from the row `key`, when the key is `own`, the key the record names itself
/// by: a row under another job's key is [`DecodeError::WrongKey`].
fn same_key<T>(key: &str, own: String, record: T) -> Result<T, DecodeError> {
    if key == own {
        Ok(record)
    } else {
        Err(DecodeError::WrongKey)
    }
}

/// The job the row `key` holds.
fn job_at(key: &str, value: &[u8]) -> Result<JobRecord, JobStoreError> {
    decode_job(value)
        .and_then(|job| same_key(key, keys::job(&job.id), job))
        .map_err(|why| JobStoreError::row(key, why))
}

/// What the allocation rows `rows` (key and value) book on `host`, summed: those that are live
/// there.
fn sum_booking(
    host: &HostId,
    rows: impl IntoIterator<Item = (String, Vec<u8>)>,
) -> Result<HostBooking, JobStoreError> {
    booking_of(host, &live_in(host, rows)?)
}

/// The allocations of `rows` (allocation rows, key and value) that are live on `host`: not
/// freed, and booked on `host` and not another host.
fn live_in(
    host: &HostId,
    rows: impl IntoIterator<Item = (String, Vec<u8>)>,
) -> Result<Vec<AllocationRecord>, JobStoreError> {
    let mut live = Vec::new();
    for (key, value) in rows {
        let allocation = allocation_at(&key, &value)?;
        if allocation.host == *host && allocation.step != AllocationStep::Freed {
            live.push(allocation);
        }
    }
    Ok(live)
}

/// What `live`, the live allocations of `host`, book, summed.
fn booking_of(host: &HostId, live: &[AllocationRecord]) -> Result<HostBooking, JobStoreError> {
    let mut total = HostBooking::default();
    for allocation in live {
        total = total
            .plus(&allocation.booked)
            .ok_or(JobStoreError::BookingOverflow { host: host.clone() })?;
    }
    Ok(total)
}

/// What the live allocations on `host` book, summed, as the reads of `read` show them: the
/// rows of the host's on-host entries and the allocation rows this build cannot read, which a
/// booking cannot be counted without.
fn booked_in(read: &mut dyn TxnRead, host: &HostId) -> Result<HostBooking, JobStoreError> {
    sum_booking(host, live_rows_in(read, host)?)
}

/// The allocation rows (key and value) `read` shows live on `host`: the rows of the host's
/// on-host entries and the allocation rows this build cannot read.
fn live_rows_in(
    read: &mut dyn TxnRead,
    host: &HostId,
) -> Result<Vec<(String, Vec<u8>)>, JobStoreError> {
    let mut entries = read.scan_prefix(&keys::on_host_prefix(host))?;
    entries.extend(read.scan_prefix(keys::UNREAD_ALLOCATION)?);
    let rows: BTreeSet<String> = entries
        .iter()
        .filter_map(|(entry, _)| keys::indexed_row(entry))
        .collect();
    let mut found = Vec::with_capacity(rows.len());
    for key in rows {
        if let Some(row) = read.get(&key)? {
            found.push((key, row.value));
        }
    }
    Ok(found)
}

/// The allocation the row `key` holds.
fn allocation_at(key: &str, value: &[u8]) -> Result<AllocationRecord, JobStoreError> {
    decode_allocation(value)
        .and_then(|allocation| same_key(key, keys::allocation(&allocation.job), allocation))
        .map_err(|why| JobStoreError::row(key, why))
}

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// The job store over `store`, minting ids from `ids`. The schema row is read; when there
    /// is none, this build's version is written with `Cond::Absent`, and when another store
    /// wrote one first, that one is read. A version above this build's is accepted, since rows
    /// change only by adding fields. Then, when the store's `meta/jobs/indexes` row does not
    /// name this build's index layout (no build of that layout has opened the store, or a build
    /// of another one opened it last), the index backfill runs ([`JobStore::backfill_indexes`])
    /// and the row is written with this build's layout after it: the first open of a build
    /// reads every row of the tables and makes the indexes agree with them, whatever another
    /// server writes meanwhile, and an open after it runs only the backfill of the live spaces
    /// (`JobStore::backfill_live`), which reads the entries and rows of live jobs and
    /// allocations and no others: every write of a job store of the same layout keeps the
    /// indexes it reads, and the live spaces are what an earlier layout's build, run in
    /// between, may leave short. An error of the schema step
    /// means nothing was written; one of the backfill may follow committed rows of it, and
    /// leaves the layout row unwritten, so the next open runs it again.
    ///
    /// # Errors
    /// [`JobStoreError::Store`] when the store fails; [`JobStoreError::Corrupt`] when the
    /// schema row is not four bytes; as [`JobStore::backfill_indexes`].
    pub fn new(store: Arc<S>, ids: I) -> Result<JobStore<S, I>, JobStoreError> {
        let schema = match store.get(keys::SCHEMA)? {
            Some(row) => schema_of(Some(row))?,
            None => {
                let mark = Txn::new().put(
                    keys::SCHEMA,
                    SCHEMA_VERSION.to_be_bytes().to_vec(),
                    Cond::Absent,
                );
                match store.txn(mark)? {
                    Ok(_) => SCHEMA_VERSION,
                    // Another store wrote the row between the read and the commit.
                    Err(_) => schema_of(store.get(keys::SCHEMA)?)?,
                }
            }
        };
        let jobs = JobStore {
            store,
            ids,
            schema,
            instance: INSTANCES.fetch_add(1, Ordering::Relaxed),
            writes: Arc::new(AtomicU64::new(0)),
            heads: Arc::default(),
            unclean: Arc::default(),
            guard: None,
            retention: Retention::DEFAULT,
            allocation_retention: Retention::ALLOCATION_DEFAULT,
            orphans: Arc::default(),
            sweeps: Arc::default(),
            ends: Arc::default(),
        };
        jobs.backfill_at_open()?;
        Ok(jobs)
    }

    /// The open's index backfill ([`JobStore::new`]): the full one unless the store's
    /// `meta/jobs/indexes` row names this build's index layout, and that row written with it
    /// after a backfill that finished; the one of the live spaces when it does.
    fn backfill_at_open(&self) -> Result<(), JobStoreError> {
        let layout = keys::index_layout();
        let marked = self.store.get(keys::INDEXED)?;
        if marked.is_some_and(|row| row.value == layout.as_bytes()) {
            self.backfill_live()?;
            return Ok(());
        }
        self.backfill_indexes()?;
        let mark = Txn::new().put(keys::INDEXED, layout.into_bytes(), Cond::Any);
        // An unconditional put has no precondition to lose.
        let _ = self.write(mark)?;
        Ok(())
    }

    /// The store's clock now ([`Store::now`]): the time every deadline, expiry and due time
    /// of the job tables is stamped and judged by, shared by every server over the store. A
    /// caller that compares a time read from the tables with a time of its own takes it here,
    /// once per pass or request, and decides nothing when it fails.
    ///
    /// # Errors
    /// [`JobStoreError::Store`] when the store cannot read its clock (an unreachable
    /// database): no reading is made up in its place.
    pub fn now(&self) -> Result<StoreTime, JobStoreError> {
        Ok(self.store.now()?)
    }

    /// The same job store keeping each job that ends from now on for `retention` after its
    /// end, in place of [`Retention::DEFAULT`]. The window is applied when a job ends: a job
    /// that ended before keeps the retention end it was given.
    #[must_use]
    pub fn with_retention(self, retention: Retention) -> JobStore<S, I> {
        JobStore { retention, ..self }
    }

    /// How long a job that ends from now on is kept after its end.
    #[must_use]
    pub fn retention(&self) -> Retention {
        self.retention
    }

    /// The same job store keeping each freed allocation's row for `retention` after its free,
    /// in place of [`Retention::ALLOCATION_DEFAULT`]; [`JobStore::tick`] deletes a freed row once that
    /// window has passed by the store's clock. Unlike a job's retention end, nothing is
    /// stored: the window applies to every freed row, however long ago it was freed.
    #[must_use]
    pub fn with_allocation_retention(self, retention: Retention) -> JobStore<S, I> {
        JobStore {
            allocation_retention: retention,
            ..self
        }
    }

    /// How long a freed allocation's row is kept after its free.
    #[must_use]
    pub fn allocation_retention(&self) -> Retention {
        self.allocation_retention
    }

    /// The schema version the store holds, which a later build may have raised.
    #[must_use]
    pub fn stored_schema(&self) -> u32 {
        self.schema
    }

    /// Records a job as queued (design section 5.3, steps 2 and 4).
    ///
    /// With an id: when a job with that id exists, the same job (every field of the spec;
    /// the priority and the client are not compared) is answered from the stored record, in
    /// whatever state it is now and with the client that recorded it, with `created: false`;
    /// a different one is [`JobStoreError::JobIdConflict`]. The files of an ended job are
    /// digests ([`crate::JobFiles`]), so for one the submitted files are compared by the
    /// SHA-256 of each, with the same names.
    /// Without an id: an id is minted, and minted again if taken, at most [`MINT_TRIES`]
    /// times.
    ///
    /// The job's `submitted_at` is the store's clock as the transaction that records it reads
    /// it ([`Store::txn_stamped`]): no clock is read before.
    ///
    /// A job that asks for a callback ([`JobSpec::callback`]) gives its key
    /// ([`crate::CallbackKey::Key`]): the commit that records the job writes the job row with
    /// the key's digest in its place and the armed row `callback/<id>` with the key and a
    /// `webhook-id` minted from the store's id source (`crate::keys::CALLBACK`). The record
    /// answered, and every read after, holds the digest; a resubmit compares the callback by
    /// it, so it may name the key in either form.
    ///
    /// # Errors
    /// [`JobStoreError::JobIdConflict`], [`JobStoreError::IdSpaceExhausted`],
    /// [`JobStoreError::CallbackKeyMissing`] when a job this call would record names its
    /// callback's key by its digest, [`JobStoreError::UnknownRow`] when the id's row is one a
    /// later build wrote, [`JobStoreError::Store`] or [`JobStoreError::Mint`].
    pub fn insert_queued(&self, job: NewJob) -> Result<Inserted, JobStoreError> {
        let stored = match &job.id {
            Some(id) => self.get_job(id)?,
            None => None,
        };
        self.insert_queued_after_get(job, stored)
    }

    /// [`JobStore::insert_queued`] for a caller that has just read the job's id: `stored` is
    /// what [`JobStore::get_job`] answered for `job.id`, so the id is not read again. A stored
    /// job is the answer as `insert_queued` gives it, from that record; with none, the job is
    /// recorded, and a job another writer recorded under the id since the caller's read is
    /// read and answered as `insert_queued` answers it. A job without an id is minted one, and
    /// `stored` is not looked at.
    ///
    /// # Errors
    /// As [`JobStore::insert_queued`].
    pub fn insert_queued_after_get(
        &self,
        job: NewJob,
        stored: Option<JobRecord>,
    ) -> Result<Inserted, JobStoreError> {
        self.insert_queued_classed(job, JobClass::Default, stored)
    }

    /// [`JobStore::insert_queued_after_get`] for a job of `class`, the class its submitter's
    /// client is of ([`JobClass`]): a job this call records is of that class, kept in its row
    /// ([`JobRecord::class`]); a stored job answered is as it was recorded, whatever the class.
    /// Like the priority, the class is not part of the job a same-id resubmit is compared on.
    ///
    /// # Errors
    /// As [`JobStore::insert_queued`].
    pub fn insert_queued_classed(
        &self,
        job: NewJob,
        class: JobClass,
        stored: Option<JobRecord>,
    ) -> Result<Inserted, JobStoreError> {
        let NewJob {
            id,
            spec,
            priority,
            client,
        } = job;
        match id {
            Some(id) => self.insert_with_id(id, spec, (priority, class), client, stored),
            None => self.insert_minted(&spec, (priority, class), client.as_ref()),
        }
    }

    /// The stored job `id` when it is the same job as `spec`, `None` when there is none.
    fn same_job(&self, id: &JobId, spec: &JobSpec) -> Result<Option<Inserted>, JobStoreError> {
        self.get_job(id)?
            .map(|record| held(record, id, spec))
            .transpose()
    }

    fn insert_with_id(
        &self,
        id: JobId,
        spec: JobSpec,
        rank: (i32, JobClass),
        client: Option<ClientName>,
        stored: Option<JobRecord>,
    ) -> Result<Inserted, JobStoreError> {
        if let Some(record) = stored {
            return held(record, &id, &spec);
        }
        let (record, written) = self.write_stamped(&mut |now| {
            let record = queued_record(id.clone(), spec.clone(), rank, client.clone(), now);
            self.recorded(record)
        })?;
        match written {
            Ok((_, step)) => Ok(Inserted {
                record,
                created: true,
                step: Some(step),
            }),
            // Another writer recorded the id between the read and the commit.
            Err(_) => self
                .same_job(&record.id, &record.spec)?
                .ok_or(JobStoreError::Stale {
                    id: record.id.clone(),
                }),
        }
    }

    fn insert_minted(
        &self,
        spec: &JobSpec,
        rank: (i32, JobClass),
        client: Option<&ClientName>,
    ) -> Result<Inserted, JobStoreError> {
        for _ in 0..MINT_TRIES {
            let id = JobId::minted(self.ids.mint()?);
            let (record, written) = self.write_stamped(&mut |now| {
                let record = queued_record(id.clone(), spec.clone(), rank, client.cloned(), now);
                self.recorded(record)
            })?;
            if let Ok((_, step)) = written {
                return Ok(Inserted {
                    record,
                    created: true,
                    step: Some(step),
                });
            }
        }
        Err(JobStoreError::IdSpaceExhausted { tries: MINT_TRIES })
    }

    /// Places a queued job (design section 5.3, step 5): in one transaction the job becomes placed
    /// on `host`, and its allocation is written as booked with a newly minted allocation id,
    /// holding the host ports the job declares (sorted, each once). The job must still be queued at
    /// the version read, and its allocation row must still be absent, or freed (a requeued job's
    /// earlier allocation, which the new one overwrites), at the version read. The new allocation
    /// id differs from the freed row's: a source that repeats it is drawn again, at most
    /// [`MINT_TRIES`] times. The job's mark, if it has one, is left as it is:
    /// [`JobStore::place_with`] places a job and drops its mark in the same transaction. For a
    /// job that runs on the host itself ([`crate::Isolation::Host`]) the same transaction also
    /// puts `taint/<host>`, which must be absent, so a host a host job already tainted makes
    /// the placement stale. The transaction also checks `cordon/<host>` absent, so a host a
    /// cordon is in force on makes the placement stale.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`]; [`JobStoreError::UnexpectedState`] when the job is not
    /// queued; [`JobStoreError::AllocationHeld`] when its allocation is not freed;
    /// [`JobStoreError::IdSpaceExhausted`] when every allocation id drawn was the freed row's;
    /// [`JobStoreError::Stale`] when either row changed before the commit; as for any read and
    /// write.
    pub fn place(
        &self,
        id: &JobId,
        host: HostId,
        booked: Booked,
    ) -> Result<(JobRecord, AllocationRecord), JobStoreError> {
        let (txn, placed, allocation) =
            self.placement_txn(id, host, booked, Placement::default())?;
        self.commit(id, txn)?;
        Ok((placed, allocation))
    }

    /// Moves a job from `expected` to `next` where `next` has not ended: placed to starting, which
    /// for a whole-host job queues its start for its host in the same transaction, and starting to
    /// running, which sets `started_at`. A job ends only through [`JobStore::end_job`], which
    /// writes its result and retention end with the end.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`]; [`JobStoreError::UnexpectedState`] when the job is not in
    /// `expected`; [`JobStoreError::IllegalTransition`] for a move the design does not name
    /// (out of an end, or to queued or placed, which only [`JobStore::requeue_failed_prepare`],
    /// [`JobStore::requeue_held`] and [`JobStore::place`] do) and for a move to an end, which only
    /// [`JobStore::end_job`] makes; [`JobStoreError::Stale`]; as for any read and write.
    pub fn transition(
        &self,
        id: &JobId,
        expected: JobState,
        next: JobState,
    ) -> Result<JobRecord, JobStoreError> {
        let (txn, moved) = self.transition_txn(id, expected, next)?;
        self.commit(id, txn)?;
        Ok(moved)
    }

    /// The transaction of [`JobStore::transition`] and the job as it writes it, not committed.
    pub(super) fn transition_txn(
        &self,
        id: &JobId,
        expected: JobState,
        next: JobState,
    ) -> Result<(Txn, JobRecord), JobStoreError> {
        let (job, job_version) = self.job_row(id)?;
        ensure(
            job.state == expected,
            JobStoreError::UnexpectedState {
                id: id.clone(),
                expected,
                found: job.state,
            },
        )?;
        ensure(
            may_move(job.state, next) & !next.is_ended(),
            JobStoreError::IllegalTransition {
                id: id.clone(),
                from: job.state,
                to: next,
            },
        )?;
        let now = self.store.now()?;
        let moved = JobRecord {
            state: next,
            started_at: (next == JobState::Running)
                .then_some(now)
                .or(job.started_at),
            ..job.clone()
        };
        let txn = index::put_job(Txn::new(), Some(&job), &moved, Cond::Version(job_version))?;
        Ok((self.start_on_move(txn, &job, next, now)?, moved))
    }

    /// The requeue after a failed prepare (design section 5.4): a placed whole-host job goes
    /// back to queued, with no host, and its allocation is freed with
    /// [`EndReason::FailedPrepare`] in the same transaction (no container was made, so there
    /// is nothing for the host to confirm). Its next placement gets a new allocation id. The
    /// job's failed-prepare count and bars are kept as they are, and its mark is not touched:
    /// [`JobStore::fail_prepare_with`] is the requeue that counts the failure, bars the host and
    /// drops the mark, and can end the job instead.
    ///
    /// # Errors
    /// [`JobStoreError::UnexpectedState`] when the job is not placed;
    /// [`JobStoreError::IllegalTransition`] when it does not need the whole host or a cancel was
    /// asked for (it is then cancelled, not requeued); [`JobStoreError::NoAllocation`];
    /// [`JobStoreError::AllocationNotBooked`] when the allocation is already releasing or freed
    /// (its first end stands); [`JobStoreError::Stale`]; as for any read and write.
    pub fn requeue_failed_prepare(
        &self,
        id: &JobId,
    ) -> Result<(JobRecord, AllocationRecord), JobStoreError> {
        let ((job, job_version), (allocation, allocation_version)) = self.prepare_rows(id)?;
        let now = self.store.now()?;
        let queued = JobRecord {
            state: JobState::Queued,
            host: None,
            placed_at: None,
            ..job.clone()
        };
        let freed = AllocationRecord {
            step: AllocationStep::Freed,
            freed_at: Some(now),
            end_reason: Some(EndReason::FailedPrepare),
            ..allocation.clone()
        };
        let txn = index::put_job(Txn::new(), Some(&job), &queued, Cond::Version(job_version))?;
        let txn = index::put_allocation(
            txn,
            Some(&allocation),
            &freed,
            Cond::Version(allocation_version),
        )?;
        self.commit(id, txn)?;
        Ok((queued, freed))
    }

    /// The client's cancel (design section 5.3): a queued job is cancelled at once (it has no
    /// allocation to release), ended as [`JobStore::end_job`] ends it, with a result of reason
    /// cancelled and no exit code or output, and its retention end, and its mark, if it has one,
    /// deleted in the same transaction (at the version read, or its absence a precondition when
    /// there is none, so a mark written in between makes the cancel stale); a placed, starting or
    /// running job gets the cancel intent, with a stop for its host queued if its start may have
    /// reached it (else its start deleted), and ends when the host reports it stopped; an ended
    /// job, or one whose cancel was already asked for, is returned as it is, unwritten. A cancel
    /// that wrote wakes the queue of every server ([`Wake::Queue`]) once it committed.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`]; [`JobStoreError::Stale`]; as for any read and write.
    pub fn request_cancel(&self, id: &JobId) -> Result<JobRecord, JobStoreError> {
        let (job, job_version) = self.job_row(id)?;
        if job.state.is_ended() | job.cancel_requested {
            return Ok(job);
        }
        let now = self.store.now()?;
        let asked = JobRecord {
            cancel_requested: true,
            cancel_requested_at: Some(now),
            ..job.clone()
        };
        let queued = asked.state == JobState::Queued;
        let (txn, next) = if queued {
            let cancelled = JobEnd::Cancelled {
                exit_code: None,
                output: Output::default(),
            };
            let (txn, next) = self.end_txn(asked, job_version, cancelled, now)?;
            (self.without_mark(txn, id)?, next)
        } else {
            let txn = index::put_job(Txn::new(), Some(&job), &asked, Cond::Version(job_version))?;
            (self.stop_on_cancel(txn, &job, now)?, asked)
        };
        self.commit(id, txn)?;
        self.told_end(queued, &next);
        self.tell(true, &BTreeSet::from([Wake::Queue]));
        Ok(next)
    }

    /// Moves the allocation of a job that ended, or whose cancel was asked for, from booked to
    /// releasing (design section 6.2). An allocation already releasing or freed is returned
    /// as it is, unwritten.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`], [`JobStoreError::NoAllocation`];
    /// [`JobStoreError::NotReleasable`] when the job has neither ended nor been asked to
    /// cancel; [`JobStoreError::Stale`]; as for any read and write.
    pub fn mark_releasing(&self, id: &JobId) -> Result<AllocationRecord, JobStoreError> {
        let (job, _) = self.job_row(id)?;
        let (allocation, version) = self.allocation_row(id)?;
        ensure(
            job.state.is_ended() | job.cancel_requested,
            JobStoreError::NotReleasable { id: id.clone() },
        )?;
        if allocation.step != AllocationStep::Booked {
            return Ok(allocation);
        }
        let releasing = AllocationRecord {
            step: AllocationStep::Releasing,
            ..allocation.clone()
        };
        let txn = index::put_allocation(
            Txn::new(),
            Some(&allocation),
            &releasing,
            Cond::Version(version),
        )?;
        self.commit(id, txn)?;
        Ok(releasing)
    }

    /// Frees a job's allocation (design section 6.2): booked or releasing becomes freed, with
    /// the time and `reason`. The row books nothing and is kept until [`JobStore::tick`]
    /// deletes it, the store's allocation retention after the free. An allocation already freed
    /// is returned as it is, unwritten: the first reason stands.
    ///
    /// # Errors
    /// [`JobStoreError::NoAllocation`]; [`JobStoreError::Stale`]; as for any read and write.
    pub fn free(&self, id: &JobId, reason: EndReason) -> Result<AllocationRecord, JobStoreError> {
        self.free_with(id, reason, &|_| Vec::new())
    }

    /// [`JobStore::free`], with the rows `beside` gives for the freed allocation written in
    /// the same transaction, each as `(key, value)` whatever the key holds: the free and those
    /// rows commit together or not at all. An allocation already freed is returned as it is,
    /// and `beside` is not called: nothing is written.
    ///
    /// # Errors
    /// As [`JobStore::free`].
    pub fn free_with(
        &self,
        id: &JobId,
        reason: EndReason,
        beside: &Beside<'_>,
    ) -> Result<AllocationRecord, JobStoreError> {
        let (allocation, version) = self.allocation_row(id)?;
        if allocation.step == AllocationStep::Freed {
            return Ok(allocation);
        }
        let freed = AllocationRecord {
            step: AllocationStep::Freed,
            freed_at: Some(self.store.now()?),
            end_reason: Some(reason),
            ..allocation.clone()
        };
        let txn = index::put_allocation(
            Txn::new(),
            Some(&allocation),
            &freed,
            Cond::Version(version),
        )?;
        self.commit(id, with_rows(txn, beside(&freed)))?;
        Ok(freed)
    }

    /// The job `id`, if there is one.
    ///
    /// # Errors
    /// [`JobStoreError::UnknownRow`] when a later build wrote its row,
    /// [`JobStoreError::Corrupt`] when it does not parse, [`JobStoreError::Store`].
    pub fn get_job(&self, id: &JobId) -> Result<Option<JobRecord>, JobStoreError> {
        Ok(self.read_job(id)?.map(|(record, _)| record))
    }

    /// The allocation of the job `id`, if it has one (freed ones included).
    ///
    /// # Errors
    /// As [`JobStore::get_job`].
    pub fn get_allocation(&self, id: &JobId) -> Result<Option<AllocationRecord>, JobStoreError> {
        Ok(self.read_allocation(id)?.map(|(record, _)| record))
    }

    /// A page of jobs in id order, at most `limit` rows of the table (and at most
    /// [`MAX_PAGE`]), from the start or from `resume`, keeping those in `state` when one is
    /// given. Filtering happens within the page, so a page can hold fewer jobs than the limit,
    /// or none, and still have a next page. A row a later build wrote is left out, logged and
    /// named in [`JobPage::skipped`].
    ///
    /// # Errors
    /// [`JobStoreError::Corrupt`] when a row does not parse; [`JobStoreError::Store`].
    pub fn list_jobs(
        &self,
        state: Option<JobState>,
        resume: Option<&ResumeToken>,
        limit: NonZeroUsize,
    ) -> Result<JobPage, JobStoreError> {
        let scan = ScanRange::new(keys::JOB, limit.min(MAX_PAGE));
        let scan = match resume {
            Some(token) => scan.resume(token),
            None => scan,
        };
        let page = self.store.scan_range(scan)?;
        let mut jobs = Vec::new();
        let mut skipped = Vec::new();
        for (key, row) in page.rows {
            match decode_job(&row.value).and_then(|job| same_key(&key, keys::job(&job.id), job)) {
                Ok(job) => {
                    if state.is_none_or(|state| state == job.state) {
                        jobs.push(job);
                    }
                }
                Err(DecodeError::Newer) => {
                    tracing::warn!(%key, "a job row a later build wrote is left out of the list");
                    skipped.push(key);
                }
                Err(why) => return Err(JobStoreError::Corrupt { key, why }),
            }
        }
        Ok(JobPage {
            jobs,
            skipped,
            resume: page.resume,
        })
    }

    /// What the live (booked and releasing) allocations on `host` book, summed. It reads
    /// the rows of the host's on-host entries and the allocation rows this build cannot read.
    ///
    /// # Errors
    /// [`JobStoreError::UnknownRow`] or [`JobStoreError::Corrupt`] when an allocation row
    /// cannot be read (a booking that cannot be counted is not taken as none);
    /// [`JobStoreError::BookingOverflow`]; [`JobStoreError::Store`].
    pub fn booked_on(&self, host: &HostId) -> Result<HostBooking, JobStoreError> {
        let on_host = keys::on_host_prefix(host);
        let spans = [
            index::Span::all(&on_host),
            index::Span::all(keys::UNREAD_ALLOCATION),
        ];
        let rows = self.indexed_rows(&spans)?;
        sum_booking(host, rows.into_iter().map(|(key, row)| (key, row.value)))
    }

    // ---- rows --------------------------------------------------------------------------

    fn read_job(&self, id: &JobId) -> Result<Option<(JobRecord, Version)>, JobStoreError> {
        let key = keys::job(id);
        self.store
            .get(&key)?
            .map(|row| Ok((job_at(&key, &row.value)?, row.version)))
            .transpose()
    }

    fn job_row(&self, id: &JobId) -> Result<(JobRecord, Version), JobStoreError> {
        self.read_job(id)?
            .ok_or(JobStoreError::NotFound { id: id.clone() })
    }

    fn read_allocation(
        &self,
        id: &JobId,
    ) -> Result<Option<(AllocationRecord, Version)>, JobStoreError> {
        let key = keys::allocation(id);
        self.store
            .get(&key)?
            .map(|row| Ok((allocation_at(&key, &row.value)?, row.version)))
            .transpose()
    }

    /// An allocation id for a placement, other than `earlier`, the id of the freed allocation
    /// the placement replaces.
    fn fresh_allocation_id(
        &self,
        earlier: Option<AllocationId>,
    ) -> Result<AllocationId, JobStoreError> {
        for _ in 0..MINT_TRIES {
            let drawn = AllocationId::from_bits(self.ids.mint()?);
            if Some(drawn) != earlier {
                return Ok(drawn);
            }
        }
        Err(JobStoreError::IdSpaceExhausted { tries: MINT_TRIES })
    }

    fn allocation_row(&self, id: &JobId) -> Result<(AllocationRecord, Version), JobStoreError> {
        self.read_allocation(id)?
            .ok_or(JobStoreError::NoAllocation { id: id.clone() })
    }
}

/// The record of the job `id` as it is queued, submitted at `submitted_at`.
fn queued_record(
    id: JobId,
    spec: JobSpec,
    (priority, class): (i32, JobClass),
    client: Option<ClientName>,
    submitted_at: StoreTime,
) -> JobRecord {
    JobRecord {
        id,
        spec,
        priority,
        state: JobState::Queued,
        submitted_at,
        placed_at: None,
        started_at: None,
        ended_at: None,
        host: None,
        cancel_requested: false,
        cancel_requested_at: None,
        result: None,
        retention_ends: None,
        deadline_floor: None,
        client,
        failed_prepares: 0,
        prepare_bars: BTreeMap::new(),
        held_refusals: Vec::new(),
        capacity_refusals: Vec::new(),
        input_refusals: Vec::new(),
        queue: QueueTrail::default(),
        attempt: AttemptTrail::default(),
        carried: Carried::default(),
        start_failure_detail: None,
        lost_cause: None,
        retry_memory_bytes: None,
        class,
    }
}

/// The answer to a submit of `spec` under `id` that the stored job `record` holds: the record,
/// recording nothing, when it is the same job, else [`JobStoreError::JobIdConflict`].
fn held(record: JobRecord, id: &JobId, spec: &JobSpec) -> Result<Inserted, JobStoreError> {
    ensure(
        record.spec.same_job_as(spec),
        JobStoreError::JobIdConflict { id: id.clone() },
    )?;
    Ok(Inserted {
        record,
        created: false,
        step: None,
    })
}

#[cfg(all(test, feature = "postgres"))]
#[path = "store/postgres_submit_tests.rs"]
mod postgres_submit_tests;

#[cfg(test)]
mod tests;

#[cfg(test)]
mod wake_tests;
