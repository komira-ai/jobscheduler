# =============================================================================
# ending.mojo: ending a job with its result and retention end, deleting the jobs
# past their retention end, and deleting the freed allocations past their own
# window, with the rows of the attempts of a job deleted before the job's own
# and those whose job's row is gone found and deleted a page a tick (design
# `job-retry-and-completion-callback.md`, section 3.7). Apart from the release
# of a booked allocation in the transaction that ends its job, the only
# allocation rows written here are the freed ones `tick` deletes: a freed row is
# kept for the store's allocation retention after its free and then deleted, at
# most `SWEEP_PAGES` batches of `SWEEP_BATCH` rows a tick, as the jobs past
# their retention end are. The usage history of an allocation is the
# `usage/ended` row its free's writer puts beside the free, which no retention
# here touches; a booked or releasing row is never deleted.
#
# The port of crates/js-jobs/src/store/ending.rs, its first 440 lines: the
# ends, the sweeps and the tick. The raising of retention ends, deadline
# floors and mark deadlines at boot (`raise_deadlines_at_boot`,
# `raise_at_boot`, `raised_row`) is in `ending_boot.mojo`; `raise_said_again`
# stays here, where the Rust file keeps it.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the `_Core`
#     (CONVENTIONS.md, "The job store").
#   - `Sweeps` and `Pass` live in `core.mojo`; the sweeps cell is changed in
#     place with its lock held (`_set_due`, `_set_freed`), never across a call
#     of the store.
#   - `(Txn, JobRecord)` is `EndTxn`. Tuples of rows read with their versions
#     are the private `_Swept`.
#   - `without_attempts` takes the transaction and the row count by `mut`
#     instead of returning them.
#   - `Duration` arithmetic is nanosecond arithmetic on `StoreTime.ns`:
#     `checked_sub` is a comparison.
#   - `tracing::info!` is `core.say_fields` (`collected=1` after the message).
#   - The Rust test of the file (`a_tick_that_collects_allocations_says_how_many`)
#     is in `tests/test_store_ending.mojo`.
#   - `Span` (Rust) is `IndexSpan` (index.mojo); `entry_page` answers an
#     `EntryPage`.
# =============================================================================

from js_state import (
    Cond,
    Entry,
    ResumeToken,
    ScanRange,
    Store,
    StoreTime,
    Txn,
    Version,
)
from js_types import JobId

from .._log import LogField, LogLevel
from .._ordered import OrderedMap
from ..codec.error import DecodeError
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import ATTEMPT, DUE, FREED, UNREAD_JOB
from ..keys import attempt_job, attempt_prefix, due_below, freed_below
from ..keys import job as job_key
from ..record_rows import AllocationRecord, JobRecord
from ..result import JobEnd, Retention, SWEEP_BATCH
from ..result_ops import ended as ended_job
from ..result_ops import past_retention
from ..states import AllocationStep, may_move
from ._io import commit, decode_job_counted, get_row, scan_range, write
from ._io import now as store_now
from .callbacks import drop_callbacks, due_callback
from .core import _Core
from .dispatch import drop_messages, queue_stop, told_by_host
from .index import (
    IndexSpan,
    delete_allocation,
    delete_job,
    entry_page,
    indexed_rows,
    put_allocation,
    put_job,
    rows_of,
)
from .indexing import index_pass
from .jobs import allocation_at, job_row, read_allocation, read_job

# The most attempt rows one `tick` reads in its search for rows whose job's row
# is gone: the search goes on from where the last tick stopped, so it walks
# every row over the ticks that follow at a small cost to each.
comptime ORPHAN_PAGE: Int = 32

# The most pages of `SWEEP_BATCH` entries one `tick` reads of each of its two
# sweeps (the jobs past their retention end and the freed allocations past
# theirs), one transaction a page: so a tick deletes at most this many batches
# of each, and a backlog larger than that is deleted over the ticks that
# follow, each tick going on from where the last stopped (`Sweeps`). At the
# server's tick of five seconds that is 2000 rows of each a tick, 1.44 million
# an hour, against a farm's tens of thousands of jobs an hour.
comptime SWEEP_PAGES: Int = 4


