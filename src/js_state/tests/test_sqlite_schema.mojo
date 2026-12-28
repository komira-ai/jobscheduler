# =============================================================================
# test_sqlite_schema.mojo: what the schema and read modules of the SQLite back
# end do with a file that cannot be used: a file that cannot keep a WAL-mode
# database, one that is not a database, one that has no layout yet, and one
# the layout cannot be written to.
#
# Tests of crates/js-state/src/sqlite/schema.rs and read.rs for the failures of
# a call on a connection (the ported store tests reach the happy paths).
#
# Differences from the Rust tests: a database that cannot keep a WAL-mode
# database is an in-memory one here (komira's driver refuses the journal mode
# itself); a full file is made with `PRAGMA max_page_count`; the texts of the
# driver's failures are SQLite's, so a test pins the words it needs, not the
# whole sentence; a test removes its directory when it ends; one that fails
# leaves it.
# =============================================================================

from std.os import listdir, remove, rmdir
from std.os.path import isdir, islink
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from js_state import Revision, StoreError, StoreTime
from js_state.sqlite import SqliteError
from js_state.sqlite import read, schema
from js_state.sqlite._sql import Connection


def _remove_tree(path: String):
    """Removes `path` and everything under it (a link is removed, not
    followed); what cannot be removed is left."""
    try:
        if islink(path) or not isdir(path):
            remove(path)
            return
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(path + "/" + names[i])
        rmdir(path)
    except:
        pass


def _garbage(dir: String) raises -> String:
    """A file in `dir` that is not a database, by its path."""
    var path = dir + "/garbage.db"
    var junk = List[UInt8]()
    for _ in range(4096):
        junk.append(UInt8(ord("x")))
    Path(path).write_bytes(Span(junk))
    return path


def _need(refused: Optional[SqliteError], what: String) raises -> SqliteError:
    """The refusal in `refused`; the test fails, naming `what`, when the call
    that should have been refused succeeded."""
    if not refused:
        raise Error(what + ": expected a refusal, the call succeeded")
    return refused.value().copy()


