# =============================================================================
# ended_history.mojo: the ended-allocation rows over a state store: written once
# per allocation, read back in time order, listed a page at a time, and pruned.
#
# The port of `EndedHistory` of crates/js-usage/src/history.rs and of the page of
# crates/js-usage/src/history/page.rs. A row is returned only if it decodes and its
# key is the one its own end and id give; any other row under the prefix is
# skipped and counted. `range` reads a window of ends, `page` one page of a
# listing that comes back for the next, after a cursor (`EndedKey`) and with host
# and allocation filters. `prune` and `prune_page` delete the rows past the
# retention window with their index entries.
#
# Differences from the Rust code:
# - `EndedHistory[S: Store]` holds the store behind an `ArcPointer`.
# - A limit is an `Int` that reads as 1 when below 1 (Rust's `NonZeroUsize`).
# - `put` answers whether it wrote; a store failure is a raised `UsageError`.
# =============================================================================

from std.memory import ArcPointer

from js_state import Bound, Cond, Entry, ResumeToken, ScanRange, Store, Txn

from ._io import commit, commit_batch, scan_range
from ._text import zero_padded
from .error import UsageError
from .history import (
    ENDED_ID_PREFIX,
    ENDED_PREFIX,
    END_DIGITS,
    EndedKey,
    EndedPage,
    EndedQuery,
    EndedRead,
    EndedRow,
    Pruned,
    ended_key,
)
from .history_row import decode, ended_writes

# Rows per page of a scan.
comptime _PAGE: Int = 256


def _prune_upper(now_ms: UInt64, retention_ms: UInt64) -> String:
    """The first key past the rows a prune at `now_ms` keeping `retention_ms`
    deletes: every key of an end before the cutoff sorts before it, and every key
    of an end at the cutoff or later after it."""
    var cutoff = UInt64(0)
    if now_ms > retention_ms:
        cutoff = now_ms - retention_ms
    return ENDED_PREFIX + zero_padded(cutoff, END_DIGITS) + "/"


def _at_least_one(limit: Int) -> Int:
    """`limit`, or 1 when it is below 1."""
    if limit < 1:
        return 1
    return limit


def _readable(entry: Entry) -> Optional[EndedRow]:
    """The row held under `entry`'s key, when it decodes and its key is the one
    its own end and id give."""
    try:
        var row = decode(entry.row.value)
        if ended_key(row.actual_end, row.id) == entry.key:
            return Optional[EndedRow](row^)
    except:
        pass
    return Optional[EndedRow]()


