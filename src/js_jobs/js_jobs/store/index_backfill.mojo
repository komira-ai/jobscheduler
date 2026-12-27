# =============================================================================
# index_backfill.mojo: the backfill that makes the index spaces agree with the
# tables when a job store opens, and the work of the tick's pass over the
# tables.
#
# The port of the second part of crates/js-jobs/src/store/index.rs (`row_entries`,
# `Fix`, `LIVE`, `is_live`, `backfill_indexes`, `backfill_live`, `mend_rows`,
# `mend_entries`, `apply_fixes`, `fix_again`, `wanted_entries`,
# `stored_entries`, `index_by_scan`, `index_entries`). The entries, the moves
# and the indexed reads are in `index.mojo`.
#
# Differences from the Rust code:
#   - `BTreeMap`/`BTreeSet` are `OrderedMap`/`OrderedSet`; the union of two
#     sorted key lists is a merge.
#   - `row_entries` takes the core: a row's decode is counted as every decode of
#     a job row is (`decode_job_counted`), and any error (a row this build
#     cannot read, or one under the wrong key) makes the `unread` entry, as in
#     Rust, where `job_at` and `allocation_at` are tried and their error
#     dropped. The key check of `same_key` is written here.
#   - `index_by_scan` and `index_entries` (test support in Rust) are plain
#     functions.
#   - `LIVE` is a function, `live_spaces()`.
# =============================================================================

from js_state import Cond, Entry, Store, Txn, Version, Versioned

from .._ordered import OrderedMap, OrderedSet
from ..codec.alloc_row import decode_allocation
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import (
    ACTIVE,
    ALLOCATION,
    INDEX,
    JOB,
    ON_HOST,
    QUEUED,
    UNREAD_ALLOCATION,
    UNREAD_JOB,
    allocation as allocation_key,
    job as job_key,
    unread as unread_key,
)
from ._io import decode_job_counted, get_row, scan_prefix
from .core import _Core
from .index import (
    Backfill,
    IndexSpan,
    allocation_entries,
    entries,
    entries_minus,
    job_entries,
    moved,
    row_of,
    rows_at,
    said_again,
)
from .written_write import write_each


def live_spaces() -> List[String]:
    """The spaces of the live rows, in key order: what `backfill_live` reads.
    Each holds an entry for a job that has not ended, an allocation that is not
    freed, or a row this build cannot read, so none grows with the jobs that
    ran."""
    return [
        String(ON_HOST),
        String(UNREAD_ALLOCATION),
        String(ACTIVE),
        String(QUEUED),
        String(UNREAD_JOB),
    ]


def is_live(entry: String) -> Bool:
    """Whether `entry` is in one of the live spaces."""
    var spaces = live_spaces()
    for i in range(len(spaces)):
        if entry.startswith(spaces[i]):
            return True
    return False


def row_entries[
    S: Store, I: IdSource
](core: _Core[S, I], key: String, value: List[UInt8]) -> OrderedSet[String]:
    """The entries the row `value` at `key` (of the job table or the
    allocation table) calls for: one `unread` entry for a row this build cannot
    read. For the store."""
    if key.startswith(String(JOB)):
        try:
            var job = decode_job_counted(core, value)
            if job_key(job.id) == key:
                return job_entries(job)
        except:
            pass
    else:
        try:
            var allocation = decode_allocation(value)
            if allocation_key(allocation.job) == key:
                return allocation_entries(allocation)
        except:
            pass
    var out = OrderedSet[String]()
    var unread = unread_key(key)
    if unread:
        _ = out.insert(unread.take())
    return out^


struct Fix(Copyable, Movable):
    """One row's fix of a backfill: the entries to move from `before` to
    `after`, on `cond`, the row's version as read (or absent)."""

    # The row's key.
    var row: String
    # The row's version as read, or its absence.
    var cond: Cond
    # The entries the spaces hold.
    var before: OrderedSet[String]
    # The entries the row calls for.
    var after: OrderedSet[String]

    def __init__(
        out self,
        var row: String,
        cond: Cond,
        var before: OrderedSet[String],
        var after: OrderedSet[String],
    ):
        self.row = row^
        self.cond = cond
        self.before = before^
        self.after = after^

    def txn(self) -> Txn:
        """The row's transaction: the check of the row on `cond`, and the
        entries moved."""
        return moved(
            Txn().check(self.row.copy(), self.cond), self.before, self.after
        )


