//! Ending a job with its result and retention end, deleting the jobs past their retention
//! end, deleting the freed allocations past their own window, and raising retention ends,
//! deadline floors and mark deadlines at boot (design sections 3.2, 6.1 and 6.7), with the rows of
//! the attempts of a job deleted before the job's own and those whose job's row is gone found
//! and deleted a page a tick (`docs/design/job-retry-and-completion-callback.md`, section 3.7).
//! Apart from the release of a
//! booked allocation in the transaction that ends its job, the only allocation rows written
//! here are the freed ones [`JobStore::tick`] deletes: a freed row is kept for the store's
//! allocation retention after its free ([`JobStore::with_allocation_retention`]) and then
//! deleted, at most [`SWEEP_PAGES`] batches of [`SWEEP_BATCH`] rows a tick, as the jobs past
//! their retention end are. The usage history of an allocation is the `usage/ended` row its
//! free's writer puts beside the free, which no retention here touches (the server's job pass
//! prunes it to its own window); a booked or releasing row is never deleted.

use std::collections::BTreeMap;
use std::num::NonZeroUsize;
use std::sync::PoisonError;
use std::time::Duration;

use js_state::{Cond, ResumeToken, ScanRange, Store, StoreTime, Txn, Version, Versioned};

use super::index::{Span, delete_allocation, delete_job, put_allocation, put_job};
use super::marks::{mark_at, marked_at_boot};
use super::{JobStore, allocation_at, ensure, job_at, same_key};
use crate::codec::{DecodeError, decode_job, encode_mark};
use crate::error::JobStoreError;
use crate::ids::{IdSource, JobId};
use crate::keys;
use crate::record::{AllocationRecord, AllocationStep, JobRecord, may_move};
use crate::result::{
    BOOT_GRACE, JobEnd, Retention, SWEEP_BATCH, digested_at_boot, ended, floored_at_boot,
    past_retention, raised_at_boot,
};

/// The most attempt rows one [`JobStore::tick`] reads in its search for rows whose job's row is
/// gone: the search goes on from where the last tick stopped, so it walks every row over the
/// ticks that follow at a small cost to each.
pub(crate) const ORPHAN_PAGE: NonZeroUsize = NonZeroUsize::MIN.saturating_add(31);

/// The most pages of [`SWEEP_BATCH`] entries one [`JobStore::tick`] reads of each of its two
/// sweeps (the jobs past their retention end and the freed allocations past theirs), one
/// transaction a page: so a tick deletes at most this many batches of each, and a backlog
/// larger than that is deleted over the ticks that follow, each tick going on from where the
/// last stopped ([`Sweeps`]). At the server's tick of five seconds that is 2000 rows of each a
/// tick, 1.44 million an hour, against a farm's tens of thousands of jobs an hour.
pub(crate) const SWEEP_PAGES: usize = 4;

/// Where each of the tick's two sweeps goes on from in its index space: past the last entry
/// the last tick read, or from the start when that tick reached the end of what was due.
#[derive(Debug, Default)]
pub(crate) struct Sweeps {
    /// The retention sweep's place in `idx/job/due/`.
    due: Option<ResumeToken>,
    /// The collection's place in `idx/alloc/freed/`.
    freed: Option<ResumeToken>,
}

/// Whether `allocation` is freed and its free is at least `retention` before `now`, so the
/// tick may delete its row. A freed row that holds no free time (none this build writes)
/// counts from its booking. A booked or releasing allocation is never collectable.
pub(crate) fn collectable(
    allocation: &AllocationRecord,
    retention: Retention,
    now: StoreTime,
) -> bool {
    let since = allocation.freed_at.unwrap_or(allocation.created_at);
    (allocation.step == AllocationStep::Freed) & (since.saturating_add(retention.window()) <= now)
}