struct EndedHistory[S: Store](Movable):
    """The ended-allocation rows, over a state store."""

    var _store: ArcPointer[Self.S]

    def __init__(out self, var store: ArcPointer[Self.S]):
        """The rows kept in `store`."""
        self._store = store^

    def put(self, row: EndedRow) raises UsageError -> Bool:
        """Writes `row` and its index entry unless the allocation is recorded
        already (under any end); whether it wrote. A row written again, a retry
        after a write whose answer was lost or a second stop of the same
        allocation, changes nothing. Raises `UsageError` of kind store when the
        store fails; nothing is written."""
        var writes = ended_writes(row)
        var txn = Txn()
        for i in range(len(writes)):
            txn = txn^.put(writes[i].key.copy(), writes[i].value.copy(), Cond.absent())
        return commit(self._store, txn^).is_ok()

    def range(
        self, from_ms: UInt64, to_ms: UInt64, limit: Int
    ) raises UsageError -> EndedRead:
        """At most `limit` rows of the allocations that ended from `from_ms` to
        `to_ms`, both included, oldest end first (rows of one end in id order). A
        row this build does not read, or whose key is not the one its end and id
        give, is skipped and counted, and does not count towards `limit`. Raises
        `UsageError` of kind store when the store fails."""
        var most = _at_least_one(limit)
        var rowset = EndedRead(rows=List[EndedRow](), skipped=0)
        # A `from_ms` after `to_ms` gives bounds that cross, which scan nothing.
        var lower = ENDED_PREFIX + zero_padded(from_ms, END_DIGITS) + "/"
        # Every key of an end at `to_ms` sorts before this one, since `/` sorts
        # before `0`, and every key of a later end after it.
        var upper = ENDED_PREFIX + zero_padded(to_ms, END_DIGITS) + "0"
        var token = Optional[ResumeToken]()
        while True:
            var scan = (
                ScanRange.new(ENDED_PREFIX, _PAGE)
                .with_lower(Bound.included(lower))
                .with_upper(Bound.excluded(upper))
            )
            if token:
                scan = scan.resume(token.value())
            var page = scan_range(self._store, scan)
            for i in range(len(page.rows)):
                var row = _readable(page.rows[i])
                if row:
                    rowset.rows.append(row.value().copy())
                else:
                    rowset.skipped += 1
            if page.resume and len(rowset.rows) < most:
                token = page.resume.copy()
            else:
                break
        while len(rowset.rows) > most:
            _ = rowset.rows.pop()
        return rowset^

    def page(self, query: EndedQuery) raises UsageError -> EndedPage:
        """At most `query.limit` rows that `query` matches, after `query.after`,
        oldest end first, and the cursor of the next page when a matching row
        follows them. A row this build does not read, or whose key is not the one
        its end and id give, is left out and does not count towards the limit. It
        writes nothing. Raises `UsageError` of kind store when the store fails."""
        var floor = ENDED_PREFIX + zero_padded(query.from_ms, END_DIGITS) + "/"
        # A cursor before the window's start reads from the start: a key of an end
        # at `from_ms` sorts after `floor`, since `/` sorts before every id byte.
        var lower = Bound.included(floor)
        if query.after:
            var after = query.after.value().key()
            if after >= floor:
                lower = Bound.excluded(after)
        # Every key of an end before `before_ms` sorts before this one, and every
        # key of an end at `before_ms` or later after it.
        var upper = Bound.unbounded()
        if query.before_ms:
            upper = Bound.excluded(
                ENDED_PREFIX
                + zero_padded(query.before_ms.value(), END_DIGITS)
                + "/"
            )
        var limit = _at_least_one(query.limit)
        var rows = List[EndedRow]()
        var token = Optional[ResumeToken]()
        while True:
            var scan = (
                ScanRange.new(ENDED_PREFIX, _PAGE)
                .with_lower(lower.copy())
                .with_upper(upper.copy())
            )
            if token:
                scan = scan.resume(token.value())
            var page = scan_range(self._store, scan)
            for i in range(len(page.rows)):
                var row = _readable(page.rows[i])
                if row and query.wants(row.value()):
                    rows.append(row.value().copy())
            # One row past the limit says whether a next page has anything on it.
            if page.resume and len(rows) <= limit:
                token = page.resume.copy()
            else:
                break
        var more = len(rows) > limit
        while len(rows) > limit:
            _ = rows.pop()
        var next = Optional[EndedKey]()
        if more:
            next = Optional[EndedKey](EndedKey.of(rows[len(rows) - 1]))
        return EndedPage(rows=rows^, next=next^)

    def prune(
        self, now_ms: UInt64, retention_ms: UInt64
    ) raises UsageError -> UInt64:
        """Deletes every row of an allocation that ended before `now_ms` less
        `retention_ms`, with its index entry; a row that ended exactly then is
        kept. Run it from the daily prune. How many rows it deleted; a row
        rewritten between the scan and its delete is left, with its index entry,
        for the next prune. Raises `UsageError` of kind store when a scan or a
        delete fails; rows already deleted stay so."""
        var upper = _prune_upper(now_ms, retention_ms)
        var deleted = UInt64(0)
        var token = Optional[ResumeToken]()
        while True:
            var scan = ScanRange.new(ENDED_PREFIX, _PAGE).with_upper(
                Bound.excluded(upper)
            )
            if token:
                scan = scan.resume(token.value())
            var page = scan_range(self._store, scan)
            deleted += self._delete_rows(page.rows)
            if page.resume:
                token = page.resume.copy()
            else:
                return deleted

    def prune_page(
        self, now_ms: UInt64, retention_ms: UInt64, limit: Int
    ) raises UsageError -> Pruned:
        """Deletes the oldest of the rows `prune` deletes: at most `limit` rows
        of allocations that ended before `now_ms` less `retention_ms`, oldest end
        first, each with its index entry, in one store batch, which a store
        commits as one transaction. It is one page of the prune, for a caller
        that spreads a prune over many calls (a tick). Each row is deleted at the
        version read, so a row rewritten between the read and the delete is kept
        for a later call. Raises `UsageError` of kind store when the scan or the
        batch fails; nothing of the page is deleted."""
        var upper = _prune_upper(now_ms, retention_ms)
        var scan = ScanRange.new(ENDED_PREFIX, _at_least_one(limit)).with_upper(
            Bound.excluded(upper)
        )
        var page = scan_range(self._store, scan)
        var more = Bool(page.resume)
        var deleted = self._delete_rows(page.rows)
        return Pruned(deleted=deleted, more=more)

    def _delete_rows(self, rows: List[Entry]) raises UsageError -> UInt64:
        """Deletes `rows` of the ended prefix, each with its index entry, in one
        batch of one transaction per row, each judged on its own version; how many
        it deleted."""
        var txns = List[Txn]()
        for i in range(len(rows)):
            # The id is the last component of the row's key.
            var bytes = rows[i].key.as_bytes()
            var start = 0
            for b in range(len(bytes)):
                if bytes[b] == 0x2F:
                    start = b + 1
            var id = String(rows[i].key[byte=start:])
            txns.append(
                Txn()
                .delete(ENDED_ID_PREFIX + id, Cond.any())
                .delete(rows[i].key.copy(), Cond.version(rows[i].row.version))
            )
        if len(txns) == 0:
            return 0
        var done = commit_batch(self._store, txns^)
        var count = UInt64(0)
        for i in range(len(done)):
            if done[i].is_ok():
                count += 1
        return count
