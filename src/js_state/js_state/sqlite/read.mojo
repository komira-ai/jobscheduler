# =============================================================================
# read.mojo: the read side of the SQLite back end.
#
# The port of crates/js-state/src/sqlite/read.rs.
#
# Queries on a connection of their own, which in WAL mode never wait for the
# writer and never see a transaction that has not committed. `scan_range` is
# C8 on one statement, so the page is read from one WAL snapshot: the statement
# is bounded by the request's span (its bounds clipped to the prefix) and walks
# the primary key in the scan's direction; expired rows are skipped, up to one
# live row past the limit to learn whether a resume token is due. `changes`
# reads the head, the page and the feed's floor in one deferred read
# transaction, which in WAL mode pins the snapshot at its first read.
#
# Differences from the Rust code: komira's driver reads a whole result before
# it returns, so a scan reads every row of its statement and keeps the first
# `limit + 1` live ones, and `changes` reads every feed row after the cursor and
# keeps the first `limit`; Rust stops early. The statement texts are Rust's.
# The driver's errors become `StoreError.failed` with the driver's text. There
# is no statement cache. A feed `put` row with a NULL value reads as an empty
# value.
# =============================================================================

from std.builtin.swap import swap
from db import DbRow, DbValue

from ..clock import StoreTime
from ..scan import ResumeToken, ScanPage, ScanRange, page_of, span_of
from ..types import (
    Change,
    Changes,
    Entry,
    Event,
    Revision,
    StoreError,
    Version,
    Versioned,
)
from ._sql import Connection, blob_at, integer, text, to_sql, uint
from .schema import HEAD_SQL, KIND_DELETE, KIND_PUT
from .writer import from_nanos, to_nanos

comptime _GET_SQL = "SELECT value, version, expires_at FROM kv WHERE key = ?1"
comptime _PREFIX_SQL = (
    "SELECT key, value, version, expires_at FROM kv WHERE key >= ?1 ORDER BY"
    " key"
)
comptime _FEED_SQL = (
    "SELECT revision, key, kind, value FROM feed WHERE revision > ?1 ORDER BY"
    " revision"
)
comptime _FLOOR_SQL = "SELECT min(revision) FROM feed"


def _is_live(row: DbRow, col: Int, now: StoreTime) raises -> Bool:
    """Whether the expiry in column `col` (NULL for none) has not passed."""
    if row.is_null(col):
        return True
    return row.get_int8(col) > to_nanos(now)


def _versioned(row: DbRow, col: Int) raises -> Versioned:
    """The value, version and expiry in the three columns from `col`."""
    var expires = Optional[StoreTime]()
    if not row.is_null(col + 2):
        expires = Optional[StoreTime](from_nanos(row.get_int8(col + 2)))
    return Versioned(
        blob_at(row, col), Version(uint(row.get_int8(col + 1))), expires
    )


def _get(
    mut conn: Connection, key: String, now: StoreTime
) raises -> Optional[Versioned]:
    var params = List[DbValue]()
    params.append(text(key))
    var rows = conn.rows(_GET_SQL, params)
    if rows.__len__() == 0:
        return Optional[Versioned]()
    ref row = rows.row(0)
    if not _is_live(row, 2, now):
        return Optional[Versioned]()
    return Optional[Versioned](_versioned(row, 0))


def get(
    mut conn: Connection, key: String, now: StoreTime
) raises StoreError -> Optional[Versioned]:
    """The live row of `key`, or None when it is absent or expired."""
    try:
        return _get(conn, key, now)
    except e:
        raise StoreError.failed(String(e))


def _scan_prefix(
    mut conn: Connection, prefix: String, now: StoreTime
) raises -> List[Entry]:
    var params = List[DbValue]()
    params.append(text(prefix))
    var rows = conn.rows(_PREFIX_SQL, params)
    var found = List[Entry]()
    for i in range(rows.__len__()):
        ref row = rows.row(i)
        var key = row.get_text(0)
        if not key.startswith(prefix):
            break
        if _is_live(row, 3, now):
            found.append(Entry(key^, _versioned(row, 1)))
    return found^


def scan_prefix(
    mut conn: Connection, prefix: String, now: StoreTime
) raises StoreError -> List[Entry]:
    """Every live row whose key starts with `prefix`, in key order."""
    try:
        return _scan_prefix(conn, prefix, now)
    except e:
        raise StoreError.failed(String(e))


