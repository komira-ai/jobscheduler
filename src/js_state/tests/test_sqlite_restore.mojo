# =============================================================================
# test_sqlite_restore.mojo: the offline restore of a backup over a state file,
# the restore under a lock the caller holds, and the refusal of a state file
# with a second name.
#
# The ported tests of crates/js-state/tests/sqlite_store.rs
# (`restore_replaces_the_file_and_moves_the_epoch_past_both`,
# `restore_creates_a_missing_file`, `restore_is_refused_while_the_store_is_open`,
# `restore_refuses_a_backup_that_is_not_a_state_store`,
# `restore_refuses_a_damaged_backup`) and of crates/js-state/tests/
# sqlite_backup.rs (`a_restore_drops_a_log_a_dead_restore_left`,
# `a_restore_stops_when_a_dead_restores_log_cannot_go`,
# `a_restore_under_the_lock_prepares_the_staged_copy_first`,
# `a_state_file_with_a_second_name_is_refused`).
#
# Differences from the Rust tests:
# - the backups are made with the package's `backup` (the Rust tests use
#   `VACUUM INTO`), and every store runs on a komira `ManualClock`;
# - the preparation of the staged copy is a struct that conforms to
#   `StagePrepare` (Rust passes a closure); the one that changes the staged
#   copy sets its modification time (komira's `set_file_mtime_ns`), which the
#   rename keeps, where the Rust test sets the file's permissions (the standard
#   library has no `chmod`, and this package makes no foreign calls);
# - a test removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import link, listdir, mkdir, remove, rmdir
from std.os.path import exists, isdir, islink
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from byte_buffer.file_identity import set_file_mtime_ns
from clock import ManualClock
from js_state import Cond, Revision, Txn
from js_state.sqlite import (
    Options,
    SqliteError,
    SqliteStore,
    StagePrepare,
    StoreLock,
    backup,
    restore,
    restore_locked,
)
from js_state.sqlite._sql import Connection
from libc.path_calls import lstat

# The modification time `_Touches` gives the staged copy, in nanoseconds since
# the Unix epoch.
comptime _STAGED_MTIME_NS = 1_500_000_000_000_000_000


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


@fieldwise_init
struct _Nothing(StagePrepare, Movable):
    """A preparation that leaves the staged copy as it is."""

    def prepare(mut self, staging: String) raises:
        """Does nothing."""
        pass


@fieldwise_init
struct _Fails(StagePrepare, Movable):
    """A preparation that fails."""

    def prepare(mut self, staging: String) raises:
        """Fails, whatever the file."""
        raise Error("the preparation failed")


@fieldwise_init
struct _Touches(StagePrepare, Movable):
    """A preparation that records the staged copy it is given and sets its
    modification time."""

    var seen: List[String]

    def prepare(mut self, staging: String) raises:
        """Records `staging` and sets its modification time."""
        self.seen.append(staging.copy())
        if not set_file_mtime_ns(staging, _STAGED_MTIME_NS):
            raise Error("the modification time of " + staging + " was not set")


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


def _backup_of(dir: String, name: String) raises -> String:
    """A backup of the closed state file `dir`/state.db, as `dir`/`name`."""
    var file = dir + "/" + name
    _ = backup(dir + "/state.db", file)
    return file^


def _restore_refusal(source: String, dest: String) -> Optional[SqliteError]:
    """Why the restore of `source` over `dest` is refused, or `None`."""
    try:
        _ = restore(source, dest)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _locked_restore_refusal(
    lock: StoreLock, source: String
) -> Optional[SqliteError]:
    """Why the restore of `source` under `lock`, with nothing to prepare, is
    refused, or `None`."""
    var prepare = _Nothing()
    try:
        _ = restore_locked(lock, source, prepare)
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _failing_restore_refusal(
    lock: StoreLock, source: String
) -> Optional[SqliteError]:
    """Why the restore of `source` under `lock`, whose preparation fails, is
    refused, or `None`."""
    var prepare = _Fails()
    try:
        _ = restore_locked(lock, source, prepare)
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


