# =============================================================================
# index.mojo: the job store's secondary key spaces (`idx/`): which entries a row
# calls for, the operations that move a row's entries in the transaction that
# writes the row, and the indexed reads.
#
# The port of the first part of crates/js-jobs/src/store/index.rs (`Backfill`,
# `job_entries`, `allocation_entries`, `moved`, `put_job`, `put_allocation`,
# `delete_job`, `delete_allocation`, `said_again`, `Span`, `row_of`,
# `entry_page`, `entries`, `rows_of`, `rows_at`, `indexed_rows`). The backfill
# (`Fix`, `backfill_indexes`, `backfill_live`, `mend_rows`, `mend_entries`,
# `apply_fixes`, `fix_again`, `index_by_scan`, `index_entries`) is in
# `index_backfill.mojo`.
#
# An entry is a key with an empty value. Every write of a job or allocation row
# through the job store moves the row's entries in the same transaction, so the
# spaces never disagree with a row the job store wrote. A read through an entry
# reads the row it points at by key and judges that row, not the entry: an
# entry whose row is gone is passed over.
#
# Differences from the Rust code:
#   - `Span` is `IndexSpan` (Mojo's standard library has a `Span` that modules
#     of the package use), and holds its prefix as an owned `String`.
#   - A `BTreeSet<String>` is an `OrderedSet[String]`; `entry_page` answers an
#     `EntryPage` (Rust's `(Vec<String>, Option<ResumeToken>)`); the
#     `NonZeroUsize` limit is an `Int` of at least 1.
#   - `Txn` folds are loops, in the same order (deletes of `before - after`,
#     then puts of `after - before`, each in key order).
#   - `tracing::info!` is `core.say_fields`.
# =============================================================================

from js_state import (
    Bound,
    Cond,
    Entry,
    ResumeToken,
    ScanRange,
    Store,
    StoreTime,
    Txn,
    Version,
)

from .._log import LogField, LogLevel
from .._ordered import OrderedSet
from ..codec.alloc_row import encode_allocation
from ..codec.attempt_fields import encode_attempt_row
from ..codec.job_row import encode_job
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import (
    active as active_key,
    allocation as allocation_key,
    attempt as attempt_key,
    due as due_key,
    freed as freed_key,
    indexed_row,
    job as job_key,
    on_host as on_host_key,
    queued as queued_key,
)
from ..record_rows import AllocationRecord, JobRecord
from ..result import SWEEP_BATCH
from ..states import AllocationStep, JobState
from ._io import get_many, scan_range
from .core import _Core