impl<S: Store, I: IdSource> JobStore<S, I> {
    /// Ends the job `id` as `end` says (design section 3.2): in one transaction the job takes
    /// its end state, its end time, its result (none for a job that was lost or failed to
    /// start; each log tail longer than the cap cut to its last bytes on a character boundary
    /// and marked truncated) and its retention end, the store's clock now plus the store's
    /// [`Retention`](crate::Retention); a booked allocation of the job moves to releasing in
    /// the same transaction (design section 8, row 25), so the job and its allocation never
    /// disagree. Every end goes through here: [`JobStore::transition`] makes no end, and the
    /// cancel of a queued job ([`JobStore::request_cancel`]) ends it here too. The same
    /// transaction deletes the job's start from its host's dispatch queue and, for an end the
    /// server decided rather than the host reported, queues a stop when the start may have
    /// reached the host (the `dispatch` module of the store says when).
    ///
    /// Ending a job that has already ended writes nothing and returns the stored record: the
    /// first result and retention end stand.
    ///
    /// # Errors
    /// [`JobStoreError::NotFound`]; [`JobStoreError::IllegalTransition`] when the job's state
    /// cannot end that way (an exit of a job that is not running, a start failure from a state
    /// the design does not name for it); [`JobStoreError::Stale`] when the job or its
    /// allocation changed before the commit, or a server handed out the job's start in between;
    /// as for any read and write.
    pub fn end_job(&self, id: &JobId, end: JobEnd) -> Result<JobRecord, JobStoreError> {
        let (job, version) = self.job_row(id)?;
        if job.state.is_ended() {
            return Ok(job);
        }
        let (txn, ended) = self.end_txn(job, version, end, self.store.now()?)?;
        self.commit(id, txn)?;
        self.told_end(true, &ended);
        Ok(ended)
    }

    /// The transaction that ends `job`, read at `version`, as `end` says at `now`, and the
    /// record it writes: the job's row at its version and, when the job's allocation is
    /// booked, the allocation's row at its version, moved to releasing.
    pub(super) fn end_txn(
        &self,
        job: JobRecord,
        version: Version,
        end: JobEnd,
        now: StoreTime,
    ) -> Result<(Txn, JobRecord), JobStoreError> {
        let to = end.state();
        ensure(
            may_move(job.state, to),
            JobStoreError::IllegalTransition {
                id: job.id.clone(),
                from: job.state,
                to,
            },
        )?;
        let before = job.clone();
        let stop = !super::dispatch::told_by_host(&end);
        let ended = ended(job, end, now, self.retention);
        let txn = put_job(Txn::new(), Some(&before), &ended, Cond::Version(version))?;
        let txn = self.released(txn, &before, stop, now)?;
        let txn = self.due_callback(txn, &ended, now)?;
        Ok((txn, ended))
    }

    /// `txn` with the allocation of `before`, a job whose attempt ends at `now`, moved from
    /// booked to releasing at the version read (one releasing or freed is left as it is), and
    /// its start deleted from its host's dispatch queue and a stop queued as the `dispatch`
    /// module of the store says, `stop` saying whether the end was the server's.
    pub(super) fn released(
        &self,
        txn: Txn,
        before: &JobRecord,
        stop: bool,
        now: StoreTime,
    ) -> Result<Txn, JobStoreError> {
        let mut txn = txn;
        let read = self.read_allocation(&before.id)?;
        if let Some((allocation, version)) = &read
            && allocation.step == AllocationStep::Booked
        {
            let releasing = AllocationRecord {
                step: AllocationStep::Releasing,
                ..allocation.clone()
            };
            txn = put_allocation(txn, Some(allocation), &releasing, Cond::Version(*version))?;
        }
        let allocation = read.map(|(allocation, _)| allocation);
        self.queue_stop(txn, before, allocation.as_ref(), stop, now)
    }

