# =============================================================================
# test_sqlite_store_failures.mojo: a read of a store whose file lost its table.
#
# Tests of crates/js-state/src/sqlite/store.rs for the failure of a read on the
# store's own reader connection: the failure is a `StoreError.failed` with the
# driver's words, and the reader is free for the next call.
#
# Differences from the Rust tests: the texts of the driver's failures are
# SQLite's, so a test pins the words it needs, not the whole sentence; a test
# does not remove its directory (the farm's scratch is removed after the run).
# =============================================================================

from std.tempfile import mkdtemp
from std.testing import assert_true

from clock import ManualClock
from js_state import Cond, Txn
from js_state.sqlite import Options, SqliteStore
from js_state.sqlite._sql import Connection

comptime _Db = SqliteStore[ManualClock]


def _get_failure(store: _Db, key: String) -> String:
    """The text of the error the get of `key` fails with; empty when it did
    not fail."""
    try:
        _ = store.get(key)
    except e:
        return String(e)
    return String()


def _scan_failure(store: _Db, prefix: String) -> String:
    """The text of the error the prefix scan fails with; empty when it did not
    fail."""
    try:
        _ = store.scan_prefix(prefix)
    except e:
        return String(e)
    return String()


def _says_missing_table(error: String, what: String) raises:
    """Fails the test unless `error` is a `StoreError.failed` about a missing
    table."""
    assert_true(
        error.startswith("state store failure: "),
        what + " is a Failed one: " + error,
    )
    assert_true("no such table" in error, what + " says why: " + error)


def test_a_read_that_fails_is_reported_and_leaves_the_reader_free() raises:
    """With the key table dropped under an open store, a get and a prefix scan
    each fail as `StoreError.failed` naming the missing table, and the same
    reads fail the same way again (a failed read gives the reader back, so the
    next read is not stuck behind it). Catches a failed read that keeps the
    reader's lock (the next read waits for ever) and one reported as an empty
    answer."""
    var dir = mkdtemp()
    var path = dir + "/state.db"
    var store = _Db.open(path, ManualClock(), Options.default())
    var outcome = store.txn(Txn().put("k", "v", Cond.any()))
    assert_true(outcome.is_ok(), "the put commits")
    var operator = Connection(path)
    _ = operator.exec0("DROP TABLE kv")
    _says_missing_table(_get_failure(store, "k"), "a get")
    _says_missing_table(_get_failure(store, "k"), "a second get")
    _says_missing_table(_scan_failure(store, "k"), "a prefix scan")
    _says_missing_table(_scan_failure(store, "k"), "a second prefix scan")
    _ = store^


def main() raises:
    test_a_read_that_fails_is_reported_and_leaves_the_reader_free()
    print("test_sqlite_store_failures: PASS")