def test_restore_replaces_the_file_and_moves_the_epoch_past_both() raises:
    """A restore of a backup (epoch 1) over a file that has been opened three
    times returns epoch 4, past both, leaves no staging copy, the next open
    bumps it to 5, the backup's key is there and the replaced file's is gone,
    and a write after it commits. Catches a restore that lets the restored file
    reuse an epoch the replaced file issued: a daemon holding leases of that
    epoch would keep them."""
    var dir = _scratch()
    var clock = ManualClock()
    var first = _open(dir + "/state.db", clock)
    _ = _put(first, "kept", "1")
    _ = first^
    var saved = _backup_of(dir, "backup.db")

    for _ in range(2):
        var store = _open(dir + "/state.db", clock)
        _ = _put(store, "later", "2")
        _ = store^
    var live = dir + "/state.db"
    var epoch = restore(saved, live)
    assert_equal(epoch, UInt64(4), "past the backup's 1 and the replaced file's 3")
    assert_false(exists(dir + "/state.db.restoring"), "no staging copy is left")

    var store = _open(live, clock)
    assert_equal(store.epoch(), UInt64(5), "the next start bumps the epoch again")
    assert_true(_has(store, "kept"), "the backup's data is there")
    assert_false(_has(store, "later"), "the replaced file's data is gone")
    _ = _put(store, "after", "3")
    _ = store^
    _remove_tree(dir)


def test_restore_creates_a_missing_file() raises:
    """A restore into a directory with no state file makes it, at epoch 2 (the
    backup's 1 and one), holding the backup's key. Catches a restore into a
    place with no file yet."""
    var dir = _scratch()
    var clock = ManualClock()
    var first = _open(dir + "/state.db", clock)
    _ = _put(first, "kept", "1")
    _ = first^
    var saved = _backup_of(dir, "backup.db")
    var fresh = _scratch()
    var epoch = restore(saved, fresh + "/state.db")
    assert_equal(epoch, UInt64(2), "the backup's epoch and one")
    var store = _open(fresh + "/state.db", clock)
    assert_true(_has(store, "kept"), "the backup's data is there")
    _ = store^
    _remove_tree(dir)
    _remove_tree(fresh)


def test_restore_is_refused_while_the_store_is_open() raises:
    """A restore over a file a store has open is refused as locked, and the
    store's data is untouched. Catches a restore that runs while a frontend has
    the file: it would swap the file under a live writer."""
    var dir = _scratch()
    var clock = ManualClock()
    var store = _open(dir + "/state.db", clock)
    _ = _put(store, "k", "v")
    var other = _scratch()
    var source = _open(other + "/state.db", clock)
    _ = source^
    var saved = _backup_of(other, "backup.db")

    var refused = _need(_restore_refusal(saved, dir + "/state.db"), "the file is held")
    assert_true(refused.is_locked(), "got " + String(refused))
    assert_true(_has(store, "k"), "the live file is untouched")
    _ = store^
    _remove_tree(dir)
    _remove_tree(other)


def test_restore_refuses_a_backup_that_is_not_a_state_store() raises:
    """A restore of another application's database is refused as not a state
    store, naming the file; of a file of garbage, refused; of a file that is not
    there, an I/O failure naming it. No staging copy is left, and the live file
    survived every refusal. Catches a restore that destroys the live file for a
    backup that is not one."""
    var dir = _scratch()
    var clock = ManualClock()
    var first = _open(dir + "/state.db", clock)
    _ = _put(first, "k", "v")
    _ = first^
    var live = dir + "/state.db"

    var foreign = dir + "/foreign.db"
    _foreign(foreign)
    var alien = _need(_restore_refusal(foreign, live), "foreign")
    assert_true(alien.is_not_a_state_store(), "got " + String(alien))
    assert_true("foreign.db" in String(alien), "got " + String(alien))

    var garbage = dir + "/garbage.db"
    var junk = List[UInt8]()
    for _ in range(4096):
        junk.append(UInt8(ord("x")))
    Path(garbage).write_bytes(Span(junk))
    _ = _need(_restore_refusal(garbage, live), "garbage")

    var missing = _need(_restore_refusal(dir + "/missing.db", live), "missing")
    assert_true(missing.is_io(), "got " + String(missing))
    assert_true("missing.db" in String(missing), "got " + String(missing))

    assert_false(
        exists(dir + "/state.db.restoring"),
        "failed restores leave no staging copy",
    )
    var store = _open(live, clock)
    assert_true(_has(store, "k"), "the live file survived every refused restore")
    _ = store^
    _remove_tree(dir)