    /// Deletes, in one transaction, the rows of the jobs among `ids` that are past their
    /// retention end by the store's clock now, as [`sweep`](crate::sweep) lists them, and
    /// returns their ids. Each row is read again first and deleted at the version read, so a
    /// job whose retention end was raised since it was swept, or that is gone, is left as it
    /// is. Each job's attempt rows (`attempt/<id>/`) are deleted first: in the same transaction
    /// when they fit a page of [`SWEEP_BATCH`](crate::SWEEP_BATCH), each full page before it in
    /// a transaction of its own that checks the job's row at the version read. Only job and
    /// attempt rows are deleted: an allocation row stays as history.
    ///
    /// # Errors
    /// [`JobStoreError::Stale`] (naming the first job of the transaction) when a row changed
    /// between its read and the commit, and nothing is deleted; [`JobStoreError::UnknownRow`]
    /// or [`JobStoreError::Corrupt`] when a row cannot be read; [`JobStoreError::Store`].
    pub fn delete_swept(&self, ids: &[JobId]) -> Result<Vec<JobId>, JobStoreError> {
        let mut read = Vec::new();
        for id in ids {
            read.extend(self.read_job(id)?);
        }
        self.delete_due(read, self.store.now()?)
    }

    /// One pass of the retention sweep (design section 6.1, step 1): reads the ended jobs by
    /// their retention ends (`idx/job/due/`), [`SWEEP_BATCH`](crate::SWEEP_BATCH) at a time,
    /// and deletes the jobs of each batch that are past their retention end by the store's
    /// clock, read once at the start of the pass, one transaction per batch, with their dispatch
    /// messages and their attempt rows (as [`JobStore::delete_swept`] deletes them, so a job's
    /// row goes last and a pass that stops part way leaves no attempt row without its job). It
    /// reads at most [`SWEEP_PAGES`] batches, from where the last tick of this job store or of a
    /// view of it stopped, and from the start once a tick reached the last job due: a backlog
    /// is deleted over the ticks that follow, and an entry the sweep keeps (a job whose end
    /// was raised since its entry was read) does not hold back the ones after it. It reads
    /// no system time: the time is the store's [`Clock`](js_state::Clock). A row a later build
    /// wrote is left as it is and logged. It returns the ids it deleted.
    ///
    /// Then it deletes freed allocation rows whose free is the store's allocation retention or
    /// more before that time ([`JobStore::with_allocation_retention`]), at most [`SWEEP_PAGES`]
    /// batches of them, one transaction a batch, going on from where the last tick stopped as
    /// the retention sweep does; each row at the version read, so a row placed again since is
    /// kept. A batch that loses to such a change deletes nothing, and the tick goes on to the
    /// next; the rows it kept are read again once the collection comes round to them. A booked
    /// or releasing row, and a row this build cannot read, is never deleted.
    ///
    /// Last it searches the next [`ORPHAN_PAGE`] attempt rows, from where the last tick of
    /// this job store or of a view of it stopped, for rows whose job's row is gone (an older
    /// build's sweep deletes a job's row and leaves its attempts), and deletes those in one
    /// transaction that checks each such job's row still absent; a transaction that loses to a
    /// job recorded since deletes nothing. It logs how many it deleted.
    ///
    /// # Errors
    /// [`JobStoreError::Corrupt`] when a job row does not parse; [`JobStoreError::Stale`] when
    /// a job row of a batch changed before its commit (the batches before it stay deleted);
    /// [`JobStoreError::Store`].
    pub fn tick(&self) -> Result<Vec<JobId>, JobStoreError> {
        let now = self.store.now()?;
        let deleted = self.sweep_jobs(now)?;
        let collected = self.collect_allocations(now)?;
        if !collected.is_empty() {
            tracing::info!(
                collected = collected.len(),
                "freed allocations past their retention deleted"
            );
        }
        orphans_said(self.sweep_orphans()?);
        Ok(deleted)
    }

