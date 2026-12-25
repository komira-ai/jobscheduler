# =============================================================================
# restore.mojo: the offline restore: replaces a state file with a backup of
# one, under the lock, and moves the epoch past both.
#
# The port of crates/js-state/src/sqlite/restore.rs.
#
# Differences from the Rust code:
# - The `prepare` closure of `restore_locked` is the trait `StagePrepare`
#   (Mojo has no `&dyn Fn`); an `Error` it raises becomes `SqliteError.io`
#   of its text. `restore` passes a private `StagePrepare` that does nothing.
# - The staged copy is written with komira's `RawWriteFd.open_truncate`
#   (mode 0644 less the umask) in chunks of one MiB, where Rust's `fs::copy`
#   keeps the backup's mode; a caller that needs another owner or mode gives
#   it in `prepare`, as the Rust doc says.
# - The directory sync after the rename is `libc.posix_io.fsync_dir`, the
#   rename is komira's `log.engine.fs_ops.rename_path`.
# - The restore opens the staged copy and the replaced file read-write through
#   komira's connection, as Rust does; the network filesystem refusal is not
#   ported (komira's `libc` has no `statfs`).
# - The text of an I/O failure is komira's or the standard library's text.
# =============================================================================

from std.io import FileHandle
from libc.posix_io import RawWriteFd, fsync_dir
from log.engine.fs_ops import rename_path
from std.os import remove
from std.os.path import exists

from ._sql import Connection
from .error import SqliteError
from .guard import StoreLock
from .schema import (
    bump_epoch as _bump_epoch,
    configure as _configure,
    epoch as _epoch,
    integrity_check as _integrity_check,
    require_state_store as _require_state_store,
)

# How many bytes one read of the backup takes.
comptime _CHUNK: Int = 1 << 20


trait StagePrepare:
    """What `restore_locked` does to the staged copy before it is renamed over
    the state file (give it its owner and mode)."""

    def prepare(mut self, staging: String) raises:
        """Works on the staged copy `staging` (`<file>.restoring`, checked,
        its epoch stamped, closed). An `Error` fails the restore and nothing is
        replaced."""
        ...


struct _LeaveAsCopied(StagePrepare):
    """The staged copy as the copy left it."""

    def __init__(out self):
        pass

    def prepare(mut self, staging: String) raises:
        """Does nothing."""
        pass


def restore(backup: String, dest: String) raises SqliteError -> UInt64:
    """Replaces the state file `dest` with a copy of `backup`, which must be a
    state store (a file `sqlite3 .backup` wrote from one, or a copy of the
    file taken while no process held it). The file in `dest` is dropped, with
    any journal beside it. The epoch of the restored file becomes one past the
    larger of the backup's and the one `dest` held, so a restored file cannot
    resume leases the replaced one issued; that epoch is returned, and the
    store's next start bumps it again.

    Raises `SqliteError.locked` while a process has `dest` open (the restore
    is offline); `SqliteError.not_a_state_store` when `backup` is not a state
    store; otherwise the failing call's error. `dest` is untouched when the
    restore fails before it replaces the file."""
    try:
        return _restore_into(backup, dest)
    except e:
        raise e.at(dest)


def _restore_into(backup: String, dest: String) raises SqliteError -> UInt64:
    var lock = StoreLock.take(dest)
    var prepare = _LeaveAsCopied()
    var restored = _restore_with(backup, dest, prepare)
    # The lock is held until here: it is read after the restore.
    _ = lock^
    return restored


def restore_locked[
    P: StagePrepare
](lock: StoreLock, backup: String, mut prepare: P) raises SqliteError -> UInt64:
    """`restore` under a lock the caller already holds, so that it can work on
    the file before the restore under the same lock (keep a copy of it).
    `prepare` is given the staged copy (`<file>.restoring`, checked, its epoch
    stamped, closed) just before it is renamed over the file, to give it its
    owner and mode; when it fails, nothing is replaced.

    Raises as `restore`, less the lock's; and `prepare`'s `Error` as
    `SqliteError.io`."""
    try:
        return _restore_with(backup, lock.db(), prepare)
    except e:
        raise e.at(lock.db())


