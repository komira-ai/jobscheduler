# =============================================================================
# test_sqlite_store.mojo: what the SQLite store promises beyond the conformance
# clauses, first half: one process per file, the epoch, the refusal of a file
# that is not a state store, errors that name the file, expiry across a restart,
# scans, the feed cursor, and a failed group leaving nothing behind.
#
# The ported tests of crates/js-state/tests/sqlite_store.rs
# (`a_second_store_on_the_same_file_is_refused`, `the_lock_goes_with_the_store`,
# `every_open_moves_the_epoch_forward`, `revisions_continue_after_a_restart`,
# `a_file_that_is_not_a_state_store_is_refused`, `open_errors_name_the_file`,
# `expiry_survives_a_restart_on_the_system_clock`,
# `scans_stop_at_the_prefix_and_hide_expired_keys`,
# `the_feed_cursor_never_moves_back`, `a_failed_group_is_rolled_back_and_
# reported`). The second half is test_sqlite_store_more.mojo.
#
# Differences from the Rust tests:
# - Every test makes its own directory with `mkdtemp()`; the test runner keeps
#   TMPDIR private, so nothing is shared and nothing is left to remove.
# - The foreign file and the operator's trigger are made through
#   `js_state.sqlite._sql.Connection` (komira's db_sqlite) where Rust used
#   rusqlite.
# - Not portable, so not ported: `a_stopped_writer_fails_calls_instead_of_
#   hanging` (this port has no writer thread: the caller that holds the writer
#   lock applies the group), the forked-child lock tests of sqlite_lock.rs
#   (komira has no fork), and the network-filesystem tests (komira's libc has
#   no statfs).
# =============================================================================

from std.os.path import exists
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import (
    Cond,
    Revision,
    StoreTime,
    SystemClock,
    Txn,
    Version,
)
from js_state.sqlite import Options, SqliteError, SqliteStore
from js_state.sqlite._sql import Connection

comptime _Db = SqliteStore[ManualClock]
comptime _SEC = UInt64(1_000_000_000)


def _dir() raises -> String:
    """A fresh directory of this test."""
    return mkdtemp()


def _file(dir: String) -> String:
    """The state file in `dir`."""
    return dir + "/state.db"


def _open(dir: String, clock: ManualClock, options: Options) raises -> _Db:
    """Opens the state file of `dir` on a copy of `clock`."""
    return _Db.open(_file(dir), clock.copy(), options)


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b)
    return out^