    /// The job half of [`JobStore::tick`]: the jobs past their retention end at `now` in the
    /// next [`SWEEP_PAGES`] batches of the due entries, deleted one transaction per batch.
    fn sweep_jobs(&self, now: StoreTime) -> Result<Vec<JobId>, JobStoreError> {
        let due = Span {
            prefix: keys::DUE,
            below: Some(keys::due_below(now.saturating_add(Duration::from_nanos(1)))),
        };
        let mut deleted = Vec::new();
        let mut resume = self.sweeps().due.clone();
        for _ in 0..SWEEP_PAGES {
            let (entries, next) = self.entry_page(&due, resume.as_ref(), SWEEP_BATCH)?;
            let read = self.sweepable(self.rows_of(entries)?)?;
            deleted.extend(self.delete_due(read, now)?);
            resume = next;
            // The batch is deleted: the next tick goes on past it, or from the start once the
            // last job due was read.
            self.sweeps().due.clone_from(&resume);
            if resume.is_none() {
                break;
            }
        }
        // The rows this build cannot read, judged as a scan of the table would judge them.
        let unread = self.indexed_rows(&[Span::all(keys::UNREAD_JOB)])?;
        let read = self.sweepable(unread)?;
        deleted.extend(self.delete_due(read, now)?);
        Ok(deleted)
    }

    /// The jobs of `rows` with their versions; a row a later build wrote is left out and
    /// logged.
    fn sweepable(
        &self,
        rows: Vec<(String, js_state::Versioned)>,
    ) -> Result<Vec<(JobRecord, Version)>, JobStoreError> {
        let mut read = Vec::new();
        for (key, row) in rows {
            match decode_job(&row.value).and_then(|job| same_key(&key, keys::job(&job.id), job)) {
                Ok(job) => read.push((job, row.version)),
                Err(DecodeError::Newer) => {
                    tracing::warn!(%key, "a job row a later build wrote is left to its retention");
                }
                Err(why) => return Err(JobStoreError::Corrupt { key, why }),
            }
        }
        Ok(read)
    }

    /// Deletes, in one transaction at the versions read, the jobs of `read` past their
    /// retention end at `now`, with their dispatch messages, and returns their ids; with none,
    /// commits nothing.
    fn delete_due(
        &self,
        read: Vec<(JobRecord, Version)>,
        now: StoreTime,
    ) -> Result<Vec<JobId>, JobStoreError> {
        let mut due = Vec::new();
        let mut txn = Txn::new();
        let mut rows = 0;
        for (job, version) in read {
            if past_retention(&job, now) {
                (txn, rows) = self.without_attempts((txn, rows), &job, version)?;
                txn = delete_job(txn, &job, version);
                due.push(job);
            }
        }
        let txn = self.drop_messages(txn, &due)?;
        let txn = self.drop_callbacks(txn, &due)?;
        let due: Vec<JobId> = due.into_iter().map(|job| job.id).collect();
        if let Some(first) = due.first() {
            self.commit(first, txn)?;
        }
        Ok(due)
    }

    /// `txn`, which already deletes `rows` attempt rows, with a delete of every attempt row of
    /// `job`, read at `version`, each at the version read, and how many attempt rows it then
    /// deletes. The rows go into `txn`, beside the job's own delete, while it then deletes no
    /// more than [`SWEEP_BATCH`] of them; otherwise each page of them is first deleted in a
    /// commit of its own that checks the job's row still at `version`, so no transaction holds
    /// more than a page of attempt rows. The job's row goes last, so a sweep that stops between
    /// two commits leaves no attempt row without its job, and the next tick, which finds the
    /// job due again, deletes the rest. A job none of whose attempts ended (it never held a
    /// host) wrote no row and is not searched: a row an earlier job of its id left behind is
    /// the orphan search's ([`JobStore::tick`]).
    ///
    /// # Errors
    /// [`JobStoreError::Stale`] when the job's row changed before a page's commit (its retention
    /// end raised, say): that page is not deleted; [`JobStoreError::Store`].
    fn without_attempts(
        &self,
        (txn, rows): (Txn, usize),
        job: &JobRecord,
        version: Version,
    ) -> Result<(Txn, usize), JobStoreError> {
        if job.attempt.ended() == 0 {
            return Ok((txn, rows));
        }
        let prefix = keys::attempt_prefix(&job.id);
        loop {
            let page = self
                .store
                .scan_range(ScanRange::new(&prefix, SWEEP_BATCH))?;
            let gone = |txn: Txn| {
                page.rows.iter().fold(txn, |txn, (key, row)| {
                    txn.delete(key.as_str(), Cond::Version(row.version))
                })
            };
            let room = SWEEP_BATCH.get().saturating_sub(rows);
            if page.resume.is_none() & (page.rows.len() <= room) {
                return Ok((gone(txn), rows + page.rows.len()));
            }
            let first = gone(Txn::new()).check(keys::job(&job.id), Cond::Version(version));
            self.commit(&job.id, first)?;
        }
    }

