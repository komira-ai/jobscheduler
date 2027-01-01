# =============================================================================
# placer_seen.mojo: what a pass reads of the job table and the hosts, and the follow of the table's changes.
#
# The port of crates/js-sched-placer/src/jobs_seen.rs (`impl SchedPlacer`):
# `seen_now`, `tables`, `follow`, `tables_changed`, `count_tables_changed`,
# `count_reshaped` and `note_inserted`. `place_jobs_if_changed`, `taken` and
# `pass_seen` are in placer_passes.mojo.
#
# A pass reads the job tables again only after a write of the job store, and then
# only the rows that changed, from the store's feed, and not for a job a submit of
# this server just recorded, which is added to them instead (`note_inserted`),
# unless a pass holds them at that moment.
#
# Differences from Rust:
#
#   - Free functions that take the placer first. `tables_of` is Rust's `tables`.
#   - `tables_of` answers a copy of the tables where Rust answers an `Arc`: a pass
#     holds the copy it took, and `note_inserted` and `follow` change the kept
#     tables (`Kept.make_mut` puts an own copy in place of them).
#   - `follow` takes the revision the tables follow (`Revision`).
#   - The lock of the kept tables is `PlacerCell.tables_lock`, held (with the guard's
#     care to let it go on every path) while the tables are read; `note_inserted`
#     tries it and answers `False` at once when a pass holds it. Rust's `lock_if_free`
#     is that try; it has no poisoned case here (a spin lock has no poisoning).
#   - The counts are fields of the cell under its leaf lock.
# =============================================================================

from clock import Clock
from js_jobs import IdSource, JobRecord, JobStore, JobStoreError, MarkRecord, Written
from js_jobs.store.jobs import Inserted
from js_sched.ordered import OrderedMap
from js_state import Revision, Store
from js_types import HostId, Timestamp

from .pass_sinks import JobHosts, PassMetrics, TablesFrom
from .placer import SchedPlacer
from .seen import Kept, Seen, Tables, _queue_point, cordons_from


def seen_now[C: Clock & Copyable](placer: SchedPlacer[C], tables: UInt64, hosts: JobHosts) -> Seen:
    """What a pass reads now of `hosts` and the tables numbered `tables` (`seen_now`): the engine is told of the calls kept for it first, so the count of its changes holds them."""
    var `guard` = placer.engine()
    `guard`.release()
    ref cell = placer.cell[]
    cell.leaf.lock()
    var reshaped = cell.tables_reshaped
    cell.leaf.unlock()
    return Seen(
        tables,
        reshaped,
        placer.engine_changes(),
        hosts.open.copy(),
        hosts.hello.copy(),
        hosts.tainted.copy(),
        hosts.whole.copy(),
    )


def tables_of[
    C: Clock & Copyable, S: Store, I: IdSource, M: PassMetrics
](placer: SchedPlacer[C], mut jobs: JobStore[S, I], metrics: M) raises JobStoreError -> Tuple[Tables, UInt64]:
    """The job tables, read or followed from the last read, and their number (`tables`): with how many changes of what they hold the placer has counted. Those the last pass read when no write of the job store came since but the jobs this server's submits recorded and added to them (`note_inserted`); otherwise, when they were read from `jobs` itself, those brought up to date from the store's feed, when it tells what changed since; and otherwise read now, with the cordons the store holds. Where they came from is told to `metrics`. A read in full, a job added, and changes that changed what the tables hold each count; tables kept, or brought up to date by changes of no row they hold, do not. A failed read keeps nothing."""
    # The head first: a commit to a job table after it moves the reading below,
    # so tables kept at that reading hold every such commit at or below the head.
    var head = jobs.feed_head()
    var written = jobs.written()
    ref cell = placer.cell[]
    cell.tables_lock.lock()
    try:
        var out = _tables_locked(placer, jobs, metrics, head, written)
        cell.tables_lock.unlock()
        return out^
    except error:
        cell.tables_lock.unlock()
        raise error.copy()


def _tables_locked[
    C: Clock & Copyable, S: Store, I: IdSource, M: PassMetrics
](
    placer: SchedPlacer[C],
    mut jobs: JobStore[S, I],
    metrics: M,
    head: Optional[Revision],
    written: Written,
) raises JobStoreError -> Tuple[Tables, UInt64]:
    """`tables_of` with the tables' lock held."""
    ref cell = placer.cell[]
    if cell.tables and cell.tables.value().at == written:
        # No commit to a job table came since they were read, so they follow the
        # head now: the commits since that changed no table (the hosts' node
        # rows) are not read again.
        ref read = cell.tables.value()
        if read.head:
            read.head = head.copy()
        var added = read.added
        read.added = False
        if added:
            metrics.job_tables(TablesFrom.Submitted)
        else:
            metrics.job_tables(TablesFrom.Kept)
        return (read.tables[].copy(), tables_changed(placer))
    if cell.tables and cell.tables.value().at.same_job_store(written) and cell.tables.value().head:
        var after = cell.tables.value().head.value()
        var followed: Int
        var now = placer.timestamp()
        try:
            followed = follow(jobs, cell.tables.value(), after, now)
        except error:
            cell.tables = Optional[Kept]()
            raise error.copy()
        if followed >= 0:
            if followed == 2:
                _ = count_reshaped(placer)
            elif followed == 1:
                _ = count_tables_changed(placer)
            ref read = cell.tables.value()
            read.at = written.copy()
            read.added = False
            metrics.job_tables(TablesFrom.Changed)
            return (read.tables[].copy(), tables_changed(placer))
    cell.tables = Optional[Kept]()
    var tables = Tables()
    tables.live = jobs.live_allocations()
    tables.queued = jobs.queued()
    tables.marks = jobs.marks()
    tables.cordons = cordons_from(jobs.cordons(), placer.timestamp())
    metrics.job_tables(TablesFrom.Store)
    var out = tables.copy()
    cell.tables = Optional[Kept](Kept(written.copy(), head.copy(), tables^, False))
    return (out^, count_reshaped(placer))