def collectable(
    allocation: AllocationRecord, retention: Retention, now: StoreTime
) -> Bool:
    """Whether `allocation` is freed and its free is at least `retention`
    before `now`, so the tick may delete its row. A freed row that holds no free
    time (none this build writes) counts from its booking. A booked or
    releasing allocation is never collectable. For the store."""
    var since = allocation.created_at
    if allocation.freed_at:
        since = allocation.freed_at.value()
    return allocation.step == AllocationStep.Freed and (
        since.saturating_add(retention.window_ns()) <= now
    )


struct EndTxn(Copyable, Movable):
    """What `end_txn` made: the transaction that ends a job and the record it
    writes."""

    # The transaction.
    var txn: Txn
    # The job as the transaction writes it.
    var ended: JobRecord

    def __init__(out self, var txn: Txn, var ended: JobRecord):
        self.txn = txn^
        self.ended = ended^


struct _Swept(Copyable, Movable):
    """A job row read with the version it was read at."""

    var job: JobRecord
    var version: Version

    def __init__(out self, var job: JobRecord, version: Version):
        self.job = job^
        self.version = version


def end_job[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId, end: JobEnd) raises JobStoreError -> JobRecord:
    """Ends the job `id` as `end` says (design section 3.2): in one transaction
    the job takes its end state, its end time, its result (none for a job that
    was lost or failed to start; each log tail longer than the cap cut to its
    last bytes on a character boundary and marked truncated) and its retention
    end, the store's clock now plus the store's retention; a booked allocation
    of the job moves to releasing in the same transaction (design section 8,
    row 25), so the job and its allocation never disagree. Every end goes
    through here: `transition` makes no end, and the cancel of a queued job
    (`request_cancel`) ends it here too. The same transaction deletes the job's
    start from its host's dispatch queue and, for an end the server decided
    rather than the host reported, queues a stop when the start may have reached
    the host.

    Ending a job that has already ended writes nothing and returns the stored
    record: the first result and retention end stand. Raises `not_found`;
    `illegal_transition` when the job's state cannot end that way; `stale` when
    the job or its allocation changed before the commit, or a server handed out
    the job's start in between; as for any read and write."""
    var row = job_row(core, id)
    var job = row[0].copy()
    var version = row[1].copy()
    if job.state.is_ended():
        return job^
    var made = end_txn(core, job^, version, end, store_now(core))
    _ = commit(core, id, made.txn.copy())
    core.told_end(True, made.ended)
    return made.ended.copy()


def end_txn[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    var job: JobRecord,
    version: Version,
    end: JobEnd,
    now: StoreTime,
) raises JobStoreError -> EndTxn:
    """The transaction that ends `job`, read at `version`, as `end` says at
    `now`, and the record it writes: the job's row at its version and, when the
    job's allocation is booked, the allocation's row at its version, moved to
    releasing. For the store."""
    var to = end.state()
    if not may_move(job.state, to):
        raise JobStoreError.illegal_transition(job.id, job.state, to)
    var before = job.copy()
    var stop = not told_by_host(end)
    var done = ended_job(job, end, now, core.retention)
    var txn = put_job(
        Txn(), Optional[JobRecord](before.copy()), done, Cond.version(version)
    )
    txn = released(core, txn^, before, stop, now)
    txn = due_callback(core, txn^, done, now)
    return EndTxn(txn^, done^)