    /// The search for attempt rows whose job's row is gone (rows an older build's sweep
    /// leaves, since it deletes a job's row and knows nothing of its attempts): reads the next
    /// [`ORPHAN_PAGE`] attempt rows from where the last search stopped (from the first row
    /// after it reached the last), and deletes, in one transaction at the versions read, the
    /// rows of each job whose row is absent, with that absence a precondition. Returns how many
    /// it deleted; with none, or when the transaction loses (a job of that id recorded since),
    /// it deletes none and the search comes back to those rows on a later pass.
    fn sweep_orphans(&self) -> Result<usize, JobStoreError> {
        let from = self
            .orphans
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone();
        let scan = ScanRange::new(keys::ATTEMPT, ORPHAN_PAGE);
        let scan = match &from {
            Some(token) => scan.resume(token),
            None => scan,
        };
        let page = self.store.scan_range(scan)?;
        *self.orphans.lock().unwrap_or_else(PoisonError::into_inner) = page.resume;
        let mut by_job: BTreeMap<JobId, Vec<(String, Version)>> = BTreeMap::new();
        for (key, row) in page.rows {
            let Some(job) = keys::attempt_job(&key) else {
                continue;
            };
            by_job.entry(job).or_default().push((key, row.version));
        }
        let mut txn = Txn::new();
        let mut gone = 0;
        for (job, rows) in by_job {
            let key = keys::job(&job);
            if self.store.get(&key)?.is_none() {
                gone += rows.len();
                txn = rows
                    .into_iter()
                    .fold(txn.check(key, Cond::Absent), |txn, (row, version)| {
                        txn.delete(row, Cond::Version(version))
                    });
            }
        }
        if gone == 0 || self.write(txn)?.is_err() {
            return Ok(0);
        }
        Ok(gone)
    }

    /// The allocation half of [`JobStore::tick`]: the freed allocations collectable at `now`
    /// ([`collectable`]) in the next [`SWEEP_PAGES`] batches of the freed entries, deleted one
    /// transaction per batch at the versions read, and their jobs' ids. A batch with none, or
    /// whose transaction loses to a change of one of its rows, commits nothing.
    fn collect_allocations(&self, now: StoreTime) -> Result<Vec<JobId>, JobStoreError> {
        let window = self.allocation_retention.window();
        let Some(oldest) = now.as_duration().checked_sub(window) else {
            return Ok(Vec::new());
        };
        let oldest = StoreTime::from_duration(oldest).saturating_add(Duration::from_nanos(1));
        let freed = Span {
            prefix: keys::FREED,
            below: Some(keys::freed_below(oldest)),
        };
        let mut collected = Vec::new();
        let mut resume = self.sweeps().freed.clone();
        for _ in 0..SWEEP_PAGES {
            let (entries, next) = self.entry_page(&freed, resume.as_ref(), SWEEP_BATCH)?;
            collected.extend(self.collect_batch(entries, now)?);
            resume = next;
            self.sweeps().freed.clone_from(&resume);
            if resume.is_none() {
                break;
            }
        }
        Ok(collected)
    }

