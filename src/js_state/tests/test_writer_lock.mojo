# =============================================================================
# test_writer_lock.mojo: the writer lock on SQLite: the `flock` on
# `<file>.lock` that a store holds while it is open (`StoreLock`), taken once
# through `WriterLock.acquire`, and adopted by `SqliteStore.open_locked` so the
# file stays locked from before the open until the store is dropped.
#
# The ported tests of crates/js-state/tests/sqlite_writer_lock.rs
# (`the_writer_lock_is_released_when_the_holder_ends`,
# `a_second_acquire_on_the_same_store_is_refused_as_held`,
# `open_locked_on_a_held_writer_lock_succeeds_where_open_is_refused_as_locked`,
# `open_locked_refuses_a_lock_taken_on_another_file`,
# `a_second_acquire_is_still_refused_while_the_store_opened_by_open_locked_is_alive`,
# `a_lock_that_cannot_be_tried_is_a_failure_that_names_the_file`).
#
# Differences from the Rust tests:
# - `WriterLock.probe` is not ported (it needs `kill(pid, 0)`), so the probe
#   tests are not here;
# - the text of a lock that cannot be tried because the file's directory is
#   missing is the text of the call that failed, which the Rust test pins as
#   the operating system's own words; here the test pins the file's path in
#   front of it and the sentence round it, and that it is a failure and not a
#   held lock;
# - every store runs on a komira `ManualClock`;
# - a test removes its directory when it ends; one that fails leaves it.
# =============================================================================

from std.os import link, listdir, remove, rmdir
from std.os.path import exists, isdir, islink, realpath
from std.pathlib import Path
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_state import Cond, LockRefused, Revision, Txn, WriterLock
from js_state.sqlite import Options, SqliteError, SqliteStore, StoreLock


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


def _acquire_refusal(path: String) -> Optional[LockRefused]:
    """Why the writer lock of the state file `path` is not given, or `None`."""
    try:
        var lock = WriterLock.acquire(path)
        _ = lock^
    except e:
        return Optional[LockRefused](e.copy())
    return None


def _open_locked_refusal(
    path: String, var lock: WriterLock, clock: ManualClock
) -> Optional[SqliteError]:
    """Why `open_locked` of `path` under `lock` is refused, or `None`."""
    try:
        var store = SqliteStore[ManualClock].open_locked(
            path, lock^, clock.copy(), Options.default()
        )
        _ = store^
    except e:
        return Optional[SqliteError](e.copy())
    return None


def _need_lock(refused: Optional[LockRefused], what: String) raises -> LockRefused:
    """The refusal in `refused`; the test fails, naming `what`, when the lock
    that should have been refused was given."""
    if not refused:
        raise Error(what + ": expected a refusal, the lock was given")
    return refused.value().copy()


def test_the_writer_lock_is_released_when_the_holder_ends() raises:
    """The lock shows as held while its holder lives, is free after the holder
    is dropped, and is given again. Catches a lock whose `flock` outlives the
    value (the next writer's start refused as held though the holder has
    ended)."""
    var dir = _scratch()
    var db = dir + "/state.db"
    var first = WriterLock.acquire(db)
    assert_true(StoreLock.is_held(db), "held while alive")
    _ = first^
    assert_false(StoreLock.is_held(db), "free after the drop")
    var again = WriterLock.acquire(db)
    _ = again^
    _remove_tree(dir)


def test_a_second_acquire_on_the_same_store_is_refused_as_held() raises:
    """A second acquire of the same file is refused as held, also when the
    file is named another way (`dir/./state.db`); the refusal reads as the Rust
    one; the lock's text form is `WriterLock { backend: "sqlite", .. }`.
    Catches a lock that is not taken, and one taken beside the spelling of the
    path instead of the file's one name (a second writer naming the file
    another way would get its own)."""
    var dir = _scratch()
    var held = WriterLock.acquire(dir + "/state.db")
    var same = _need_lock(_acquire_refusal(dir + "/state.db"), "the same name")
    assert_true(same.is_held(), "got " + String(same))
    assert_equal(
        String(same),
        "another process holds the store's writer lock",
        "the text of a held lock",
    )
    var other = _need_lock(_acquire_refusal(dir + "/./state.db"), "another spelling")
    assert_true(other.is_held(), "got " + String(other))
    assert_equal(
        String(held), 'WriterLock { backend: "sqlite", .. }', "the lock's text form"
    )
    _ = held^
    _remove_tree(dir)