def released[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    var txn: Txn,
    before: JobRecord,
    stop: Bool,
    now: StoreTime,
) raises JobStoreError -> Txn:
    """`txn` with the allocation of `before`, a job whose attempt ends at `now`,
    moved from booked to releasing at the version read (one releasing or freed
    is left as it is), and its start deleted from its host's dispatch queue and
    a stop queued as the dispatch module says, `stop` saying whether the end was
    the server's. For the store."""
    var read = read_allocation(core, before.id)
    var allocation = Optional[AllocationRecord]()
    if read:
        allocation = Optional[AllocationRecord](read.value()[0].copy())
        if allocation.value().step == AllocationStep.Booked:
            var releasing = allocation.value().copy()
            releasing.step = AllocationStep.Releasing
            txn = put_allocation(
                txn^,
                allocation.copy(),
                releasing,
                Cond.version(read.value()[1].copy()),
            )
    return queue_stop(core, txn^, before, allocation^, stop, now)


def delete_swept[
    S: Store, I: IdSource
](core: _Core[S, I], ids: List[JobId]) raises JobStoreError -> List[JobId]:
    """Deletes, in one transaction, the rows of the jobs among `ids` that are
    past their retention end by the store's clock now, and returns their ids.
    Each row is read again first and deleted at the version read, so a job whose
    retention end was raised since it was swept, or that is gone, is left as it
    is. Each job's attempt rows (`attempt/<id>/`) are deleted first: in the same
    transaction when they fit a page of `SWEEP_BATCH`, each full page before it
    in a transaction of its own that checks the job's row at the version read.
    Only job and attempt rows are deleted: an allocation row stays as history.
    Raises `stale` (naming the first job of the transaction) when a row changed
    between its read and the commit, and nothing is deleted; `unknown_row` or
    `corrupt` when a row cannot be read; `store`."""
    var read = List[_Swept]()
    for i in range(len(ids)):
        var row = read_job(core, ids[i])
        if row:
            read.append(_Swept(row.value()[0].copy(), row.value()[1].copy()))
    return _delete_due(core, read^, store_now(core))


def tick[S: Store, I: IdSource](core: _Core[S, I]) raises JobStoreError -> List[JobId]:
    """First, on a store no build of this index layout has passed over, up to
    four pages of `SWEEP_BATCH` rows of the pass over the tables
    (`store/indexing.rs`): the full index backfill and the digest of old ended
    rows, a few pages a tick, so no start reads them.

    Then one pass of the retention sweep (design section 6.1, step 1): reads the
    ended jobs by their retention ends (`idx/job/due/`), `SWEEP_BATCH` at a
    time, and deletes the jobs of each batch that are past their retention end
    by the store's clock, read once at the start of the pass, one transaction
    per batch, with their dispatch messages and their attempt rows (as
    `delete_swept` deletes them, so a job's row goes last and a pass that stops
    part way leaves no attempt row without its job). It reads at most
    `SWEEP_PAGES` batches, from where the last tick of this job store or of a
    view of it stopped, and from the start once a tick reached the last job due:
    a backlog is deleted over the ticks that follow, and an entry the sweep
    keeps (a job whose end was raised since its entry was read) does not hold
    back the ones after it. It reads no system time: the time is the store's
    clock. A row a later build wrote is left as it is and logged. It returns the
    ids it deleted.

    Then it deletes freed allocation rows whose free is the store's allocation
    retention or more before that time, at most `SWEEP_PAGES` batches of them,
    one transaction a batch, going on from where the last tick stopped as the
    retention sweep does; each row at the version read, so a row placed again
    since is kept. A batch that loses to such a change deletes nothing, and the
    tick goes on to the next; the rows it kept are read again once the
    collection comes round to them. A booked or releasing row, and a row this
    build cannot read, is never deleted.

    Last it searches the next `ORPHAN_PAGE` attempt rows, from where the last
    tick of this job store or of a view of it stopped, for rows whose job's row
    is gone (an older build's sweep deletes a job's row and leaves its
    attempts), and deletes those in one transaction that checks each such job's
    row still absent; a transaction that loses to a job recorded since deletes
    nothing. It logs how many it deleted. Raises `corrupt` when a job row does
    not parse; `stale` when a job row of a batch changed before its commit (the
    batches before it stay deleted); `store`."""
    var now = store_now(core)
    index_pass(core)
    var deleted = _sweep_jobs(core, now)
    var collected = _collect_allocations(core, now)
    if len(collected) > 0:
        var fields = List[LogField]()
        fields.append(LogField(String("collected"), String(len(collected))))
        core.say_fields(
            LogLevel.Info,
            String("freed allocations past their retention deleted"),
            fields,
        )
    _orphans_said(core, _sweep_orphans(core))
    return deleted^