@fieldwise_init
struct Backfill(Copyable, Movable, Equatable, Writable):
    """What one backfill changed: what its committed transactions put and
    deleted. `Backfill(added=0, removed=0)` is Rust's default."""

    # Entries it put: those a row called for and the spaces did not hold when it
    # read them (for a row another writer changed meanwhile, which it read
    # again, every entry the row calls for).
    var added: Int
    # Entries it deleted: those the spaces held and no row called for when it
    # read them (for a row read again, every entry it knew of that the row no
    # longer calls for).
    var removed: Int

    def __eq__(self, other: Self) -> Bool:
        return self.added == other.added and self.removed == other.removed

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Backfill { added: 1, removed: 0 }`."""
        writer.write(
            "Backfill { added: ", self.added, ", removed: ", self.removed, " }"
        )


# -- what a row calls for -----------------------------------------------------------


def job_entries(job: JobRecord) -> OrderedSet[String]:
    """The entries the job `job` calls for: active while it has not ended, and
    queued too while it is queued; due once it has ended, at its retention end
    (only an ended job has one). An ended row with no retention end (one an
    earlier build wrote) is due at the origin, so every ended job is under
    `keys.DUE`; the sweep never deletes such a row, since it has no end to be
    past. For the store."""
    var out = OrderedSet[String]()
    if job.state.is_ended():
        var end = StoreTime(0)
        if job.retention_ends:
            end = job.retention_ends.value()
        _ = out.insert(due_key(end, job.id))
        return out^
    if job.state == JobState.Queued:
        _ = out.insert(queued_key(job.id))
    _ = out.insert(active_key(job.id))
    return out^


def allocation_entries(allocation: AllocationRecord) -> OrderedSet[String]:
    """The entry the allocation `allocation` calls for: on its host while it is
    live (booked or releasing), and freed, at its free, once it is freed. A
    freed row that holds no free time counts from its booking, as the tick's
    collection does. For the store."""
    var out = OrderedSet[String]()
    if allocation.step == AllocationStep.Freed:
        var at = allocation.created_at
        if allocation.freed_at:
            at = allocation.freed_at.value()
        _ = out.insert(freed_key(at, allocation.job))
    else:
        _ = out.insert(on_host_key(allocation.host, allocation.job))
    return out^


def entries_minus(
    a: OrderedSet[String], b: OrderedSet[String]
) -> List[String]:
    """The entries of `a` that `b` does not hold, in key order (Rust's
    `a.difference(b)`). For the store."""
    var out = List[String]()
    for i in range(len(a)):
        var entry = a.key_at(i)
        if not b.contains(entry):
            out.append(entry^)
    return out^


# -- the operations that move a row's entries ---------------------------------------


def moved(
    var txn: Txn, before: OrderedSet[String], after: OrderedSet[String]
) -> Txn:
    """`txn` with the entries of `before` that `after` does not hold deleted,
    and those of `after` that `before` does not hold put. The row the entries
    belong to carries the transaction's precondition, so the entries take
    none. For the store."""
    var gone = entries_minus(before, after)
    for i in range(len(gone)):
        txn = txn^.delete(gone[i].copy(), Cond.any())
    var fresh = entries_minus(after, before)
    for i in range(len(fresh)):
        txn = txn^.put(fresh[i].copy(), List[UInt8](), Cond.any())
    return txn^


def put_job(
    var txn: Txn,
    before: Optional[JobRecord],
    job: JobRecord,
    cond: Cond,
) raises JobStoreError -> Txn:
    """`txn` with a put of `job` on `cond`, its entries moved from those of
    `before`, the record the put replaces (nothing for a new row), and a put of
    the row of each attempt `job` has ended that `before` had not
    (`keys.attempt`): the rows go in the commit that ends or retries their
    attempts, whatever the key held (a row of an earlier job of the same id).
    For the store."""
    txn = txn^.put(job_key(job.id), encode_job(job), cond)
    var known = UInt64(0)
    if before:
        known = before.value().attempt.ended()
    var history = job.attempt.history()
    var keys = List[String]()
    var rows = List[List[UInt8]]()
    for i in range(len(history)):
        if UInt64(history[i].number) > known:
            keys.append(attempt_key(job.id, history[i].number))
            rows.append(encode_attempt_row(job.id, history[i]))
    for i in range(len(keys)):
        txn = txn^.put(keys[i].copy(), rows[i].copy(), Cond.any())
    var was = OrderedSet[String]()
    if before:
        was = job_entries(before.value())
    return moved(txn^, was, job_entries(job))


def put_allocation(
    var txn: Txn,
    before: Optional[AllocationRecord],
    allocation: AllocationRecord,
    cond: Cond,
) raises JobStoreError -> Txn:
    """`txn` with a put of `allocation` on `cond`, its entries moved from those
    of `before`, the record the put replaces (nothing for a new row). For the
    store."""
    txn = txn^.put(
        allocation_key(allocation.job), encode_allocation(allocation), cond
    )
    var was = OrderedSet[String]()
    if before:
        was = allocation_entries(before.value())
    return moved(txn^, was, allocation_entries(allocation))


def delete_job(var txn: Txn, job: JobRecord, version: Version) -> Txn:
    """`txn` with a delete of `job`'s row at `version`, and of its entries. For
    the store."""
    txn = txn^.delete(job_key(job.id), Cond.version(version))
    return moved(txn^, job_entries(job), OrderedSet[String]())


def delete_allocation(
    var txn: Txn, allocation: AllocationRecord, version: Version
) -> Txn:
    """`txn` with a delete of `allocation`'s row at `version`, and of its
    entries. For the store."""
    txn = txn^.delete(allocation_key(allocation.job), Cond.version(version))
    return moved(txn^, allocation_entries(allocation), OrderedSet[String]())


def said_again[
    S: Store, I: IdSource
](core: _Core[S, I], again: Int):
    """Logs, when the backfill read `again` rows again, one line saying so with
    their count. For the store."""
    if again > 0:
        var fields = List[LogField]()
        fields.append(LogField(name="again", value=String(again)))
        core.say_fields(
            LogLevel.Info,
            "the index backfill read again the rows another server changed"
            " while it ran",
            fields,
        )


# -- the indexed reads --------------------------------------------------------------


struct IndexSpan(Copyable, Movable):
    """One index space to read (Rust's `Span`): its prefix, and the first key
    past the entries wanted when only the earlier part of the space is."""

    # The space's prefix (or a host's part of the on-host space).
    var prefix: String
    # Entries at or past this key are not read.
    var below: Optional[String]

    def __init__(out self, var prefix: String, var below: Optional[String]):
        self.prefix = prefix^
        self.below = below^

    @staticmethod
    def all(prefix: String) -> Self:
        """Every entry under `prefix`."""
        return Self(prefix.copy(), Optional[String]())


@fieldwise_init
struct EntryPage(Copyable, Movable):
    """A page of entries: their keys in key order, and where the next page
    begins (nothing for the last)."""

    # The entries' keys.
    var entries: List[String]
    # Where the next page begins.
    var resume: Optional[ResumeToken]


def row_of(entry: String) -> Optional[String]:
    """The row key of `entry`, whose rows a later build's entry does not name.
    For the store."""
    return indexed_row(entry)


def entry_page[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    span: IndexSpan,
    resume: Optional[ResumeToken],
    limit: Int,
) raises JobStoreError -> EntryPage:
    """A page of at most `limit` entries of `span`, from the start or past
    `resume`, in key order, and where the next page begins. For the store."""
    var scan = ScanRange.new(span.prefix, limit)
    if span.below:
        scan = scan.with_upper(Bound.excluded(span.below.value()))
    if resume:
        scan = scan.resume(resume.value())
    var page = scan_range(core, scan)
    var entries = List[String]()
    for i in range(len(page.rows)):
        entries.append(page.rows[i].key.copy())
    return EntryPage(entries^, page.resume.copy())


def entries[
    S: Store, I: IdSource
](core: _Core[S, I], span: IndexSpan) raises JobStoreError -> List[String]:
    """Every entry of `span`, in key order. For the store."""
    var all = List[String]()
    var resume = Optional[ResumeToken]()
    while True:
        var page = entry_page(core, span, resume, SWEEP_BATCH)
        all.extend(page.entries.copy())
        if page.resume:
            resume = page.resume.copy()
        else:
            return all^


def rows_of[
    S: Store, I: IdSource
](core: _Core[S, I], entries: List[String]) raises JobStoreError -> List[Entry]:
    """The rows `entries` point at, each once, in key order, read by key,
    `SWEEP_BATCH` keys to a read (`Store.get_many`); an entry whose row is gone
    is passed over. For the store."""
    var named = OrderedSet[String]()
    for i in range(len(entries)):
        var row = row_of(entries[i])
        if row:
            _ = named.insert(row.take())
    return rows_at(core, named.keys())


def rows_at[
    S: Store, I: IdSource
](core: _Core[S, I], keys: List[String]) raises JobStoreError -> List[Entry]:
    """The rows of `keys` (sorted, each once) that exist, in key order, read
    `SWEEP_BATCH` keys to a read (`Store.get_many`); a key with no row is
    passed over. For the store."""
    var rows = List[Entry]()
    var start = 0
    while start < len(keys):
        var stop = start + SWEEP_BATCH
        if stop > len(keys):
            stop = len(keys)
        var batch = List[String]()
        for i in range(start, stop):
            batch.append(keys[i].copy())
        rows.extend(get_many(core, batch))
        start = stop
    return rows^


def indexed_rows[
    S: Store, I: IdSource
](core: _Core[S, I], spans: List[IndexSpan]) raises JobStoreError -> List[Entry]:
    """The rows the entries of `spans` point at, each once, in key order: what
    an indexed read judges in place of every row of a table. For the store."""
    var all = List[String]()
    for i in range(len(spans)):
        all.extend(entries(core, spans[i]))
    return rows_of(core, all)