def test_restore_refuses_a_damaged_backup() raises:
    """A backup with pages overwritten is refused by the restore. Catches a
    backup with damaged pages being restored over a good file."""
    var dir = _scratch()
    var clock = ManualClock()
    var first = _open(dir + "/state.db", clock)
    var value = String("")
    for _ in range(200):
        value += "x"
    for n in range(200):
        var key = String(n)
        while key.byte_length() < 4:
            var joined = "0" + key
            key = joined^
        _ = _put(first, "key-" + key, value)
    _ = first^
    var saved = _backup_of(dir, "backup.db")
    var contents = Path(saved).read_bytes()
    var from_byte = len(contents) // 2
    for i in range(from_byte, from_byte + 2048):
        contents[i] = UInt8(0xFF)
    Path(saved).write_bytes(Span(contents))
    var refused = _need(_restore_refusal(saved, dir + "/state.db"), "a damaged backup")
    assert_true(
        refused.is_not_a_state_store() or refused.is_sqlite(),
        "got " + String(refused),
    )
    _remove_tree(dir)


def test_a_restore_drops_a_log_a_dead_restore_left() raises:
    """A restore under a lock removes a write-ahead log and a shared-memory file
    a restore that died left beside the staging name, so the restored file has
    the backup's rows and none replayed from that log, and no staging file is
    left. Catches a restore that opens its staged copy with the log of a dead
    restore beside it: SQLite would replay that log, another file's pages, into
    the copy."""
    var dir = _scratch()
    var clock = ManualClock()
    var source = _clean_backup(dir, "backup.db", clock)
    # A log with a commit in it, as a store has while it is open.
    var other = dir + "/other"
    mkdir(other)
    var store = _open(other + "/state.db", clock)
    _ = _put(store, "stale", "x")
    var live = dir + "/live.db"
    var log = Path(other + "/state.db-wal").read_bytes()
    assert_true(len(log) > 0, "the open store has commits in its log")
    Path(dir + "/live.db.restoring-wal").write_bytes(Span(log))
    var memory = List[UInt8]()
    for _ in range(32768):
        memory.append(UInt8(0xA5))
    Path(dir + "/live.db.restoring-shm").write_bytes(Span(memory))
    _ = store^

    var lock = StoreLock.take(live)
    var prepare = _Nothing()
    _ = restore_locked(lock, source, prepare)
    _ = lock^
    var left = List[String]()
    left.append("live.db.restoring-wal")
    left.append("live.db.restoring-shm")
    left.append("live.db.restoring")
    for i in range(len(left)):
        assert_false(exists(dir + "/" + left[i]), left[i] + " is gone")
    var restored = _open(live, clock)
    assert_true(_has(restored, "k"), "the backup's rows")
    assert_false(_has(restored, "stale"), "no replayed rows")
    _ = restored^
    _remove_tree(dir)


def test_a_restore_stops_when_a_dead_restores_log_cannot_go() raises:
    """A restore whose staging log is a directory (which cannot be removed
    as a file) is refused, restores nothing and stages nothing. Catches a stale
    log that cannot be removed being ignored: the restore must stop, not open
    the copy with it."""
    var dir = _scratch()
    var clock = ManualClock()
    var source = _clean_backup(dir, "backup.db", clock)
    var live = dir + "/live.db"
    mkdir(dir + "/live.db.restoring-wal")
    var lock = StoreLock.take(live)
    _ = _need(_locked_restore_refusal(lock, source), "cannot remove a directory")
    assert_false(exists(live), "nothing restored")
    assert_false(exists(dir + "/live.db.restoring"), "nothing staged")
    _ = lock^
    _remove_tree(dir)