def _set_due[S: Store, I: IdSource](core: _Core[S, I], resume: Optional[ResumeToken]):
    """Sets where the retention sweep goes on from."""
    ref cell = core.shared[]
    cell.sweeps.mutex.lock()
    cell.sweeps.value.due = resume.copy()
    cell.sweeps.mutex.unlock()


def _set_freed[S: Store, I: IdSource](core: _Core[S, I], resume: Optional[ResumeToken]):
    """Sets where the collection goes on from."""
    ref cell = core.shared[]
    cell.sweeps.mutex.lock()
    cell.sweeps.value.freed = resume.copy()
    cell.sweeps.mutex.unlock()


def _sweep_jobs[
    S: Store, I: IdSource
](core: _Core[S, I], now: StoreTime) raises JobStoreError -> List[JobId]:
    """The job half of `tick`: the jobs past their retention end at `now` in the
    next `SWEEP_PAGES` batches of the due entries, deleted one transaction per
    batch."""
    var due = IndexSpan(
        String(DUE),
        Optional[String](due_below(now.saturating_add(1))),
    )
    var deleted = List[JobId]()
    var resume = core.sweeps_get().due.copy()
    for _ in range(SWEEP_PAGES):
        var page = entry_page(core, due, resume, SWEEP_BATCH)
        var read = _sweepable(core, rows_of(core, page.entries))
        var gone = _delete_due(core, read^, now)
        for i in range(len(gone)):
            deleted.append(gone[i].copy())
        resume = page.resume.copy()
        # The batch is deleted: the next tick goes on past it, or from the
        # start once the last job due was read.
        _set_due(core, resume)
        if not resume:
            break
    # The rows this build cannot read, judged as a scan of the table would
    # judge them.
    var spans = List[IndexSpan]()
    spans.append(IndexSpan.all(String(UNREAD_JOB)))
    var unread = indexed_rows(core, spans)
    var read = _sweepable(core, unread^)
    var gone = _delete_due(core, read^, now)
    for i in range(len(gone)):
        deleted.append(gone[i].copy())
    return deleted^


def _decode_swept[
    S: Store, I: IdSource
](core: _Core[S, I], key: String, value: List[UInt8]) raises DecodeError -> JobRecord:
    """The job of the row `key` (the decode counted), whose key must be its
    own."""
    var job = decode_job_counted(core, value)
    if key != job_key(job.id):
        raise DecodeError.wrong_key()
    return job^


def _sweepable[
    S: Store, I: IdSource
](core: _Core[S, I], rows: List[Entry]) raises JobStoreError -> List[_Swept]:
    """The jobs of `rows` with their versions; a row a later build wrote is left
    out and logged."""
    var read = List[_Swept]()
    for i in range(len(rows)):
        var key = rows[i].key.copy()
        try:
            var job = _decode_swept(core, key, rows[i].row.value)
            read.append(_Swept(job^, rows[i].row.version))
        except why:
            if why.is_newer():
                var fields = List[LogField]()
                fields.append(LogField(String("key"), key.copy()))
                core.say_fields(
                    LogLevel.Warn,
                    String("a job row a later build wrote is left to its retention"),
                    fields,
                )
            else:
                raise JobStoreError.corrupt(key, why)
    return read^