    /// Deletes, in one transaction at the versions read, the allocations `entries` point at
    /// that are collectable at `now`, and returns their jobs' ids; with none, or when the
    /// transaction loses to a change of one of its rows, it commits nothing and returns none.
    fn collect_batch(
        &self,
        entries: Vec<String>,
        now: StoreTime,
    ) -> Result<Vec<JobId>, JobStoreError> {
        let mut due = Vec::new();
        let mut txn = Txn::new();
        for (key, row) in self.rows_of(entries)? {
            // A row this build cannot read is not known to be freed: it is kept.
            let Ok(allocation) = allocation_at(&key, &row.value) else {
                continue;
            };
            if collectable(&allocation, self.allocation_retention, now) {
                txn = delete_allocation(txn, &allocation, row.version);
                due.push(allocation.job);
            }
        }
        if due.is_empty() || self.write(txn)?.is_err() {
            return Ok(Vec::new());
        }
        Ok(due)
    }

    /// The places the tick's sweeps go on from.
    fn sweeps(&self) -> std::sync::MutexGuard<'_, Sweeps> {
        self.sweeps.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// `txn` with every stored retention end raised to at least `boot` plus
    /// [`BOOT_GRACE`](crate::BOOT_GRACE) (design section 6.7, step 7): an end earlier than
    /// that is put at that instant, and the job's row is written at the version read; a later
    /// end, and a job with none (one that has not ended), is left as it is. Nothing else of a
    /// record changes: its result, its state and its other times are kept. The raise is from
    /// the boot, never from the stored end plus the grace, so restarts in a loop do not
    /// stretch a window, and it never lowers an end. It runs before the first
    /// [`JobStore::tick`]; the caller commits `txn`, which may carry the other deadlines it
    /// raises at the same boot. A row a later build wrote is left as it is.
    ///
    /// # Errors
    /// [`JobStoreError::Corrupt`] when a row does not parse; [`JobStoreError::Store`].
    pub fn raise_deadlines_at_boot(&self, txn: Txn, boot: StoreTime) -> Result<Txn, JobStoreError> {
        let mut txn = txn;
        let ended = Span {
            prefix: keys::DUE,
            below: Some(keys::due_below(boot.saturating_add(BOOT_GRACE))),
        };
        let spans = [ended, Span::all(keys::UNREAD_JOB)];
        for (key, row) in self.indexed_rows(&spans)? {
            let job = match job_at(&key, &row.value) {
                Ok(job) => job,
                Err(JobStoreError::UnknownRow { .. }) => continue,
                Err(error) => return Err(error),
            };
            if let Some(raised) = raised_at_boot(&job, boot) {
                txn = put_job(txn, Some(&job), &raised, Cond::Version(row.version))?;
            }
        }
        Ok(txn)
    }