def _put(store: _Db, key: String, value: String) raises:
    """An unconditional put that must commit."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put commits: " + String(outcome))


def _has(store: _Db, key: String) raises -> Bool:
    """Whether `key` holds a live row."""
    var row = store.get(key)
    if row:
        return True
    return False


def _refusal(path: String, clock: ManualClock) raises -> Optional[SqliteError]:
    """The error of opening `path` with default options, or None when it opened."""
    try:
        _ = _Db.open(path, clock.copy(), Options.default())
    except e:
        return Optional[SqliteError](e.copy())
    return None


def test_a_second_store_on_the_same_file_is_refused() raises:
    """A file another store holds is refused with Locked, the message names the
    lock file, and the first store is left alone."""
    var dir = _dir()
    var clock = ManualClock()
    var first = _open(dir, clock, Options.default())
    _put(first, "k", "v")

    var refused = _refusal(_file(dir), clock)
    assert_true(Bool(refused), "the file is held, so the open must fail")
    var error = refused.value().copy()
    assert_true(
        error.is_locked(),
        "a second open must be refused with Locked, got " + String(error),
    )
    assert_true(
        "state.db.lock" in String(error),
        "the message names the lock file: " + String(error),
    )
    assert_true(_has(first, "k"), "the refused open left the first store alone")
    assert_true(exists(dir + "/state.db.lock"), "the lock is <file>.lock")


def test_the_lock_goes_with_the_store() raises:
    """Once the first store is dropped the file opens again, with epoch 2."""
    var dir = _dir()
    var clock = ManualClock()
    var first = _open(dir, clock, Options.default())
    _ = first^
    var second = _open(dir, clock, Options.default())
    assert_equal(
        second.epoch(),
        UInt64(2),
        "the file is opened again after the first store closed",
    )


def test_every_open_moves_the_epoch_forward() raises:
    """Three opens of one file see the epochs 1, 2 and 3."""
    var dir = _dir()
    var clock = ManualClock()
    var epochs = List[UInt64]()
    for _ in range(3):
        var store = _open(dir, clock, Options.default())
        epochs.append(store.epoch())
        _ = store^
    assert_equal(len(epochs), 3, "three opens")
    assert_equal(epochs[0], UInt64(1), "the first epoch")
    assert_equal(epochs[1], UInt64(2), "the second epoch")
    assert_equal(epochs[2], UInt64(3), "the third epoch")


def test_revisions_continue_after_a_restart() raises:
    """A key rewritten after a restart has a version past its old one."""
    var dir = _dir()
    var clock = ManualClock()
    var first = _open(dir, clock, Options.default())
    _put(first, "k", "v1")
    var old = first.get("k").value().version
    _ = first^
    var second = _open(dir, clock, Options.default())
    _put(second, "k", "v2")
    var new = second.get("k").value().version
    assert_true(
        new > old,
        "version " + String(new) + " must be past " + String(old),
    )


def test_a_file_that_is_not_a_state_store_is_refused() raises:
    """A file with a foreign table, and one with user_version 7, are refused as
    not a state store, and the foreign table is left untouched."""
    var dir = _dir()
    var foreign = _file(dir)
    var conn = Connection(foreign)
    _ = conn.exec0("CREATE TABLE notes (text TEXT)")
    _ = conn.exec0("INSERT INTO notes VALUES ('keep')")
    _ = conn^
    var clock = ManualClock()
    var refused = _refusal(foreign, clock)
    assert_true(Bool(refused), "a foreign file must be refused")
    assert_true(
        refused.value().is_not_a_state_store(),
        "got " + String(refused.value()),
    )
    var again = Connection(foreign)
    var kept = again.one0("SELECT text FROM notes").get_text(0)
    assert_equal(kept, "keep", "the foreign table is untouched")
    _ = again^

    var later = _dir()
    var file = _file(later)
    var made = Connection(file)
    _ = made.exec0("PRAGMA user_version = 7")
    _ = made.exec0("CREATE TABLE t (x)")
    _ = made^
    var refused_later = _refusal(file, clock)
    assert_true(Bool(refused_later), "a later schema must be refused")
    assert_true(
        refused_later.value().is_not_a_state_store(),
        "got " + String(refused_later.value()),
    )


def test_open_errors_name_the_file() raises:
    """A garbage file is refused as a SQLite error naming state.db, and a path in
    a missing directory as an IO error naming that directory."""
    var dir = _dir()
    var file = _file(dir)
    Path(file).write_bytes(Span(List[UInt8](length=4096, fill=UInt8(120))))
    var clock = ManualClock()
    var garbage = _refusal(file, clock)
    assert_true(Bool(garbage), "garbage must be refused")
    assert_true(garbage.value().is_sqlite(), "got " + String(garbage.value()))
    assert_true("state.db" in String(garbage.value()), "got " + String(garbage.value()))

    var missing = _refusal(dir + "/no-such-dir/state.db", clock)
    assert_true(Bool(missing), "a missing directory must be refused")
    assert_true(missing.value().is_io(), "got " + String(missing.value()))
    assert_true("no-such-dir" in String(missing.value()), "got " + String(missing.value()))


def test_expiry_survives_a_restart_on_the_system_clock() raises:
    """A ttl key keeps its expiry across a restart on the system clock, the
    expiry is in the future, and the store reads the clock it was given."""
    var dir = _dir()
    var file = _file(dir)
    var clock = SystemClock()
    var store = SqliteStore[SystemClock].open(file, clock.copy(), Options.default())
    var outcome = store.txn(
        Txn().put_ttl("lease", "x", UInt64(3600) * _SEC, Cond.any())
    )
    assert_true(outcome.is_ok(), "the ttl put commits: " + String(outcome))
    var before = store.get("lease").value().copy()
    _ = store^

    var reopened = SqliteStore[SystemClock].open(file, clock.copy(), Options.default())
    var after = reopened.get("lease").value().copy()
    assert_true(
        after.expires_at == before.expires_at, "the expiry is the one stored"
    )
    assert_true(
        after.expires_at.value() > StoreTime.of(clock),
        "the expiry is in the future",
    )
    var read_by_store = reopened.now()
    assert_true(
        StoreTime.of(clock) >= read_by_store,
        "the store reads the clock it was given",
    )


def test_scans_stop_at_the_prefix_and_hide_expired_keys() raises:
    """A prefix scan returns b/1 and b/3 only: a/1 and c/1 are outside, b/2 has
    expired; a prefix nothing has holds no rows."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    var keys = List[String]()
    keys.append("a/1")
    keys.append("b/1")
    keys.append("b/2")
    keys.append("b/3")
    keys.append("c/1")
    for key in keys:
        _put(store, key, key)
    var outcome = store.txn(Txn().put_ttl("b/2", "short", _SEC, Cond.any()))
    assert_true(outcome.is_ok(), "the ttl put commits")
    clock.advance_ns(2 * _SEC)
    var rows = store.scan_prefix("b/")
    assert_equal(len(rows), 2, "two live keys under b/")
    assert_equal(rows[0].key, "b/1", "the first key")
    assert_equal(rows[1].key, "b/3", "the second key")
    assert_equal(len(store.scan_prefix("zzz")), 0, "no key under zzz")