def _scan_range(
    mut conn: Connection, scan: ScanRange, now: StoreTime
) raises -> ScanPage:
    var span_of_scan = span_of(scan)
    if not span_of_scan:
        return ScanPage(List[Entry](), Optional[ResumeToken]())
    ref span = span_of_scan.value()
    var lower_op = ">=" if span.lower_included else ">"
    var clauses = String("key ") + lower_op + " ?1"
    var params = List[DbValue]()
    params.append(text(span.lower_key))
    if not span.upper.is_unbounded():
        var upper_op = "<=" if span.upper.is_included() else "<"
        params.append(text(span.upper.key()))
        clauses += String(" AND key ") + upper_op + " ?2"
    var order = "DESC" if scan.direction.is_reverse() else "ASC"
    var sql = (
        String("SELECT key, value, version, expires_at FROM kv WHERE ")
        + clauses
        + " ORDER BY key "
        + order
    )
    var limit = scan.limit if scan.limit > 0 else 1
    var take = limit + 1
    var rows = conn.rows(sql, params)
    var found = List[Entry]()
    for i in range(rows.__len__()):
        if len(found) >= take:
            break
        ref row = rows.row(i)
        if _is_live(row, 3, now):
            found.append(Entry(row.get_text(0), _versioned(row, 1)))
    return page_of(found^, limit)


def scan_range(
    mut conn: Connection, scan: ScanRange, now: StoreTime
) raises StoreError -> ScanPage:
    """One page of `scan`, read from one snapshot."""
    try:
        return _scan_range(conn, scan, now)
    except e:
        raise StoreError.failed(String(e))


def _change_of(row: DbRow) raises -> Change:
    """A `feed` row."""
    var kind = row.get_int8(2)
    var event = Event.expire()
    if kind == KIND_PUT:
        event = Event.put(blob_at(row, 3))
    elif kind == KIND_DELETE:
        event = Event.delete()
    return Change(Revision(uint(row.get_int8(0))), row.get_text(1), event^)


struct _Snapshot(Movable):
    """The head, the page of feed rows and the oldest kept revision, read in
    one transaction."""

    var head: UInt64
    var rows: List[Change]
    var oldest: Optional[UInt64]

    def __init__(
        out self, head: UInt64, var rows: List[Change], oldest: Optional[UInt64]
    ):
        self.head = head
        self.rows = rows^
        self.oldest = oldest


def _read_snapshot(
    mut conn: Connection, after: Revision, limit: Int
) raises -> _Snapshot:
    var head = uint(conn.one0(HEAD_SQL).get_int8(0))
    var params = List[DbValue]()
    params.append(integer(to_sql(after.n)))
    var feed = conn.rows(_FEED_SQL, params)
    var rows = List[Change]()
    var count = feed.__len__() if feed.__len__() < limit else limit
    for i in range(count):
        rows.append(_change_of(feed.row(i)))
    var floor_row = conn.one0(_FLOOR_SQL)
    var oldest = Optional[UInt64]()
    if not floor_row.is_null(0):
        oldest = Optional[UInt64](uint(floor_row.get_int8(0)))
    return _Snapshot(head, rows^, oldest)


def _snapshot(
    mut conn: Connection, after: Revision, limit: Int
) raises -> _Snapshot:
    """Reads in a deferred read transaction, which it ends (`COMMIT`) before it
    returns or raises."""
    _ = conn.exec0("BEGIN")
    try:
        var out = _read_snapshot(conn, after, limit)
        _ = conn.exec0("COMMIT")
        return out^
    except e:
        try:
            _ = conn.exec0("COMMIT")
        except:
            pass
        raise e^


def changes(
    mut conn: Connection, after: Revision, limit: Int
) raises StoreError -> Changes:
    """The feed rows after `after`, at most `limit`, and the cursor to read
    from next. Refuses a cursor older than the feed's floor with
    `StoreError.stale_cursor`: a read after it would miss rows."""
    var wanted = limit if limit > 0 else 0
    var snap = _Snapshot(0, List[Change](), Optional[UInt64]())
    try:
        snap = _snapshot(conn, after, wanted)
    except e:
        raise StoreError.failed(String(e))
    # The floor is read in the same snapshot as the head and the rows, so a
    # trim that commits meanwhile is in none of the three. Every revision takes
    # exactly one feed row here, so the rows trimmed away are those below the
    # oldest one kept: the floor is one below it, or the head when the feed is
    # empty.
    var floor = snap.head
    if snap.oldest:
        var oldest = snap.oldest.value()
        floor = oldest - 1 if oldest > 0 else UInt64(0)
    if after.n < floor:
        raise StoreError.stale_cursor(after, Revision(floor))
    # A full page resumes after its last row; a short one has reached the head,
    # and every revision up to it has committed (there is one writer).
    var cursor = after
    if len(snap.rows) >= wanted:
        if len(snap.rows) > 0:
            cursor = snap.rows[len(snap.rows) - 1].revision
    else:
        cursor = Revision(snap.head if snap.head > after.n else after.n)
    var rows = List[Change]()
    swap(rows, snap.rows)
    return Changes(rows^, cursor)