def _configure_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `configure` of `conn` fails, or `None`."""
    try:
        schema.configure(conn)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _init_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `init` of `conn` fails, or `None`."""
    try:
        schema.init(conn)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _require_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `require_state_store` of `conn` fails, or `None`."""
    try:
        schema.require_state_store(conn)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _integrity_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `integrity_check` of `conn` fails, or `None`."""
    try:
        _ = schema.integrity_check(conn)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _epoch_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `epoch` of `conn` fails, or `None`."""
    try:
        _ = schema.epoch(conn)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _head_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `head` of `conn` fails, or `None`."""
    try:
        _ = schema.head(conn)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _keys_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `key_count` of `conn` fails, or `None`."""
    try:
        _ = schema.key_count(conn)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _bump_refusal(mut conn: Connection) -> Optional[SqliteError]:
    """Why `bump_epoch` of `conn` fails, or `None`."""
    try:
        _ = schema.bump_epoch(conn, 0)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _run_refusal(mut conn: Connection, sql: String) -> Optional[SqliteError]:
    """Why `run` of `sql` on `conn` fails, or `None`."""
    try:
        schema.run(conn, sql)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _store_failure(error: String, what: String) raises:
    """Fails the test unless `error` is the text of a `StoreError.failed`
    about a missing table."""
    assert_true(
        error.startswith("state store failure: "),
        what + " is a Failed one: " + error,
    )
    assert_true("no such table" in error, what + " says why: " + error)


def test_a_database_that_cannot_keep_wal_is_refused_with_its_journal_mode() raises:
    """A connection whose journal mode stays something other than WAL (an
    in-memory database) is refused as not a state store, with the text that
    names the mode it got. Catches a refusal that reports the driver's words
    instead of the Rust text, or that lets the store run on a file whose
    commits another connection cannot see."""
    var conn = Connection(":memory:")
    var refused = _need(_configure_refusal(conn), "an in-memory database")
    assert_true(refused.is_not_a_state_store(), "got " + String(refused))
    assert_equal(
        refused.message,
        "the filesystem cannot keep a WAL-mode database (journal mode memory)",
        "the refusal text",
    )


def test_a_file_that_is_not_a_database_fails_every_call_with_the_drivers_text() raises:
    """On a file that is not a database, configure, init, require_state_store
    and integrity_check each fail as an SQLite failure that says so. Catches a
    call that reports such a file as a state store with no layout, or as a
    filesystem that cannot keep WAL."""
    var dir = mkdtemp()
    var conn = Connection(_garbage(dir))
    var calls = List[String]()
    calls.append("configure")
    calls.append("init")
    calls.append("require_state_store")
    calls.append("integrity_check")
    var refusals = List[Optional[SqliteError]]()
    refusals.append(_configure_refusal(conn))
    refusals.append(_init_refusal(conn))
    refusals.append(_require_refusal(conn))
    refusals.append(_integrity_refusal(conn))
    for i in range(len(calls)):
        var refused = _need(refusals[i].copy(), calls[i])
        assert_true(refused.is_sqlite(), calls[i] + ": got " + String(refused))
        assert_true(
            "not a database" in refused.message,
            calls[i] + " says why: " + refused.message,
        )
    _remove_tree(dir)


def test_a_file_with_no_layout_fails_reads_and_ends_the_epoch_transaction() raises:
    """On a database without the layout, epoch, head, key_count and bump_epoch
    fail as SQLite failures naming the missing table; the failed bump leaves no
    transaction open (the layout is made right after it); and the reads of the
    store fail as `StoreError.failed` with the same words, the failed feed read
    leaving no transaction open either. Catches a failed bump or feed read that
    keeps the connection inside its transaction (the next write is refused as a
    nested transaction), and a read failure reported as an empty answer."""
    var dir = mkdtemp()
    var conn = Connection(dir + "/empty.db")
    var epoch = _need(_epoch_refusal(conn), "epoch")
    assert_true(epoch.is_sqlite(), "got " + String(epoch))
    assert_true("no such table" in epoch.message, "epoch: " + epoch.message)
    var head = _need(_head_refusal(conn), "head")
    assert_true(head.is_sqlite(), "got " + String(head))
    assert_true("no such table" in head.message, "head: " + head.message)
    var keys = _need(_keys_refusal(conn), "key_count")
    assert_true(keys.is_sqlite(), "got " + String(keys))
    assert_true("no such table" in keys.message, "key_count: " + keys.message)
    var bump = _need(_bump_refusal(conn), "bump_epoch")
    assert_true(bump.is_sqlite(), "got " + String(bump))
    assert_true("no such table" in bump.message, "bump: " + bump.message)

    try:
        _ = read.get(conn, "k", StoreTime.ZERO)
        raise StoreError.failed("expected a failure: " + "a get on a file with no layout fails")
    except e:
        _store_failure(String(e), "get")
    try:
        _ = read.scan_prefix(conn, "k", StoreTime.ZERO)
        raise StoreError.failed("expected a failure: " + "a prefix scan on a file with no layout fails")
    except e:
        _store_failure(String(e), "scan_prefix")
    try:
        _ = read.changes(conn, Revision(UInt64(0)), 10)
        raise StoreError.failed("expected a failure: " + "a feed read on a file with no layout fails")
    except e:
        _store_failure(String(e), "changes")

    schema.init(conn)
    assert_equal(schema.epoch(conn), UInt64(0), "the layout was made")
    assert_equal(schema.bump_epoch(conn, 0), UInt64(1), "the epoch moves")
    _remove_tree(dir)


def test_a_layout_that_cannot_be_written_is_rolled_back_and_can_be_made_later() raises:
    """On a file that has no room for the layout, init fails as an SQLite
    failure that says the file is full, leaves no object behind and no open
    transaction; with room, the same connection then makes the layout. Catches
    an init whose failed layout stays half made (the next open would refuse
    the file as foreign) or inside its transaction."""
    var dir = mkdtemp()
    var conn = Connection(dir + "/full.db")
    schema.run(conn, "PRAGMA max_page_count = 1")
    var refused = _need(_init_refusal(conn), "a full file")
    assert_true(refused.is_sqlite(), "got " + String(refused))
    assert_true("full" in refused.message, "says why: " + refused.message)
    var objects = conn.one0("SELECT count(*) FROM sqlite_master").get_int8(0)
    assert_equal(objects, Int64(0), "nothing of the layout is left")
    schema.run(conn, "PRAGMA max_page_count = 1000000")
    schema.init(conn)
    assert_equal(schema.head(conn), UInt64(0), "the layout was made")
    _remove_tree(dir)


def test_a_statement_that_fails_is_the_drivers_text_as_an_sqlite_failure() raises:
    """`run` of a statement the database refuses is an SQLite failure with the
    driver's words, and of a good one is silent. Catches a failure swallowed
    or reported as another kind."""
    var conn = Connection(":memory:")
    schema.run(conn, "CREATE TABLE t (a INTEGER)")
    var refused = _need(_run_refusal(conn, "INSERT INTO nowhere VALUES (1)"), "run")
    assert_true(refused.is_sqlite(), "got " + String(refused))
    assert_true("no such table" in refused.message, "says why: " + refused.message)


def test_a_put_row_with_no_value_reads_as_an_empty_value() raises:
    """A feed row of kind put whose value is NULL reads as a put of no bytes.
    Catches a NULL value read as an error (the whole feed page lost) or as a
    delete."""
    var dir = mkdtemp()
    var conn = Connection(dir + "/state.db")
    schema.init(conn)
    schema.run(conn, "INSERT INTO feed (revision, key, kind, value) VALUES (1, 'k', 0, NULL)")
    schema.run(conn, "UPDATE meta SET value = 1 WHERE name = 'head'")
    var page = read.changes(conn, Revision(UInt64(0)), 10)
    assert_equal(len(page.rows), 1, "one feed row")
    assert_equal(page.rows[0].key, "k", "its key")
    assert_true(page.rows[0].event.is_put(), "a put")
    assert_equal(len(page.rows[0].event.value()), 0, "of no bytes")
    _remove_tree(dir)


def main() raises:
    test_a_database_that_cannot_keep_wal_is_refused_with_its_journal_mode()
    test_a_file_that_is_not_a_database_fails_every_call_with_the_drivers_text()
    test_a_file_with_no_layout_fails_reads_and_ends_the_epoch_transaction()
    test_a_layout_that_cannot_be_written_is_rolled_back_and_can_be_made_later()
    test_a_statement_that_fails_is_the_drivers_text_as_an_sqlite_failure()
    test_a_put_row_with_no_value_reads_as_an_empty_value()
    print("test_sqlite_schema: PASS")
