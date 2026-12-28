# =============================================================================
# test_sqlite_backup.mojo: the online backup, the check of a backup, the lock a
# tool takes on a state file, and the one lock of every name of a file.
#
# The ported tests of crates/js-state/tests/sqlite_backup.rs
# (`a_backup_of_an_open_store_is_one_checked_file_with_every_commit`,
# `a_backup_refuses_what_it_cannot_copy`,
# `the_check_takes_only_a_whole_intact_state_store`,
# `the_tool_lock_is_the_stores_lock`, `every_name_of_a_state_file_has_one_lock`,
# `a_link_to_a_file_not_made_yet_locks_the_file_it_names`). The restore tests of
# that file are in test_sqlite_restore.mojo.
#
# Differences from the Rust tests:
# - a path that is not UTF-8 cannot be made in a Mojo `String`, so the refusal
#   of such a backup path is not tested;
# - every store runs on a komira `ManualClock` (the Rust tests reopen on the
#   system clock, which these tests do not read);
# - a test removes its directory when it ends; one that fails leaves it;
# - the damaged file of the check is made with the connection of the package
#   (`js_state.sqlite._sql`), which runs `PRAGMA writable_schema` and the
#   `UPDATE` of the schema table as single statements.
# =============================================================================

from std.os import listdir, mkdir, remove, rmdir, symlink
from std.os.path import exists, isdir, islink, realpath
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from db import DbValue
from js_state import Cond, Revision, Txn
from js_state.sqlite import (
    Options,
    SqliteError,
    SqliteStore,
    StoreLock,
    backup,
    check_backup,
)
from js_state.sqlite._sql import Connection, integer, text