def follow[
    S: Store, I: IdSource
](mut jobs: JobStore[S, I], mut read: Kept, after: Revision, now: Timestamp) raises JobStoreError -> Int:
    """Brings `read`, the tables kept at the store's head `after`, up to date with the changes the store's feed tells since (`JobStore.table_changes`), the marks and the cordons read again when one of theirs changed; Answers -1 when the feed could not tell (`read` is left as it was, to be read in full), else 0 when what they hold did not change, 1 when a job was added or changed what they hold, and 2 when the change reshaped them; the caller counts it."""
    var found = jobs.table_changes(after)
    if not found:
        return -1
    var changes = found.take()
    var marks = Optional[List[MarkRecord]]()
    if changes.marks:
        marks = Optional[List[MarkRecord]](jobs.marks())
    var cordons = Optional[OrderedMap[HostId, Timestamp]]()
    if changes.cordons:
        cordons = Optional[OrderedMap[HostId, Timestamp]](cordons_from(jobs.cordons(), now))
    var head = changes.head
    read.make_mut()
    var applied = read.tables[].apply(changes, marks^, cordons^)
    var out = 0
    if applied.reshaped:
        out = 2
    elif applied.added:
        out = 1
    read.head = Optional[Revision](head)
    return out


def tables_changed[C: Clock & Copyable](placer: SchedPlacer[C]) -> UInt64:
    """How many times the tables changed: how many changes of what the job tables hold the placer has counted (`tables_changed`)."""
    ref cell = placer.cell[]
    cell.leaf.lock()
    var out = cell.tables_changed
    cell.leaf.unlock()
    return out


def count_tables_changed[C: Clock & Copyable](placer: SchedPlacer[C]) -> UInt64:
    """Counts one change of what the job tables hold and answers the count with it (`count_tables_changed`)."""
    ref cell = placer.cell[]
    cell.leaf.lock()
    var out = _bump_changed(cell.tables_changed)
    cell.tables_changed = out
    cell.leaf.unlock()
    return out


def count_reshaped[C: Clock & Copyable](placer: SchedPlacer[C]) -> UInt64:
    """Counts one change of what the job tables hold other than a job newly queued and answers the count of every change with it (`count_reshaped`)."""
    ref cell = placer.cell[]
    cell.leaf.lock()
    cell.tables_reshaped += 1
    var out = _bump_changed(cell.tables_changed)
    cell.tables_changed = out
    cell.leaf.unlock()
    return out


def _bump_changed(count: UInt64) -> UInt64:
    """`count` plus one, saturating."""
    if count == UInt64.MAX:
        return count
    return count + 1


def note_inserted[C: Clock & Copyable](placer: SchedPlacer[C], inserted: Inserted) -> Bool:
    """Adds the job a submit of this server just recorded, `inserted`, to the job tables the last pass read, when the commit that recorded it is the only write of the job store since they were read: the next pass then takes them without reading the four tables again (`TablesFrom.Submitted`). Otherwise, and for a job the call did not record, nothing changes, and the next pass reads them as any write makes it. Whether the job was added; an added job counts as a change of what the tables hold.

    A job is added once, in queue order: the tables may have been read after the commit landed and hold it already. The store's head the tables follow is left as it was, so the feed tells the commit again, which changes nothing then.

    It never waits: while a pass holds the tables (it reads them again, which takes as long as the four reads do), nothing is added and the answer is `False`, so a submit that calls it answers without waiting for the pass (`note_inserted`)."""
    ref cell = placer.cell[]
    if not cell.tables_lock.try_lock():
        return False
    if not cell.tables:
        cell.tables_lock.unlock()
        return False
    ref read = cell.tables.value()
    if not inserted.step:
        cell.tables_lock.unlock()
        return False
    var after = inserted.step.value().after(read.at)
    if not after:
        cell.tables_lock.unlock()
        return False
    read.make_mut()
    var kept = List[JobRecord]()
    for other in read.tables[].queued:
        if other.id != inserted.record.id:
            kept.append(other.copy())
    var at = _queue_point(kept, inserted.record)
    kept.insert(at, inserted.record.copy())
    read.tables[].queued = kept^
    read.at = after.take()
    read.added = True
    cell.tables_lock.unlock()
    _ = count_tables_changed(placer)
    return True