def _prepared[
    P: StagePrepare
](mut prepare: P, staging: String) raises SqliteError:
    """Runs `prepare` on the staged copy; its `Error` is an `IO` error."""
    try:
        prepare.prepare(staging)
    except e:
        raise SqliteError.io(String(e))


def _restore_with[
    P: StagePrepare
](backup: String, dest: String, mut prepare: P) raises SqliteError -> UInt64:
    var staging = dest + ".restoring"
    var restored: UInt64 = 0
    try:
        restored = _stage(backup, dest, staging)
        _prepared(prepare, staging)
        _install(staging, dest)
    except e:
        # Best effort: a failed restore leaves no staging copy behind.
        try:
            remove(staging)
        except:
            pass
        raise e.copy()
    return restored


def _remove_if_present(path: String) raises SqliteError:
    """Removes the file `path`; an absent file is as good as a removed one."""
    if not exists(path):
        return
    try:
        remove(path)
    except e:
        raise SqliteError.io(String(e))


def _remove_journals(file: String) raises SqliteError:
    """Removes the write-ahead log and its shared memory beside `file`."""
    _remove_if_present(file + "-wal")
    _remove_if_present(file + "-shm")


def _parent_of(path: String) -> String:
    """The directory `path` is in; `.` when it has none."""
    var cut = path.rfind("/")
    if cut < 0:
        return String(".")
    if cut == 0:
        return String("/")
    return String(path[byte=0:cut])


def _install(staging: String, dest: String) raises SqliteError:
    """Moves the staged file over `dest`, after the journal of the file it
    replaces is gone (a journal left beside a different file would be
    replayed into it)."""
    _remove_journals(dest)
    try:
        rename_path(staging, dest)
        fsync_dir(_parent_of(dest))
    except e:
        raise SqliteError.io(String(e))


def _copy_file(src: String, dst: String) raises:
    """Copies the bytes of `src` to `dst`, which it creates or empties."""
    var input = FileHandle(src, "r")
    var output = RawWriteFd.open_truncate(dst)
    while True:
        var chunk = input.read_bytes(_CHUNK)
        if len(chunk) == 0:
            break
        output.write_bytes(Span(chunk))
    output.close()
    input.close()


def _copied(backup: String, staging: String) raises SqliteError:
    """`_copy_file` with its failure as an `IO` error of the backup."""
    try:
        _copy_file(backup, staging)
    except e:
        raise SqliteError.io(String(e)).at(backup)


def _open(path: String) raises SqliteError -> Connection:
    """A connection to the existing file `path`."""
    try:
        return Connection(path)
    except e:
        raise SqliteError.sqlite(String(e))


def _epoch_of(file: String) raises SqliteError -> UInt64:
    """The epoch the state file `file` records."""
    var conn = _open(file)
    return _epoch(conn)


def _stage(
    backup: String, dest: String, staging: String
) raises SqliteError -> UInt64:
    """Copies `backup` to `staging`, checks it, stamps its epoch and folds its
    journal in, so that one file is all there is to move. A log a restore that
    died left beside the staged name goes first: opening the copy would replay
    it into the copy."""
    _remove_journals(staging)
    _copied(backup, staging)
    var replaced: UInt64 = 0
    if exists(dest):
        replaced = _epoch_of(dest)
    var conn = _open(staging)
    _configure(conn)
    try:
        _require_state_store(conn)
    except e:
        raise e.at(backup)
    var integrity = _integrity_check(conn)
    if integrity != "ok":
        raise SqliteError.not_a_state_store(
            backup + ": the backup is damaged (" + integrity + ")"
        )
    var restored = _bump_epoch(conn, replaced)
    try:
        _ = conn.exec0("PRAGMA wal_checkpoint(TRUNCATE)")
    except e:
        raise SqliteError.sqlite(String(e))
    return restored