    /// The boot of a server (design section 6.7, step 7), before the first tick: each stored
    /// retention end is raised as [`JobStore::raise_deadlines_at_boot`] raises it, and each job
    /// that waits to be placed or to start (queued, placed or starting) gets a deadline floor of
    /// at least `boot` plus [`BOOT_GRACE`](crate::BOOT_GRACE), the earliest instant its queue
    /// wait or its start timeout may end it. A floor is raised to that instant, never by it, so
    /// boots in a loop do not stretch a wait, and a later floor is kept. An ended job whose
    /// retention end is raised and whose row still holds its files' contents (one ended by a
    /// build that kept them) has them replaced by their digests ([`crate::JobFiles`]) in the same
    /// put. Only an ended job has a retention end or contents to replace and only a waiting one
    /// gets a floor, so no row is put twice. Each mark's deadline is raised to at least `boot`
    /// plus [`BOOT_GRACE`](crate::BOOT_GRACE), so an outage longer than a hold gives up no hold
    /// at the first round; its exclusions keep their ends. Each pending callback's delivery
    /// deadline is raised the same way, and a pending callback row whose job row is gone (which
    /// only an older build's sweep leaves) is deleted on that job row being absent still. A row
    /// a later build wrote is left as it is.
    ///
    /// It reads the live jobs (by `idx/job/active/`), the ended jobs whose retention end is
    /// before the raise (by `idx/job/due/`, up to the raise's instant), the rows this build
    /// cannot read, the marks, and the pending callbacks with their jobs' rows: no ended job
    /// whose end is past the raise, and no callback whose delivery is over, so what a boot reads
    /// is set by the live rows and by the jobs whose window ended while no server ran, not by
    /// how many ended jobs the window keeps. (An ended job ended by a build that kept its files'
    /// contents and whose end is past the raise keeps them until the sweep deletes it: every
    /// build since the one that digests the files at the end does so.)
    ///
    /// Each row is raised in a transaction of its own, at the version read, many rows to a
    /// store batch: every raise is a maximum of that row alone, and nothing ties one row's to
    /// another's. A row another writer changed between its read and its commit (the serving
    /// server of a start-first update) loses alone, and is read again and decided again on
    /// what it holds now (nothing for a row gone or no longer below the raise), until its
    /// raise holds or it needs none. Nothing starts over and nothing waits: the rows are read
    /// once, and a row is read again only as often as another writer changed it in between.
    /// When rows were read again it logs one line with their count. Returns how many rows
    /// (jobs, marks and callbacks) it wrote; with none it commits nothing.
    ///
    /// # Errors
    /// [`JobStoreError::Corrupt`] when a row does not parse; [`JobStoreError::TooLarge`];
    /// [`JobStoreError::Store`]. The rows raised before the error stay raised.
    pub fn raise_at_boot(&self, boot: StoreTime) -> Result<usize, JobStoreError> {
        // The live jobs and, of the ended ones, those whose retention end the raise moves; until
        // a boot has digested every ended job (the store's `meta/jobs/digested` row), every one,
        // since any of them may still hold its files' contents.
        let digested = self.store.get(keys::DIGESTED)?.is_some();
        let below = digested.then(|| keys::due_below(boot.saturating_add(BOOT_GRACE)));
        let ended = Span {
            prefix: keys::DUE,
            below,
        };
        let spans = [ended, Span::all(keys::ACTIVE), Span::all(keys::UNREAD_JOB)];
        let mut rows = self.indexed_rows(&spans)?;
        rows.extend(self.store.scan_prefix(keys::MARK)?);
        let mut due = Vec::new();
        for (key, row) in rows {
            due.extend(raised_row(key, &row, boot)?);
        }
        let mut written = 0;
        let mut again: usize = 0;
        while !due.is_empty() {
            let (keys, txns): (Vec<String>, Vec<Txn>) = due.into_iter().unzip();
            let sent = keys.len();
            let held = self.write_each(txns)?;
            let lost: Vec<String> = keys
                .into_iter()
                .zip(held)
                .filter_map(|(key, held)| (!held).then_some(key))
                .collect();
            written += sent - lost.len();
            again += lost.len();
            due = Vec::new();
            for key in lost {
                if let Some(row) = self.store.get(&key)? {
                    due.extend(raised_row(key, &row, boot)?);
                }
            }
        }
        let (raised, read_again) = self.raise_callbacks_at_boot(boot)?;
        raise_said_again(again + read_again);
        if !digested {
            // Every ended job read has committed its digest, so no later boot need read them:
            // in a commit of its own after the boot's others, so a boot that stops before has
            // no marker.
            let mark = Txn::new().put(keys::DIGESTED, Vec::new(), Cond::Any);
            // An unconditional put has no precondition to lose.
            let _ = self.write(mark)?;
        }
        Ok(written + raised)
    }
}