struct _Wanted(Copyable, Movable):
    """A row's version and the entries it calls for."""

    var version: Version
    var entries: OrderedSet[String]

    def __init__(out self, version: Version, var entries: OrderedSet[String]):
        self.version = version
        self.entries = entries^


def _union_keys(a: List[String], b: List[String]) -> List[String]:
    """The keys of two ascending lists, ascending, each once."""
    var out = List[String]()
    var i = 0
    var j = 0
    while i < len(a) or j < len(b):
        if j >= len(b) or (i < len(a) and a[i] < b[j]):
            out.append(a[i].copy())
            i += 1
        elif i >= len(a) or b[j] < a[i]:
            out.append(b[j].copy())
            j += 1
        else:
            out.append(a[i].copy())
            i += 1
            j += 1
    return out^


def _add_entry(
    mut stored: OrderedMap[String, OrderedSet[String]],
    var row: String,
    var entry: String,
):
    """Adds `entry` to the entries of `row`."""
    var held = stored.get(row)
    var set = OrderedSet[String]()
    if held:
        set = held.take()
    _ = set.insert(entry^)
    _ = stored.insert(row^, set^)


def _versions_of(rows: List[Entry]) -> OrderedMap[String, Versioned]:
    """The rows by key."""
    var out = OrderedMap[String, Versioned]()
    for i in range(len(rows)):
        _ = out.insert(rows[i].key.copy(), rows[i].row.copy())
    return out^