def _delete_due[
    S: Store, I: IdSource
](
    core: _Core[S, I], var read: List[_Swept], now: StoreTime
) raises JobStoreError -> List[JobId]:
    """Deletes, in one transaction at the versions read, the jobs of `read` past
    their retention end at `now`, with their dispatch messages, and returns
    their ids; with none, commits nothing."""
    var due = List[JobRecord]()
    var txn = Txn()
    var rows = 0
    for i in range(len(read)):
        if past_retention(read[i].job, now):
            _without_attempts(core, txn, rows, read[i].job, read[i].version)
            txn = delete_job(txn^, read[i].job, read[i].version)
            due.append(read[i].job.copy())
    txn = drop_messages(core, txn^, due)
    txn = drop_callbacks(core, txn^, due)
    var ids = List[JobId]()
    for i in range(len(due)):
        ids.append(due[i].id.copy())
    if len(ids) > 0:
        _ = commit(core, ids[0], txn^)
    return ids^


def _gone(var txn: Txn, rows: List[Entry]) -> Txn:
    """`txn` with a delete of each of `rows` at the version read."""
    for i in range(len(rows)):
        txn = txn^.delete(rows[i].key.copy(), Cond.version(rows[i].row.version))
    return txn^


def _without_attempts[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    mut txn: Txn,
    mut rows: Int,
    job: JobRecord,
    version: Version,
) raises JobStoreError:
    """Adds to `txn`, which already deletes `rows` attempt rows, a delete of
    every attempt row of `job`, read at `version`, each at the version read, and
    counts them into `rows`. The rows go into `txn`, beside the job's own
    delete, while it then deletes no more than `SWEEP_BATCH` of them; otherwise
    each page of them is first deleted in a commit of its own that checks the
    job's row still at `version`, so no transaction holds more than a page of
    attempt rows. The job's row goes last, so a sweep that stops between two
    commits leaves no attempt row without its job, and the next tick, which
    finds the job due again, deletes the rest. A job none of whose attempts
    ended (it never held a host) wrote no row and is not searched: a row an
    earlier job of its id left behind is the orphan search's. Raises `stale`
    when the job's row changed before a page's commit (its retention end
    raised, say): that page is not deleted; `store`."""
    if job.attempt.ended() == 0:
        return
    var prefix = attempt_prefix(job.id)
    while True:
        var page = scan_range(core, ScanRange.new(prefix, SWEEP_BATCH))
        var room = 0
        if rows < SWEEP_BATCH:
            room = SWEEP_BATCH - rows
        if not page.resume and len(page.rows) <= room:
            txn = _gone(txn^, page.rows)
            rows += len(page.rows)
            return
        var first = _gone(Txn(), page.rows).check(
            job_key(job.id), Cond.version(version)
        )
        _ = commit(core, job.id, first^)


