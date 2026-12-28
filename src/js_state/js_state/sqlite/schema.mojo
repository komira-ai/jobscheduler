# =============================================================================
# schema.mojo: the state file's layout, the settings every connection takes,
# and the epoch.
#
# The port of the `schema` module of the SQLite back end
# (crates/js-state/src/sqlite/schema.rs).
#
# `kv` holds the live keys (a version is the revision that wrote the value, an
# expiry is nanoseconds on the store's clock), `feed` the change rows by
# revision, `counter` the counters, and `meta` the head revision and the epoch.
# The layout, `user_version` 1 and the row kinds are the Rust crate's, so a
# file written by one opens in the other.
#
# Differences from the Rust code: komira's driver runs one statement per call,
# so the layout is created by one `execute` per statement inside the same
# `BEGIN IMMEDIATE` transaction. The busy timeout and the WAL mode are set by
# the driver's `arm_for_concurrent_use`; when it refuses, the journal mode the
# file is in is read to give the Rust refusal text. Each helper turns the
# driver's error text into a `SqliteError.sqlite`, as Rust's `From` does.
# =============================================================================

from db import DbValue

from ._sql import Connection, integer, to_sql, uint
from .error import SqliteError

# The `user_version` of a file this binary creates and reads.
comptime SCHEMA_VERSION: Int64 = 1

# How long a connection waits for a lock another connection holds (a
# checkpoint), in milliseconds.
comptime BUSY_TIMEOUT_MS: Int = 5000

# The feed row kinds, stored as integers.
comptime KIND_PUT: Int64 = 0
comptime KIND_DELETE: Int64 = 1
comptime KIND_EXPIRE: Int64 = 2

# The statement that reads the head revision the file records. The reader runs
# it on every page of the change feed.
comptime HEAD_SQL = "SELECT value FROM meta WHERE name = 'head'"

# The statements that create the layout, in order.
comptime _KV = (
    "CREATE TABLE kv (\n"
    "    key TEXT PRIMARY KEY NOT NULL,\n"
    "    value BLOB NOT NULL,\n"
    "    version INTEGER NOT NULL,\n"
    "    expires_at INTEGER\n"
    ") WITHOUT ROWID"
)
comptime _KV_EXPIRY = (
    "CREATE INDEX kv_expiry ON kv (expires_at) WHERE expires_at IS NOT NULL"
)
comptime _COUNTER = (
    "CREATE TABLE counter (\n"
    "    name TEXT PRIMARY KEY NOT NULL,\n"
    "    value INTEGER NOT NULL\n"
    ") WITHOUT ROWID"
)
comptime _FEED = (
    "CREATE TABLE feed (\n"
    "    revision INTEGER PRIMARY KEY NOT NULL,\n"
    "    key TEXT NOT NULL,\n"
    "    kind INTEGER NOT NULL,\n"
    "    value BLOB\n"
    ")"
)
comptime _META = (
    "CREATE TABLE meta (\n"
    "    name TEXT PRIMARY KEY NOT NULL,\n"
    "    value INTEGER NOT NULL\n"
    ") WITHOUT ROWID"
)
comptime _META_ROWS = (
    "INSERT INTO meta (name, value) VALUES ('head', 0), ('epoch', 0)"
)


def rollback(mut conn: Connection):
    """Ends an open transaction without keeping it; a failure to do so is
    ignored (the error that led here is the one reported, and SQLite has
    already ended a transaction that failed for lack of space or memory)."""
    try:
        _ = conn.exec0("ROLLBACK")
    except:
        pass


def run(mut conn: Connection, sql: String) raises SqliteError:
    """Runs one statement that binds nothing; a failure is the driver's text as
    a `SqliteError.sqlite`."""
    try:
        _ = conn.exec0(sql)
    except e:
        raise SqliteError.sqlite(String(e))


def configure(mut conn: Connection) raises SqliteError:
    """Puts a connection in WAL mode with a sync on every commit (a commit is
    acknowledged only once it is on disk), and gives it the busy timeout.
    Refuses a file whose journal mode does not become WAL."""
    try:
        conn.arm(BUSY_TIMEOUT_MS)
    except e:
        # The driver checks the journal mode it got; read it to give the Rust
        # refusal text. A mode that cannot be read, or that is WAL after all
        # (so the busy timeout is what failed), is the driver's own failure.
        var mode = String()
        try:
            mode = conn.one0("PRAGMA journal_mode").get_text(0)
        except:
            mode = String()
        if mode == "" or mode == "wal":
            raise SqliteError.sqlite(String(e))
        raise SqliteError.not_a_state_store(
            "the filesystem cannot keep a WAL-mode database (journal mode "
            + mode
            + ")"
        )
    run(conn, "PRAGMA synchronous = FULL")


