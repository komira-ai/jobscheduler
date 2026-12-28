# =============================================================================
# _sql.mojo -- one SQLite connection of the state store, over komira's db_sqlite
# =============================================================================
#
# komira's `SqliteDatabase` speaks through a reactor it does not use: every call
# is synchronous. A `Connection` keeps the connection and the one current-thread
# runtime its calls are given, so the store's code reads as plain calls. Every
# statement is one statement: the driver runs the text up to its first `;`.
#
# Two traps of the driver are handled here, once:
# - a BLOB of exactly 16 bytes reads back as a UUID (its hex text), so `blob_at`
#   reads such a cell back to its 16 raw bytes;
# - an empty byte list may bind as NULL, so callers write an empty value with the
#   SQL literal `X''` (`is_empty_blob` says when).
#
# Errors are komira's plain `Error`s, with the driver's text: the store turns
# them into `SqliteError` or `StoreError`, as the Rust crate's `From`
# conversions do.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from db import DbRow, DbRows, DbValue, LOGICAL_UUID
from db_sqlite import SqliteDatabase

comptime _Rt = BlockingRuntime[NoopSink]


struct Connection(Movable):
    """One connection to a SQLite file and the runtime its calls run on."""

    var _rt: _Rt
    var _db: SqliteDatabase

    def __init__(out self, path: String) raises:
        """Opens (creating when absent) the database file `path`."""
        self._rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        self._db = SqliteDatabase(path)

    def exec(mut self, sql: String, params: List[DbValue]) raises -> UInt64:
        """Runs one statement and returns how many rows it changed."""
        ref reactor = self._rt.reactor()
        return self._db.execute[_Rt](reactor, sql, params)

    def exec0(mut self, sql: String) raises -> UInt64:
        """Runs one statement that binds nothing."""
        return self.exec(sql, List[DbValue]())

    def rows(mut self, sql: String, params: List[DbValue]) raises -> DbRows:
        """Runs one query and returns every row it answered."""
        ref reactor = self._rt.reactor()
        return self._db.query[_Rt](reactor, sql, params)

    def one(mut self, sql: String, params: List[DbValue]) raises -> DbRow:
        """Runs one query that answers exactly one row."""
        ref reactor = self._rt.reactor()
        return self._db.query_one[_Rt](reactor, sql, params)

    def one0(mut self, sql: String) raises -> DbRow:
        """Runs one query that binds nothing and answers exactly one row."""
        return self.one(sql, List[DbValue]())

    def arm(mut self, busy_timeout_ms: Int) raises:
        """Sets the busy timeout and puts the connection in WAL mode, checking
        both took (komira's `arm_for_concurrent_use`)."""
        ref reactor = self._rt.reactor()
        self._db.arm_for_concurrent_use[_Rt](reactor, busy_timeout_ms)


def text(value: String) -> DbValue:
    """A TEXT parameter."""
    return DbValue.text(value.copy())


def integer(value: Int64) -> DbValue:
    """An INTEGER parameter."""
    return DbValue.int8(value)


def blob(value: List[UInt8]) -> DbValue:
    """A BLOB parameter. Never give it an empty list: write `X''` instead."""
    return DbValue.bytes(value)


def is_empty_blob(value: List[UInt8]) -> Bool:
    """Whether `value` must be written as the literal `X''`."""
    return len(value) == 0


def blob_at(row: DbRow, col: Int) raises -> List[UInt8]:
    """The bytes of the BLOB in column `col`: a 16-byte BLOB, which the driver
    reads as a UUID, back to its 16 raw bytes. A NULL cell reads as no bytes."""
    if row.is_null(col):
        return List[UInt8]()
    if row.logical_type(col) == LOGICAL_UUID:
        var raw = row.get_uuid(col)
        var out = List[UInt8](capacity=16)
        for i in range(16):
            out.append(raw[i])
        return out^
    return row.get_bytes(col)


def to_sql(value: UInt64) -> Int64:
    """A count or revision as SQLite's signed integer, saturating at its
    largest (Rust's `to_sql`)."""
    if value > UInt64(Int64.MAX):
        return Int64.MAX
    return Int64(value)


def uint(value: Int64) -> UInt64:
    """A stored integer as an unsigned one; a negative one reads as 0 (Rust's
    `uint`)."""
    if value < 0:
        return UInt64(0)
    return UInt64(value)