def test_open_locked_on_a_held_writer_lock_succeeds_where_open_is_refused() raises:
    """With the writer lock held, the plain open of the file is refused as
    locked, and `open_locked` under that lock opens the store, at epoch 1,
    which commits and reads. Catches an `open_locked` that takes a second
    `flock` (refused as locked while the writer lock is held) instead of
    adopting the one it is given; and shows the plain open is refused while
    the writer lock is held, so the adopt path is the only one."""
    var dir = _scratch()
    var clock = ManualClock()
    var db = dir + "/state.db"
    var lock = WriterLock.acquire(dir + "/./state.db")
    var refused = _need(_open_refusal(db, clock), "the plain open is refused")
    assert_true(refused.is_locked(), "got " + String(refused))
    var store = SqliteStore[ManualClock].open_locked(
        db, lock^, clock.copy(), Options.default()
    )
    assert_equal(store.epoch(), UInt64(1), "the first open of the file")
    _ = _put(store, "k", "v")
    assert_true(_has(store, "k"), "the store reads what it committed")
    _ = store^
    _remove_tree(dir)


def test_open_locked_refuses_a_lock_taken_on_another_file() raises:
    """`open_locked` given the lock of another file is refused as not that
    file's lock, with the exact text (the file as named, and its own lock file
    as resolved from its directory), and the refused lock is released: neither
    file shows as held. Catches an `open_locked` that accepts any lock (the
    store would run with its own file unlocked, beside a second writer), and
    one that keeps a refused lock held."""
    var dir = _scratch()
    var clock = ManualClock()
    var first = dir + "/first.db"
    var second = dir + "/second.db"
    var lock = WriterLock.acquire(first)
    var refused = _need(
        _open_locked_refusal(second, lock^, clock), "another file's lock is refused"
    )
    assert_true(refused.is_not_this_files_lock(), "got " + String(refused))
    # The file does not exist yet: its one name is its directory's, resolved,
    # and its own.
    var own_lock = realpath(dir) + "/second.db.lock"
    assert_equal(
        String(refused),
        "state file "
        + second
        + ": the writer lock given is not this file's lock ("
        + own_lock
        + ")",
    )
    assert_false(StoreLock.is_held(first), "the refused lock was released")
    assert_false(StoreLock.is_held(second), "nothing was left holding the other file")
    _remove_tree(dir)


def test_a_second_acquire_is_still_refused_while_the_open_locked_store_is_alive() raises:
    """While the store opened by `open_locked` lives, a second acquire is
    refused as held; once it is dropped the lock is given. Catches a store that
    lets the lock go while it is alive (a second writer could then start on the
    file), and one that keeps it after its drop."""
    var dir = _scratch()
    var clock = ManualClock()
    var db = dir + "/state.db"
    var lock = WriterLock.acquire(db)
    var store = SqliteStore[ManualClock].open_locked(
        db, lock^, clock.copy(), Options.default()
    )
    var refused = _need_lock(_acquire_refusal(db), "the store holds the lock")
    assert_true(refused.is_held(), "got " + String(refused))
    _ = store^
    var next = WriterLock.acquire(db)
    _ = next^
    _remove_tree(dir)


def test_a_lock_that_cannot_be_tried_is_a_failure_that_names_the_file() raises:
    """A lock on a file in a directory that does not exist is a failure (not
    a held lock) whose text starts with the file's path and has the sentence
    of the Rust error round it; a lock on a file with a second hard link is a
    failure with the exact text of the hard-link refusal. Catches a failure to
    try the lock reported as held (a caller would wait for a holder that does
    not exist) or without the file it was about."""
    var dir = _scratch()
    var missing = dir + "/absent/state.db"
    var failed = _need_lock(_acquire_refusal(missing), "no directory")
    assert_true(failed.is_failed(), "a failure, not a held lock: " + String(failed))
    var prefix = missing + ": "
    assert_true(
        failed.message.startswith(prefix), "names the file: " + failed.message
    )
    assert_true(
        failed.message.byte_length() > prefix.byte_length(), "says what failed: " + failed.message
    )
    assert_equal(
        String(failed),
        "the store's writer lock could not be taken: " + failed.message,
        "the sentence round the failure",
    )

    var db = dir + "/state.db"
    Path(db).write_text("")
    link(db, dir + "/again.db")
    var linked = _need_lock(_acquire_refusal(db), "a second name")
    assert_true(linked.is_failed(), "got " + String(linked))
    assert_equal(
        String(linked),
        "the store's writer lock could not be taken: state file "
        + db
        + " has 2 names (hard links); give the file one name, so one lock covers it",
    )
    _remove_tree(dir)


def main() raises:
    test_the_writer_lock_is_released_when_the_holder_ends()
    test_a_second_acquire_on_the_same_store_is_refused_as_held()
    test_open_locked_on_a_held_writer_lock_succeeds_where_open_is_refused()
    test_open_locked_refuses_a_lock_taken_on_another_file()
    test_a_second_acquire_is_still_refused_while_the_open_locked_store_is_alive()
    test_a_lock_that_cannot_be_tried_is_a_failure_that_names_the_file()
    print("test_writer_lock: PASS")