/// Logs, when the tick's search deleted `orphans` attempt rows whose job's row is gone, one line
/// with their count.
fn orphans_said(orphans: usize) {
    if orphans > 0 {
        tracing::info!(orphans, "attempt rows whose job's row is gone deleted");
    }
}

/// Logs, when the boot's raise read `again` rows again, one line saying so with their count.
pub(super) fn raise_said_again(again: usize) {
    if again > 0 {
        tracing::info!(
            again,
            "the boot's raise read again the rows another server changed before its commit"
        );
    }
}

/// The transaction that raises the row `row` at `key` for a boot at `boot` (a job's row or a
/// mark's, by its key), at the version read, with its key; `None` when the row needs no raise
/// or is one a later build wrote.
fn raised_row(
    key: String,
    row: &Versioned,
    boot: StoreTime,
) -> Result<Option<(String, Txn)>, JobStoreError> {
    let cond = Cond::Version(row.version);
    if key.starts_with(keys::MARK) {
        let mark = match mark_at(&key, &row.value) {
            Ok(mark) => mark,
            Err(JobStoreError::UnknownRow { .. }) => return Ok(None),
            Err(error) => return Err(error),
        };
        let Some(later) = marked_at_boot(&mark, boot) else {
            return Ok(None);
        };
        let txn = Txn::new().put(key.as_str(), encode_mark(&later)?, cond);
        return Ok(Some((key, txn)));
    }
    let job = match job_at(&key, &row.value) {
        Ok(job) => job,
        Err(JobStoreError::UnknownRow { .. }) => return Ok(None),
        Err(error) => return Err(error),
    };
    let raised = match raised_at_boot(&job, boot) {
        Some(raised) => Some(digested_at_boot(&raised).unwrap_or(raised)),
        None => floored_at_boot(&job, boot).or_else(|| digested_at_boot(&job)),
    };
    raised
        .map(|raised| Ok((key, put_job(Txn::new(), Some(&job), &raised, cond)?)))
        .transpose()
}

#[cfg(test)]
mod tests {
    use std::io::Write as _;
    use std::sync::Arc;
    use std::time::Duration;

    use js_state::ManualClock;
    use js_state::fake::{Fake, Flaw};

    use super::super::tests::Lines;
    use crate::ids::RandomIds;
    use crate::suite::{full_spec, host, share};
    use crate::{EndReason, JobId, JobStore, NewJob, Retention};

    // Catches a collection that deletes rows without a word: the tick that deletes a freed
    // allocation logs how many it deleted.
    #[test]
    fn a_tick_that_collects_allocations_says_how_many() {
        let lines = Lines::default();
        let subscriber = tracing_subscriber::fmt()
            .with_writer(lines.clone())
            .with_ansi(false)
            .finish();
        let clock = Arc::new(ManualClock::default());
        let store = Arc::new(Fake::with_flaw(Arc::clone(&clock), Flaw::None));
        let window = Retention::new(Duration::from_secs(60)).expect("a window");
        let jobs = JobStore::new(store, RandomIds)
            .expect("opens")
            .with_allocation_retention(window);
        let id = JobId::parse("logged").expect("an id");
        let job = NewJob {
            id: Some(id.clone()),
            spec: full_spec(),
            priority: 0,
            client: None,
        };
        jobs.insert_queued(job).expect("queues");
        jobs.place(&id, host("host-a"), share()).expect("places");
        jobs.free(&id, EndReason::Exited).expect("frees");
        clock.advance(window.window());
        let ticked = tracing::subscriber::with_default(subscriber, || jobs.tick());
        assert_eq!(ticked, Ok(Vec::new()));
        assert_eq!(jobs.get_allocation(&id), Ok(None));
        lines.clone().flush().expect("flushes");
        let said = String::from_utf8(lines.0.lock().expect("unpoisoned").clone()).expect("text");
        assert!(
            said.contains("freed allocations past their retention deleted")
                & said.contains("collected=1"),
            "{said}"
        );
    }
}
