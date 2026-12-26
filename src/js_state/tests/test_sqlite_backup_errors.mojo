# =============================================================================
# test_sqlite_backup_errors.mojo: the refusals of the online backup, of the
# check of a backup, and of a restore, for a source or a destination that is
# not a file of the kind they work on.
#
# Tests of crates/js-state/src/sqlite/backup.rs and restore.rs for the paths the
# ported tests of test_sqlite_backup.mojo and test_sqlite_restore.mojo do not
# reach: a directory where a database is expected, a copy that already holds
# data, and a header that has the SQLite magic's length but not its bytes.
#
# Differences from the Rust tests: the texts of the driver's failures are
# SQLite's, so a test pins the words it needs, not the whole sentence; a test
# removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir
from std.os.path import exists, isdir, islink
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_state import Cond, Txn
from js_state.sqlite import (
    Options,
    SqliteError,
    SqliteStore,
    backup,
    check_backup,
    restore,
)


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


def _need(refused: Optional[SqliteError], what: String) raises -> SqliteError:
    """The refusal in `refused`; the test fails, naming `what`, when the call
    that should have been refused succeeded."""
    if not refused:
        raise Error(what + ": expected a refusal, the call succeeded")
    return refused.value().copy()


def _backup_refusal(db: String, into: String) -> Optional[SqliteError]:
    """Why the backup of `db` into `into` is refused, or `None`."""
    try:
        _ = backup(db, into)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _check_refusal(file: String) -> Optional[SqliteError]:
    """Why the check of `file` refuses it, or `None`."""
    try:
        _ = check_backup(file)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _restore_refusal(source: String, dest: String) -> Optional[SqliteError]:
    """Why the restore of `source` over `dest` is refused, or `None`."""
    try:
        _ = restore(source, dest)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _state_file(path: String) raises:
    """A closed state store at `path` holding the key `k`."""
    var store = SqliteStore[ManualClock].open(
        path, ManualClock(), Options.default()
    )
    var outcome = store.txn(Txn().put("k", "v", Cond.any()))
    assert_true(outcome.is_ok(), "the put commits")
    _ = store^


def test_a_backup_of_a_directory_is_an_sqlite_refusal_that_names_it() raises:
    """A backup whose source is a directory is refused as an SQLite failure
    that starts with the source's path, and writes nothing. Catches a source
    that is not a file taken for a state store, or a refusal without the path
    it was about."""
    var dir = mkdtemp()
    mkdir(dir + "/source")
    var refused = _need(_backup_refusal(dir + "/source", dir + "/out.db"), "a directory")
    assert_true(refused.is_sqlite(), "got " + String(refused))
    assert_true(
        refused.message.startswith(dir + "/source: "),
        "names the source: " + refused.message,
    )
    assert_false(exists(dir + "/out.db"), "no copy of a directory")
    _remove_tree(dir)


def test_a_backup_never_overwrites_a_copy_that_holds_data() raises:
    """A backup into a file that already holds bytes is refused as an SQLite
    failure of the copy (`VACUUM INTO` writes only into an empty or absent
    file), and leaves the file's bytes as they were. Catches a backup that
    overwrites or appends to an earlier copy."""
    var dir = mkdtemp()
    _state_file(dir + "/state.db")
    var earlier = String("the copy of an earlier backup")
    Path(dir + "/out.db").write_text(earlier)
    var refused = _need(_backup_refusal(dir + "/state.db", dir + "/out.db"), "a full copy")
    assert_true(refused.is_sqlite(), "got " + String(refused))
    assert_true(
        "VACUUM INTO" in refused.message, "names the copy: " + refused.message
    )
    assert_equal(Path(dir + "/out.db").read_text(), earlier, "the copy is as it was")
    _remove_tree(dir)


def test_a_header_with_the_magics_length_but_not_its_bytes_is_not_sqlite() raises:
    """The check refuses a file of zero bytes as not a SQLite database, with
    the file's path in front. Catches a header whose bytes are compared only
    by length or by its last byte (a file of zeros opened as a database)."""
    var dir = mkdtemp()
    var zeros = List[UInt8]()
    for _ in range(100):
        zeros.append(UInt8(0))
    Path(dir + "/zeros.db").write_bytes(Span(zeros))
    var refused = _need(_check_refusal(dir + "/zeros.db"), "zeros")
    assert_true(refused.is_not_a_state_store(), "got " + String(refused))
    assert_equal(
        refused.message,
        dir + "/zeros.db: not a SQLite database",
        "the refusal text",
    )
    _remove_tree(dir)


def test_a_restore_over_a_directory_is_refused_and_leaves_nothing_staged() raises:
    """A restore whose destination is a directory is refused as an SQLite
    failure, removes the staged copy it made, and leaves the directory as it
    was. Catches a restore that replaces a directory, or one that leaves its
    staging file beside the destination."""
    var dir = mkdtemp()
    _state_file(dir + "/state.db")
    _ = backup(dir + "/state.db", dir + "/saved.db")
    mkdir(dir + "/dest")
    var refused = _need(_restore_refusal(dir + "/saved.db", dir + "/dest"), "a directory")
    assert_true(refused.is_sqlite(), "got " + String(refused))
    assert_true(isdir(dir + "/dest"), "the directory is still there")
    assert_false(exists(dir + "/dest.restoring"), "no staged copy is left")
    _remove_tree(dir)


def main() raises:
    test_a_backup_of_a_directory_is_an_sqlite_refusal_that_names_it()
    test_a_backup_never_overwrites_a_copy_that_holds_data()
    test_a_header_with_the_magics_length_but_not_its_bytes_is_not_sqlite()
    test_a_restore_over_a_directory_is_refused_and_leaves_nothing_staged()
    print("test_sqlite_backup_errors: PASS")