def test_a_restore_under_the_lock_prepares_the_staged_copy_first() raises:
    """A restore under a held lock runs the preparation on the staged copy
    (`<file>.restoring`) before the rename: a preparation that fails refuses
    the restore with its text and the file's name, replaces nothing and leaves
    no staging copy; one that sets the staged copy's modification time is
    given that one path, and the file renamed in has that time; the next open
    has the epoch one past the restore's and the backup's key. Catches a
    restore under the caller's lock that skips the preparation, runs it on
    another file than the staged copy, or replaces the file when it fails."""
    var dir = _scratch()
    var clock = ManualClock()
    var source = _clean_backup(dir, "backup.db", clock)
    var live = dir + "/live.db"
    var lock = StoreLock.take(live)

    var failed = _need(_failing_restore_refusal(lock, source), "the preparation failed")
    assert_true("the preparation failed" in String(failed), "got " + String(failed))
    assert_true("live.db" in String(failed), "names the file: " + String(failed))
    assert_false(exists(live), "nothing replaced")
    assert_false(exists(dir + "/live.db.restoring"), "no staging copy left")

    var prepare = _Touches(List[String]())
    var epoch = restore_locked(lock, source, prepare)
    assert_equal(len(prepare.seen), 1, "the preparation ran once")
    assert_equal(prepare.seen[0], live + ".restoring", "on the staged copy")
    var stat = lstat(live)
    assert_true(Bool(stat), "the file is restored")
    assert_equal(
        stat.value().mtime_ns,
        _STAGED_MTIME_NS,
        "what the preparation did is what was renamed in",
    )
    _ = lock^
    var store = _open(live, clock)
    assert_equal(store.epoch(), epoch + 1, "the open bumps the restored epoch")
    assert_true(_has(store, "k"), "the backup's key")
    _ = store^
    _remove_tree(dir)


def test_a_state_file_with_a_second_name_is_refused() raises:
    """A store opened on either name of a file with two hard links is refused as
    hard-linked with its link count 2, as is a tool's lock; no lock file is made
    for the refused name; a directory is not a second name of a state file
    (whatever its refusal, it is not the hard-link one); with one name again the
    store opens and the lock is taken. Catches a store opened, or a tool lock
    taken, on a file with a second hard link: the lock is beside one name, so a
    process holding another name's lock would write the file a restore renames
    over, and acknowledged commits would be lost."""
    var dir = _scratch()
    var clock = ManualClock()
    var first = _open(dir + "/state.db", clock)
    _ = first^
    var db = dir + "/state.db"
    var other = dir + "/hl.db"
    link(db, other)
    var names = List[String]()
    names.append(db)
    names.append(other)
    for i in range(len(names)):
        var opened = _need(_open_refusal(names[i], clock), "opened " + names[i])
        assert_true(opened.is_hard_linked(), "got " + String(opened))
        assert_equal(opened.links, UInt64(2), "the link count")
        assert_true("hard links" in String(opened), String(opened))
        var locked = _need(_take_refusal(names[i]), "locked " + names[i])
        assert_true(locked.is_hard_linked(), "got " + String(locked))
    assert_false(exists(dir + "/hl.db.lock"), "refused before the lock")
    # A directory has several links of its own; it is not a second name of a
    # state file. It is one inside the test's directory: an open makes
    # `<name>.lock` beside its argument.
    var subdir = dir + "/a-directory"
    mkdir(subdir)
    var directory = _need(_open_refusal(subdir, clock), "a directory is no state file")
    assert_false(directory.is_hard_linked(), "got " + String(directory))
    remove(other)
    var one_name = _open(db, clock)
    _ = one_name^
    var lock = StoreLock.take(db)
    _ = lock^
    _remove_tree(dir)


def main() raises:
    test_restore_replaces_the_file_and_moves_the_epoch_past_both()
    test_restore_creates_a_missing_file()
    test_restore_is_refused_while_the_store_is_open()
    test_restore_refuses_a_backup_that_is_not_a_state_store()
    test_restore_refuses_a_damaged_backup()
    test_a_restore_drops_a_log_a_dead_restore_left()
    test_a_restore_stops_when_a_dead_restores_log_cannot_go()
    test_a_restore_under_the_lock_prepares_the_staged_copy_first()
    test_a_state_file_with_a_second_name_is_refused()
    print("test_sqlite_restore: PASS")