def _user_version(mut conn: Connection) raises -> Int64:
    """The `user_version` the file records."""
    return conn.one0("PRAGMA user_version").get_int8(0)


def _create(mut conn: Connection) raises:
    """Creates the layout and records its version, in one transaction."""
    _ = conn.exec0("BEGIN IMMEDIATE")
    try:
        _ = conn.exec0(_KV)
        _ = conn.exec0(_KV_EXPIRY)
        _ = conn.exec0(_COUNTER)
        _ = conn.exec0(_FEED)
        _ = conn.exec0(_META)
        _ = conn.exec0(_META_ROWS)
        _ = conn.exec0("PRAGMA user_version = " + String(SCHEMA_VERSION))
        _ = conn.exec0("COMMIT")
    except e:
        rollback(conn)
        raise e^


def init(mut conn: Connection) raises SqliteError:
    """Creates the layout in an empty file, and refuses a file that is not this
    binary's."""
    var version = Int64(0)
    var tables = Int64(0)
    try:
        version = _user_version(conn)
        if version == SCHEMA_VERSION:
            return
        tables = conn.one0("SELECT count(*) FROM sqlite_master").get_int8(0)
    except e:
        raise SqliteError.sqlite(String(e))
    if version != 0 or tables != 0:
        raise SqliteError.not_a_state_store(
            "not a kbf state store this binary reads (schema version "
            + String(version)
            + ", "
            + String(tables)
            + " objects)"
        )
    try:
        _create(conn)
    except e:
        raise SqliteError.sqlite(String(e))


def require_state_store(mut conn: Connection) raises SqliteError:
    """Refuses a file that is not a state store this binary reads."""
    var version = Int64(0)
    try:
        version = _user_version(conn)
    except e:
        raise SqliteError.sqlite(String(e))
    if version == SCHEMA_VERSION:
        return
    raise SqliteError.not_a_state_store(
        "not a kbf state store this binary reads (schema version "
        + String(version)
        + ")"
    )


def _epoch(mut conn: Connection) raises -> UInt64:
    """The epoch the file records."""
    return uint(
        conn.one0("SELECT value FROM meta WHERE name = 'epoch'").get_int8(0)
    )


def epoch(mut conn: Connection) raises SqliteError -> UInt64:
    """The epoch the file records."""
    try:
        return _epoch(conn)
    except e:
        raise SqliteError.sqlite(String(e))


def head(mut conn: Connection) raises SqliteError -> UInt64:
    """The head revision the file records."""
    try:
        return uint(conn.one0(HEAD_SQL).get_int8(0))
    except e:
        raise SqliteError.sqlite(String(e))


def _bump(mut conn: Connection, floor: UInt64) raises -> UInt64:
    """`bump_epoch` with the driver's own errors."""
    _ = conn.exec0("BEGIN IMMEDIATE")
    try:
        var current = _epoch(conn)
        var base = current if current > floor else floor
        var next = base + 1 if base < UInt64.MAX else UInt64.MAX
        var params = List[DbValue]()
        params.append(integer(to_sql(next)))
        _ = conn.exec("UPDATE meta SET value = ?1 WHERE name = 'epoch'", params)
        _ = conn.exec0("COMMIT")
        return next
    except e:
        rollback(conn)
        raise e^


def bump_epoch(mut conn: Connection, floor: UInt64) raises SqliteError -> UInt64:
    """Moves the epoch past both the one the file records and `floor`,
    durably, and returns it. A restart passes zero; a restore passes the epoch
    of the file it replaces, so an epoch is never issued twice."""
    try:
        return _bump(conn, floor)
    except e:
        raise SqliteError.sqlite(String(e))


def integrity_check(mut conn: Connection) raises SqliteError -> String:
    """The first answer of `PRAGMA integrity_check`: `ok` for a sound file."""
    try:
        # A damaged file answers one row per problem found; the first is the
        # answer Rust's `query_row` reads.
        var rows = conn.rows("PRAGMA integrity_check", List[DbValue]())
        return rows.row(0).get_text(0)
    except e:
        raise SqliteError.sqlite(String(e))


def key_count(mut conn: Connection) raises SqliteError -> UInt64:
    """How many keys `kv` holds, expired ones included."""
    try:
        return uint(conn.one0("SELECT count(*) FROM kv").get_int8(0))
    except e:
        raise SqliteError.sqlite(String(e))