def _sweep_orphans[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Int:
    """The search for attempt rows whose job's row is gone (rows an older
    build's sweep leaves, since it deletes a job's row and knows nothing of its
    attempts): reads the next `ORPHAN_PAGE` attempt rows from where the last
    search stopped (from the first row after it reached the last), and deletes,
    in one transaction at the versions read, the rows of each job whose row is
    absent, with that absence a precondition. Returns how many it deleted; with
    none, or when the transaction loses (a job of that id recorded since), it
    deletes none and the search comes back to those rows on a later pass."""
    var from_ = core.orphans_get()
    var scan = ScanRange.new(String(ATTEMPT), ORPHAN_PAGE)
    if from_:
        scan = scan.resume(from_.value())
    var page = scan_range(core, scan)
    core.orphans_set(page.resume.copy())
    # The rows of each job, as indexes into the page, by job id.
    var by_job = OrderedMap[JobId, List[Int]]()
    for i in range(len(page.rows)):
        var job = attempt_job(page.rows[i].key)
        if not job:
            continue
        var held = by_job.get(job.value())
        var at = List[Int]()
        if held:
            at = held.take()
        at.append(i)
        _ = by_job.insert(job.take(), at^)
    var txn = Txn()
    var gone = 0
    var jobs = by_job.keys()
    for j in range(len(jobs)):
        var key = job_key(jobs[j])
        if not get_row(core, key):
            var got = by_job.get(jobs[j])
            var at = got.take()
            gone += len(at)
            txn = txn^.check(key^, Cond.absent())
            for k in range(len(at)):
                txn = txn^.delete(
                    page.rows[at[k]].key.copy(),
                    Cond.version(page.rows[at[k]].row.version),
                )
    if gone == 0:
        return 0
    if write(core, txn^).is_err():
        return 0
    return gone


def _collect_allocations[
    S: Store, I: IdSource
](core: _Core[S, I], now: StoreTime) raises JobStoreError -> List[JobId]:
    """The allocation half of `tick`: the freed allocations collectable at `now`
    (`collectable`) in the next `SWEEP_PAGES` batches of the freed entries,
    deleted one transaction per batch at the versions read, and their jobs'
    ids. A batch with none, or whose transaction loses to a change of one of its
    rows, commits nothing."""
    var window = core.allocation_retention.window_ns()
    var collected = List[JobId]()
    if now.ns < window:
        return collected^
    var oldest = StoreTime(now.ns - window).saturating_add(1)
    var freed = IndexSpan(String(FREED), Optional[String](freed_below(oldest)))
    var resume = core.sweeps_get().freed.copy()
    for _ in range(SWEEP_PAGES):
        var page = entry_page(core, freed, resume, SWEEP_BATCH)
        var gone = _collect_batch(core, page.entries, now)
        for i in range(len(gone)):
            collected.append(gone[i].copy())
        resume = page.resume.copy()
        _set_freed(core, resume)
        if not resume:
            break
    return collected^


def _collect_batch[
    S: Store, I: IdSource
](
    core: _Core[S, I], entries: List[String], now: StoreTime
) raises JobStoreError -> List[JobId]:
    """Deletes, in one transaction at the versions read, the allocations
    `entries` point at that are collectable at `now`, and returns their jobs'
    ids; with none, or when the transaction loses to a change of one of its
    rows, it commits nothing and returns none."""
    var due = List[JobId]()
    var txn = Txn()
    var rows = rows_of(core, entries)
    for i in range(len(rows)):
        var key = rows[i].key.copy()
        # A row this build cannot read is not known to be freed: it is kept.
        var allocation = Optional[AllocationRecord]()
        try:
            allocation = Optional[AllocationRecord](
                allocation_at(key, rows[i].row.value)
            )
        except:
            continue
        if collectable(allocation.value(), core.allocation_retention, now):
            txn = delete_allocation(
                txn^, allocation.value(), rows[i].row.version
            )
            due.append(allocation.value().job.copy())
    if len(due) == 0:
        return List[JobId]()
    if write(core, txn^).is_err():
        return List[JobId]()
    return due^


def _orphans_said[S: Store, I: IdSource](core: _Core[S, I], orphans: Int):
    """Logs, when the tick's search deleted `orphans` attempt rows whose job's
    row is gone, one line with their count."""
    if orphans > 0:
        var fields = List[LogField]()
        fields.append(LogField(String("orphans"), String(orphans)))
        core.say_fields(
            LogLevel.Info,
            String("attempt rows whose job's row is gone deleted"),
            fields,
        )


def raise_said_again[S: Store, I: IdSource](core: _Core[S, I], again: Int):
    """Logs, when the boot's raise read `again` rows again, one line saying so
    with their count. For the store."""
    if again > 0:
        var fields = List[LogField]()
        fields.append(LogField(String("again"), String(again)))
        core.say_fields(
            LogLevel.Info,
            String(
                "the boot's raise read again the rows another server changed"
                " before its commit"
            ),
            fields,
        )