def _bytes(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _scratch() raises -> String:
    """A new, empty directory of this test's own."""
    return mkdtemp()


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


def _sorted(names: List[String]) -> List[String]:
    """`names` in ascending order."""
    var out = List[String]()
    for i in range(len(names)):
        out.append(names[i].copy())
        var at = len(out) - 1
        while at > 0 and out[at] < out[at - 1]:
            var held = out[at].copy()
            out[at] = out[at - 1].copy()
            out[at - 1] = held^
            at -= 1
    return out^


def _names(dir: String) raises -> List[String]:
    """The names in `dir`, in ascending order."""
    return _sorted(listdir(dir))


def _open(path: String, clock: ManualClock) raises -> SqliteStore[ManualClock]:
    """A store on `path` with default options."""
    return SqliteStore[ManualClock].open(path, clock.copy(), Options.default())


def _open_refusal(path: String, clock: ManualClock) -> Optional[SqliteError]:
    """Why the store on `path` does not open, or `None` when it does."""
    try:
        var store = SqliteStore[ManualClock].open(
            path, clock.copy(), Options.default()
        )
        _ = store^
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _need(refused: Optional[SqliteError], what: String) raises -> SqliteError:
    """The refusal in `refused`; the test fails, naming `what`, when the call
    that should have been refused succeeded."""
    if not refused:
        raise Error(what + ": expected a refusal, the call succeeded")
    return refused.value().copy()


def _put(
    store: SqliteStore[ManualClock], key: String, value: String
) raises -> Revision:
    """An unconditional put, and the revision it commits at."""
    var outcome = store.txn(Txn().put(key, value, Cond.any()))
    assert_true(outcome.is_ok(), "an unconditional put commits: " + key)
    return outcome.commit().revision


def _has(store: SqliteStore[ManualClock], key: String) raises -> Bool:
    """Whether `key` holds a live value."""
    return Bool(store.get(key))


def _journal_is(path: String, first: UInt8, second: UInt8) raises -> Bool:
    """Whether bytes 18 and 19 of the file's header are `first` and `second`:
    1 and 1 in a rollback journal mode, 2 and 2 in WAL."""
    var contents = Path(path).read_bytes()
    return contents[18] == first and contents[19] == second


def _foreign(path: String) raises:
    """Makes `path` a SQLite file that is another application's database."""
    var conn = Connection(path)
    _ = conn.exec0("CREATE TABLE t (x)")
    _ = conn^


def _clean_backup(dir: String, name: String, clock: ManualClock) raises -> String:
    """A state store file that is not in WAL mode, made by the backup of a
    closed store holding the key `k`."""
    var store = _open(dir + "/state.db", clock)
    _ = _put(store, "k", "v")
    _ = store^
    var file = dir + "/" + name
    _ = backup(dir + "/state.db", file)
    return file^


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


def _take_refusal(db: String) -> Optional[SqliteError]:
    """Why a tool's lock on `db` is refused, or `None`."""
    try:
        var lock = StoreLock.take(db)
        _ = lock^
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _held_refusal(db: String) -> Optional[SqliteError]:
    """Why the probe of the lock of `db` fails, or `None`."""
    try:
        _ = StoreLock.is_held(db)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _root_page(mut conn: Connection, name: String) raises -> Int64:
    """The root page of the index `name`."""
    var params = List[DbValue]()
    params.append(text(name))
    var row = conn.one("SELECT rootpage FROM sqlite_master WHERE name = ?1", params)
    return row.get_int8(0)


def _damage(file: String) raises:
    """Swaps the root pages of two indexes, so each index holds the other
    table's rows: the file still opens and reads, and only `integrity_check`
    sees it."""
    var conn = Connection(file)
    _ = conn.exec0("CREATE TABLE t1 (a)")
    _ = conn.exec0("CREATE TABLE t2 (a)")
    _ = conn.exec0("CREATE INDEX i1 ON t1 (a)")
    _ = conn.exec0("CREATE INDEX i2 ON t2 (a)")
    _ = conn.exec0("INSERT INTO t1 VALUES (1), (2), (3)")
    _ = conn.exec0("INSERT INTO t2 VALUES (10), (20), (30), (40)")
    var one = _root_page(conn, "i1")
    var two = _root_page(conn, "i2")
    _ = conn.exec0("PRAGMA writable_schema = ON")
    var params = List[DbValue]()
    params.append(integer(one))
    params.append(integer(two))
    _ = conn.exec(
        "UPDATE sqlite_master SET rootpage = CASE name WHEN 'i1' THEN ?2 ELSE ?1"
        " END WHERE name IN ('i1', 'i2')",
        params,
    )
    _ = conn^


def _linked() raises -> String:
    """A directory with the state file's directory `real/`, a link `alias` to
    it, and a link `link.db` to `real/state.db`."""
    var dir = _scratch()
    mkdir(dir + "/real")
    symlink("real", dir + "/alias")
    symlink("real/state.db", dir + "/link.db")
    return dir^


def _spellings() -> List[String]:
    """The names a state file in `real/` is given in a `_linked` directory."""
    var out = List[String]()
    out.append("real/state.db")
    out.append("link.db")
    out.append("alias/state.db")
    out.append("real/../real/state.db")
    return out^


def _one_lock_for_every_name(dir: String, by: String) raises:
    """Whether a store opened on `by` holds the lock of every other name of the
    file, and a tool's lock on any of them keeps the store from opening by
    `by`."""
    var clock = ManualClock()
    var spellings = _spellings()
    var store = _open(dir + "/" + by, clock)
    for i in range(len(spellings)):
        var db = dir + "/" + spellings[i]
        var what = by + ", " + spellings[i]
        assert_true(StoreLock.is_held(db), what + ": the store holds it")
        var refused = _need(_take_refusal(db), what)
        assert_true(refused.is_locked(), what + ": got " + String(refused))
    _ = store^
    var resolved = realpath(dir) + "/real/state.db.lock"
    for i in range(len(spellings)):
        var what = spellings[i] + " keeps " + by + " shut"
        var lock = StoreLock.take(dir + "/" + spellings[i])
        var refused = _need(_open_refusal(dir + "/" + by, clock), what)
        assert_true(refused.is_locked(), what + ": got " + String(refused))
        assert_equal(lock.lock_file(), resolved, spellings[i])


def test_a_backup_of_an_open_store_is_one_checked_file_with_every_commit() raises:
    """A backup taken while the store is open reads through its write-ahead
    log (both commits are in the copy), leaves the copy a single file in a
    rollback journal mode with no log or journal beside it, returns a summary
    of the copy that the check gives again, and the copy opens as a store with
    its keys. Catches a backup that misses the groups still in the log, one
    left in WAL mode, and a summary that does not read the copy."""
    var dir = _scratch()
    var clock = ManualClock()
    var store = _open(dir + "/state.db", clock)
    _ = _put(store, "a", "1")
    var head = _put(store, "b", "2")
    assert_true(
        exists(dir + "/state.db-wal"),
        "the commits are in the log, so the backup must read through it",
    )

    var copy = dir + "/copy.db"
    var summary = backup(dir + "/state.db", copy)
    assert_equal(summary.epoch, store.epoch(), "the summary's epoch")
    assert_equal(summary.head, head.n, "the summary's head")
    assert_equal(summary.keys, UInt64(2), "the summary's key count")
    assert_true(_journal_is(copy, 1, 1), "a single file")
    assert_false(exists(dir + "/copy.db-wal"), "no log beside the copy")
    assert_false(exists(dir + "/copy.db-journal"), "no journal beside the copy")
    var checked = check_backup(copy)
    assert_true(checked == summary, "the check reads the summary again")
    _ = store^

    var restored = _open(copy, clock)
    var a = restored.get("a")
    assert_true(Bool(a), "the copy holds a")
    assert_true(a.value().value == _bytes("1"), "the value of a")
    var b = restored.get("b")
    assert_true(Bool(b), "the copy holds b")
    assert_true(b.value().value == _bytes("2"), "the value of b")
    _ = restored^
    _remove_tree(dir)


def test_a_backup_refuses_what_it_cannot_copy() raises:
    """A backup of a file that is not there is an SQLite refusal naming the
    file, and makes neither the source nor the copy; a backup of another
    application's database is refused as not a state store and writes nothing.
    Catches a backup that creates the state file it was pointed at, or copies
    a file that is not a state store."""
    var dir = _scratch()
    var missing = dir + "/missing.db"
    var refused = _need(_backup_refusal(missing, dir + "/out.db"), "no file")
    assert_true(refused.is_sqlite(), "got " + String(refused))
    assert_true("missing.db" in String(refused), "got " + String(refused))
    assert_false(exists(missing), "the backup never creates its source")
    assert_false(exists(dir + "/out.db"), "no copy of a missing file")

    var foreign = dir + "/foreign.db"
    _foreign(foreign)
    var other = _need(_backup_refusal(foreign, dir + "/out.db"), "foreign")
    assert_true(other.is_not_a_state_store(), "got " + String(other))
    assert_false(exists(dir + "/out.db"), "nothing is written for it")
    _remove_tree(dir)


def test_the_check_takes_only_a_whole_intact_state_store() raises:
    """The check passes a good single-file backup and creates nothing beside
    it; refuses a missing file as an I/O failure naming it, a file that is not a
    database, a header cut short, a WAL-mode file, another application's
    database (schema version 0), and a file whose index pages are swapped (as
    damaged, naming the file). Catches a check that passes a file a restore
    must not take whole, or creates a file beside the one it reads."""
    var dir = _scratch()
    var clock = ManualClock()
    var good = _clean_backup(dir, "good.db", clock)
    var before = _names(dir)
    assert_equal(check_backup(good).keys, UInt64(1), "the good backup's keys")
    var after = _names(dir)
    assert_equal(len(after), len(before), "the check creates nothing")
    for i in range(len(before)):
        assert_equal(after[i], before[i], "the check creates nothing")

    var missing = _need(_check_refusal(dir + "/missing.db"), "missing")
    assert_true(missing.is_io(), "got " + String(missing))
    assert_true("missing.db" in String(missing), "got " + String(missing))

    var garbage = dir + "/garbage.db"
    var junk = List[UInt8]()
    for _ in range(4096):
        junk.append(UInt8(ord("x")))
    Path(garbage).write_bytes(Span(junk))
    var not_sqlite = _need(_check_refusal(garbage), "garbage")
    assert_true(
        "not a SQLite database" in String(not_sqlite), "got " + String(not_sqlite)
    )
    var header = _bytes("SQLite format 3")
    header.append(UInt8(0))
    Path(garbage).write_bytes(Span(header))
    var short = _need(_check_refusal(garbage), "a header cut short")
    assert_true(short.is_not_a_state_store(), "got " + String(short))

    var live = dir + "/state.db"
    assert_true(_journal_is(live, 2, 2), "the live file is in WAL mode")
    var wal = _need(_check_refusal(live), "WAL mode")
    assert_true("WAL-mode" in String(wal), "got " + String(wal))

    var foreign = dir + "/foreign.db"
    _foreign(foreign)
    var alien = _need(_check_refusal(foreign), "foreign")
    assert_true("schema version 0" in String(alien), "got " + String(alien))

    var damaged = dir + "/damaged.db"
    var good_bytes = Path(good).read_bytes()
    Path(damaged).write_bytes(Span(good_bytes))
    _damage(damaged)
    var hurt = _need(_check_refusal(damaged), "damaged")
    assert_true(hurt.is_not_a_state_store(), "got " + String(hurt))
    assert_true("damaged" in String(hurt), "got " + String(hurt))
    assert_true("damaged.db" in String(hurt), "names the file: " + String(hurt))
    _remove_tree(dir)


def test_the_tool_lock_is_the_stores_lock() raises:
    """The probe reads a file nobody has opened as free and makes no lock file;
    an open store holds the lock a tool's take is refused on; the lock is free
    again when the store ends; a tool's lock records the state file as named
    and its lock file as resolved, shows as held, and keeps a store from
    opening; a lock under a path that is a file is an I/O failure naming the
    lock of the file; a directory that does not exist has no lock in it.
    Catches a lock that is not the store's own (a restore could then run under
    a live frontend), and a probe that is wrong or creates the lock file."""
    var dir = _scratch()
    var clock = ManualClock()
    var db = dir + "/state.db"
    assert_false(StoreLock.is_held(db), "no lock file: nobody holds it")
    assert_false(exists(db + ".lock"), "the probe creates nothing")

    var store = _open(db, clock)
    assert_true(StoreLock.is_held(db), "an open store holds it")
    var taken = _need(_take_refusal(db), "the store holds it")
    assert_true(taken.is_locked(), "got " + String(taken))
    _ = store^
    assert_false(StoreLock.is_held(db), "released with the store")

    var lock = StoreLock.take(db)
    var resolved = realpath(dir) + "/state.db.lock"
    assert_equal(lock.db(), db, "the file as named")
    assert_equal(lock.lock_file(), resolved, "the lock file as resolved")
    assert_true(StoreLock.is_held(db), "a tool's lock shows as held")
    var held = _need(_open_refusal(db, clock), "held by the tool")
    assert_true(held.is_locked(), "got " + String(held))
    _ = lock^
    var reopened = _open(db, clock)
    _ = reopened^

    var file = dir + "/a-file"
    Path(file).write_text("")
    var not_a_dir = _need(_held_refusal(file + "/state.db"), "not a directory")
    assert_true(not_a_dir.is_io(), "got " + String(not_a_dir))
    assert_true("the lock of " in String(not_a_dir), "got " + String(not_a_dir))
    assert_true("a-file/state.db" in String(not_a_dir), "got " + String(not_a_dir))
    assert_false(
        StoreLock.is_held(dir + "/no-dir/state.db"),
        "a directory that does not exist has no lock in it",
    )
    _remove_tree(dir)


def test_every_name_of_a_state_file_has_one_lock() raises:
    """A store opened by a link to the state file, by its own path, or by a path
    through a linked directory holds the lock every other name of the file
    shares, and a tool's lock on any name keeps the store from opening by any
    other. Catches a lock keyed by the name a process was given rather than the
    file it names: a restore given the file's own path would take a lock of its
    own and replace the file under the live writer."""
    var by_names = List[String]()
    by_names.append("link.db")
    by_names.append("real/state.db")
    by_names.append("alias/state.db")
    for i in range(len(by_names)):
        var dir = _linked()
        _one_lock_for_every_name(dir, by_names[i])
        _remove_tree(dir)


def test_a_link_to_a_file_not_made_yet_locks_the_file_it_names() raises:
    """A tool's lock taken through a link to a state file that does not exist
    yet makes no state file, shows as the lock of the file's own name, and the
    store opened through the link then makes that file. Catches a first open
    through a link keyed by the link's name: the file the store creates is the
    link's target, whose own name must be locked."""
    var dir = _linked()
    var clock = ManualClock()
    var lock = StoreLock.take(dir + "/link.db")
    assert_false(exists(dir + "/real/state.db"), "the lock makes no state file")
    assert_true(StoreLock.is_held(dir + "/real/state.db"), "the file's own name")
    _ = lock^
    var store = _open(dir + "/link.db", clock)
    _ = _put(store, "k", "v")
    assert_true(
        exists(dir + "/real/state.db"), "the store made the file the link names"
    )
    assert_true(StoreLock.is_held(dir + "/alias/state.db"), "the store holds it")
    _ = store^
    _remove_tree(dir)


def main() raises:
    test_a_backup_of_an_open_store_is_one_checked_file_with_every_commit()
    test_a_backup_refuses_what_it_cannot_copy()
    test_the_check_takes_only_a_whole_intact_state_store()
    test_the_tool_lock_is_the_stores_lock()
    test_every_name_of_a_state_file_has_one_lock()
    test_a_link_to_a_file_not_made_yet_locks_the_file_it_names()
    print("test_sqlite_backup: PASS")