def wanted_entries[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedMap[String, _Wanted]:
    """Every job and allocation row with its version and the entries it calls
    for, read by a scan of both tables: the reference the index spaces must
    agree with. For the store."""
    var jobs = scan_prefix(core, String(JOB))
    var allocations = scan_prefix(core, String(ALLOCATION))
    var wanted = OrderedMap[String, _Wanted]()
    # The allocation table sorts first: inserting in key order keeps each insert
    # at the end.
    for i in range(len(allocations)):
        var key = allocations[i].key.copy()
        var entries = row_entries(core, key, allocations[i].row.value)
        _ = wanted.insert(key^, _Wanted(allocations[i].row.version, entries^))
    for i in range(len(jobs)):
        var key = jobs[i].key.copy()
        var entries = row_entries(core, key, jobs[i].row.value)
        _ = wanted.insert(key^, _Wanted(jobs[i].row.version, entries^))
    return wanted^


def stored_entries[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedMap[
    String, OrderedSet[String]
]:
    """Every entry of the spaces this build names, by the row it points at.
    For the store."""
    var stored = OrderedMap[String, OrderedSet[String]]()
    var all = scan_prefix(core, String(INDEX))
    for i in range(len(all)):
        var row = row_of(all[i].key)
        if row:
            _add_entry(stored, row.take(), all[i].key.copy())
    return stored^


# -- the backfills --------------------------------------------------------------------


def backfill_indexes[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Backfill:
    """Makes the index spaces agree with the tables: reads every job and
    allocation row, then every entry, and for each row whose entries differ
    from those it calls for, deletes the entries it does not call for and puts
    those it does, in a transaction of that row's own with the row's version as
    its precondition (absent for entries whose row is gone), many rows to a
    store batch. A row this build cannot read calls for one `unread` entry. An
    entry of a space this build does not name is left as it is. A second
    backfill with nothing written in between changes nothing and commits
    nothing. A row another writer changed while it ran is read again and
    decided again; when rows were read again it logs one line with their
    count.

    Raises `JobStoreError.store`, and `node_moved` on a guarded view whose node
    row moved. For the store."""
    var wanted = wanted_entries(core)
    var stored = stored_entries(core)
    var rows = _union_keys(wanted.keys(), stored.keys())
    var due = List[Fix]()
    for i in range(len(rows)):
        var row = rows[i].copy()
        var cond = Cond.absent()
        var want = OrderedSet[String]()
        var found = wanted.get(row)
        if found:
            var read = found.take()
            cond = Cond.version(read.version)
            want = read.entries.copy()
        var have = OrderedSet[String]()
        var held = stored.get(row)
        if held:
            have = held.take()
        if not (want == have):
            due.append(Fix(row^, cond, have^, want^))
    return apply_fixes(core, due^)


def backfill_live[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Backfill:
    """The backfill of the live spaces, which every open runs: the entries of
    the spaces of live rows (`idx/job/active/`, `idx/job/queued/`,
    `idx/job/unread/`, `idx/alloc/host/`, `idx/alloc/unread/`), and the rows
    they name, read by key; each row whose live entries differ from those it
    calls for has them moved as `backfill_indexes` moves them, with the entry it
    calls for in another space (a job's retention end, an allocation's free) put
    beside them. It reads no row that has no live entry.

    Raises `JobStoreError.store`, and `node_moved` on a guarded view whose node
    row moved. For the store."""
    var stored = OrderedMap[String, OrderedSet[String]]()
    var spaces = live_spaces()
    for i in range(len(spaces)):
        var found = entries(core, IndexSpan.all(spaces[i]))
        for j in range(len(found)):
            var row = row_of(found[j])
            if row:
                _add_entry(stored, row.take(), found[j].copy())
    var named = stored.keys()
    var rows = _versions_of(rows_at(core, named))
    var due = List[Fix]()
    for i in range(len(named)):
        var row = named[i].copy()
        var kept = stored.get(row)
        var have = kept.take()
        var cond = Cond.absent()
        var want = OrderedSet[String]()
        var read = rows.get(row)
        if read:
            var found = read.take()
            cond = Cond.version(found.version)
            want = row_entries(core, row, found.value)
        var live = List[String]()
        var wanted_keys = want.keys()
        for j in range(len(wanted_keys)):
            if is_live(wanted_keys[j]):
                live.append(wanted_keys[j].copy())
        if not (live == have.keys()):
            due.append(Fix(row^, cond, have^, want^))
    return apply_fixes(core, due^)


def mend_rows[
    S: Store, I: IdSource
](core: _Core[S, I], rows: List[Entry]) raises JobStoreError:
    """The full backfill's work on one page of `rows` of the job or allocation
    table, as the tick's pass over the tables runs it a page at a time: for
    each row, the entries it calls for that are not there are put, in a
    transaction of the row's own at the version read. An entry no row calls for
    is the work of `mend_entries`. For the store."""
    var wanted = List[_Wanted]()
    var keys = List[String]()
    var all = OrderedSet[String]()
    for i in range(len(rows)):
        var want = row_entries(core, rows[i].key, rows[i].row.value)
        var found = want.keys()
        for j in range(len(found)):
            _ = all.insert(found[j].copy())
        wanted.append(_Wanted(rows[i].row.version, want^))
        keys.append(rows[i].key.copy())
    var present = OrderedSet[String]()
    var there = rows_at(core, all.keys())
    for i in range(len(there)):
        _ = present.insert(there[i].key.copy())
    var due = List[Fix]()
    for i in range(len(wanted)):
        var have = OrderedSet[String]()
        var want_keys = wanted[i].entries.keys()
        for j in range(len(want_keys)):
            if present.contains(want_keys[j]):
                _ = have.insert(want_keys[j].copy())
        if not (have == wanted[i].entries):
            due.append(
                Fix(
                    keys[i].copy(),
                    Cond.version(wanted[i].version),
                    have^,
                    wanted[i].entries.copy(),
                )
            )
    _ = apply_fixes(core, due^)


def mend_entries[
    S: Store, I: IdSource
](core: _Core[S, I], entries: List[String]) raises JobStoreError:
    """The full backfill's work on one page of `entries` of the index spaces,
    as the tick's pass runs it: each entry whose row is gone, or does not call
    for it, is deleted, in a transaction of the row's own at the version read
    (absent for a row gone). An entry of a space this build does not name is
    left as it is. For the store."""
    var named = OrderedMap[String, OrderedSet[String]]()
    for i in range(len(entries)):
        var row = row_of(entries[i])
        if row:
            _add_entry(named, row.take(), entries[i].copy())
    var keys = named.keys()
    var rows = _versions_of(rows_at(core, keys))
    var due = List[Fix]()
    for i in range(len(keys)):
        var row = keys[i].copy()
        var kept = named.get(row)
        var held = kept.take()
        var cond = Cond.absent()
        var want = OrderedSet[String]()
        var read = rows.get(row)
        if read:
            var found = read.take()
            cond = Cond.version(found.version)
            want = row_entries(core, row, found.value)
        var stale = entries_minus(held, want)
        if len(stale) > 0:
            var before = OrderedSet[String]()
            for j in range(len(stale)):
                _ = before.insert(stale[j].copy())
            due.append(Fix(row^, cond, before^, OrderedSet[String]()))
    _ = apply_fixes(core, due^)


def apply_fixes[
    S: Store, I: IdSource
](core: _Core[S, I], var due: List[Fix]) raises JobStoreError -> Backfill:
    """Commits the fixes of `due`, each in a transaction of its own, many to a
    store batch; a fix that loses is decided again on its row as it is then
    (`backfill_indexes`). For the store."""
    var done = Backfill(0, 0)
    var again = 0
    while len(due) > 0:
        var txns = List[Txn]()
        for i in range(len(due)):
            txns.append(due[i].txn())
        var held = write_each(core, txns^)
        var lost = List[Fix]()
        var n = len(due)
        if len(held) < n:
            n = len(held)
        for i in range(n):
            if held[i]:
                done.added += len(entries_minus(due[i].after, due[i].before))
                done.removed += len(entries_minus(due[i].before, due[i].after))
            else:
                lost.append(due[i].copy())
        again += len(lost)
        due = List[Fix]()
        for i in range(len(lost)):
            due.append(fix_again(core, lost[i]))
    said_again(core, again)
    return done^


def fix_again[
    S: Store, I: IdSource
](core: _Core[S, I], fix: Fix) raises JobStoreError -> Fix:
    """The fix of the row of `fix`, whose transaction lost, decided again on the
    row as it is now: every entry the backfill knows of that the row does not
    call for deleted and every one it calls for put, at the version read now
    (absent for a row gone). For the store."""
    var row = get_row(core, fix.row)
    var cond = Cond.absent()
    var after = OrderedSet[String]()
    if row:
        var found = row.take()
        cond = Cond.version(found.version)
        after = row_entries(core, fix.row, found.value)
    var known = fix.before.copy()
    var added = fix.after.keys()
    for i in range(len(added)):
        _ = known.insert(added[i].copy())
    var before = OrderedSet[String]()
    var all = known.keys()
    for i in range(len(all)):
        if not after.contains(all[i]):
            _ = before.insert(all[i].copy())
    return Fix(fix.row.copy(), cond, before^, after^)


def index_by_scan[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedSet[String]:
    """The entries the job and allocation rows call for, by a full scan of both
    tables: the reference an index check compares `index_entries` with. For
    tests; the store's reads never scan a table."""
    var wanted = wanted_entries(core)
    var out = OrderedSet[String]()
    var values = wanted.values()
    for i in range(len(values)):
        var found = values[i].entries.keys()
        for j in range(len(found)):
            _ = out.insert(found[j].copy())
    return out^


def index_entries[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> OrderedSet[String]:
    """Every entry the index spaces this build names hold. For tests."""
    var stored = stored_entries(core)
    var out = OrderedSet[String]()
    var values = stored.values()
    for i in range(len(values)):
        var found = values[i].keys()
        for j in range(len(found)):
            _ = out.insert(found[j].copy())
    return out^