def test_the_feed_cursor_never_moves_back() raises:
    """A poller ahead of the head keeps its cursor, a page of zero rows does not
    move it, and the first feed row is a put."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    _put(store, "a", "1")
    _put(store, "b", "2")
    var all = store.changes(Revision.ZERO, 10)
    assert_equal(len(all.rows), 2, "both writes are in the feed")
    var ahead = store.changes(Revision(UInt64(100)), 10)
    assert_equal(len(ahead.rows), 0, "nothing past revision 100")
    assert_true(
        ahead.cursor == Revision(UInt64(100)),
        "a poller ahead of the head stays where it is",
    )
    var none = store.changes(Revision.ZERO, 0)
    assert_equal(len(none.rows), 0, "a limit of zero returns no rows")
    assert_true(
        none.cursor == Revision.ZERO,
        "a page of zero rows does not move the cursor",
    )
    assert_true(all.rows[0].event.is_put(), "the first row is a put")


def _failure_of(store: _Db, var txn: Txn) raises -> String:
    """The text of the error `txn` fails with; empty when it did not fail."""
    try:
        _ = store.txn(txn^)
    except e:
        return String(e)
    return String()


def test_a_failed_group_is_rolled_back_and_reported() raises:
    """A write whose feed row the file refuses fails with the file's text, leaves
    no key, counts no transaction, and does not use up its revision."""
    var dir = _dir()
    var clock = ManualClock()
    var store = _open(dir, clock, Options.default())
    _put(store, "before", "1")
    var operator = Connection(_file(dir))
    _ = operator.exec0(
        "CREATE TRIGGER refuse BEFORE INSERT ON feed BEGIN SELECT"
        " RAISE(ABORT, 'refused by the operator'); END"
    )

    # The key is written before its feed row is refused: the write must go
    # with it.
    var error = _failure_of(store, Txn().put("during", "2", Cond.any()))
    assert_true(
        "refused by the operator" in error, "the error says why: " + error
    )
    assert_true(
        error.startswith("state store failure: "),
        "the error is a Failed one: " + error,
    )
    assert_true(_has(store, "before"), "an earlier commit is still there")
    assert_false(_has(store, "during"), "nothing of the failed group is visible")
    assert_equal(
        store.commit_stats().txns,
        UInt64(1),
        "a failed group counts no transaction",
    )

    _ = operator.exec0("DROP TRIGGER refuse")
    _put(store, "after", "3")
    var version = store.get("after").value().version
    assert_true(
        version == Version(UInt64(2)),
        "the failed group's revision was not used up: " + String(version),
    )


def main() raises:
    test_a_second_store_on_the_same_file_is_refused()
    test_the_lock_goes_with_the_store()
    test_every_open_moves_the_epoch_forward()
    test_revisions_continue_after_a_restart()
    test_a_file_that_is_not_a_state_store_is_refused()
    test_open_errors_name_the_file()
    test_expiry_survives_a_restart_on_the_system_clock()
    test_scans_stop_at_the_prefix_and_hide_expired_keys()
    test_the_feed_cursor_never_moves_back()
    test_a_failed_group_is_rolled_back_and_reported()
    print("test_sqlite_store: PASS")
