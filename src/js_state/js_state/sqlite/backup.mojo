# =============================================================================
# backup.mojo: the online backup of a state file, and the check of a backup
# before it is restored.
#
# The port of crates/js-state/src/sqlite/backup.rs. The backup is
# `VACUUM INTO`: one read transaction on its own connection, so in WAL mode it
# sees one committed state (the groups in the write-ahead log included) while
# the store goes on writing, and it never blocks the writer. A backup is a
# single file: it is turned to the rollback journal before it is checked, so no
# write-ahead log beside it holds part of it, and reading it creates no file.
#
# Differences from the Rust code:
# - komira's `SqliteDatabase` always opens read-write and creating, with no
#   read-only mode. `backup` therefore refuses a missing source before it
#   connects (so the source is never created), with the text SQLite gives
#   (`unable to open database file`); `check_backup` opens the backup
#   read-write instead of read-only, after its header read proved the file is
#   there, and changes nothing in it.
# - The path of the copy is spliced into the `VACUUM INTO` text with its single
#   quotes doubled, as the driver binds nothing in that statement; the Rust
#   code binds it.
# - The "backup's path is not UTF-8" refusal is not ported: a Mojo `String` is
#   always UTF-8.
# - The busy timeout of the source is set with `PRAGMA busy_timeout`, which is
#   what `sqlite3_busy_timeout` sets.
# - The text of an I/O failure is komira's or the standard library's text.
# =============================================================================

from std.io import FileHandle
from libc.posix_io import fsync_path
from std.os.path import exists

from ._sql import Connection
from .error import SqliteError
from .schema import (
    BUSY_TIMEOUT_MS,
    epoch as _epoch,
    head as _head,
    integrity_check as _integrity_check,
    key_count as _key_count,
    require_state_store as _require_state_store,
    run as _run,
)

# How many bytes of a backup's header `check_backup` reads.
comptime _HEADER_LEN: Int = 100


@fieldwise_init
struct Summary(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a state file holds, as its backup's check reads it."""

    # The epoch the file records (the store's next open moves past it).
    var epoch: UInt64
    # The head revision: the last committed change.
    var head: UInt64
    # Rows in the key table, expired keys that were not reaped yet included.
    var keys: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.epoch == other.epoch
            and self.head == other.head
            and self.keys == other.keys
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the summary as Rust's `Debug` does."""
        writer.write(
            "Summary { epoch: ",
            self.epoch,
            ", head: ",
            self.head,
            ", keys: ",
            self.keys,
            " }",
        )


def backup(db: String, into: String) raises SqliteError -> Summary:
    """Writes a consistent copy of the state file `db` to `into`, which must
    not exist (or be empty), while a store may be writing `db`; syncs it and
    checks it as `check_backup` does. `db` is never created or changed: a
    missing `db` fails.

    Raises `SqliteError.not_a_state_store` when `db` is not a state store or
    the copy fails its check; otherwise the failing call's error."""
    try:
        _copy_into(db, into)
    except e:
        raise e.at(db)
    return check_backup(into)


def _open(path: String) raises SqliteError -> Connection:
    """A connection to the existing file `path`."""
    try:
        return Connection(path)
    except e:
        raise SqliteError.sqlite(String(e))


def _quoted(text: String) -> String:
    """`text` as a SQL string literal: in single quotes, each one doubled."""
    return "'" + text.replace("'", "''") + "'"


def _copy_into(db: String, into: String) raises SqliteError:
    # The connection would create a missing source: refuse it first, as
    # SQLite refuses to open a file that is not there.
    if not exists(db):
        raise SqliteError.sqlite(String("unable to open database file"))
    var source = _open(db)
    _run(source, "PRAGMA busy_timeout = " + String(BUSY_TIMEOUT_MS))
    _require_state_store(source)
    _run(source, "VACUUM INTO " + _quoted(into))
    _ = source^
    var copy = _open(into)
    _run(copy, "PRAGMA journal_mode = DELETE")
    _ = copy^
    try:
        fsync_path(into)
    except e:
        raise SqliteError.io(String(e))


def check_backup(file: String) raises SqliteError -> Summary:
    """Checks that `file` is a backup a restore can take whole: a single-file
    SQLite database (not in WAL mode, so no log beside it holds part of it)
    whose schema is the state store's and whose `integrity_check` is `ok`; and
    reads what it holds. The check itself creates no file beside `file`: a
    WAL-mode file is refused from its header before it is opened. It opens the
    file read-write, though, so a hot rollback journal left beside it would be
    rolled back (and removed) by that open; a backup holds none.

    Raises `SqliteError.not_a_state_store` when it is not one; otherwise the
    failing call's error. Every error's text starts with `<file>: `."""
    try:
        return _check(file)
    except e:
        raise e.at(file)


def _read_header(file: String) raises SqliteError -> List[UInt8]:
    """The first bytes of `file`, at most 100."""
    try:
        var handle = FileHandle(file, "r")
        var header = handle.read_bytes(_HEADER_LEN)
        handle^.close()
        return header^
    except e:
        raise SqliteError.io(String(e))


def _check(file: String) raises SqliteError -> Summary:
    var header = _read_header(file)
    _single_file(header)
    var conn = _open(file)
    _require_state_store(conn)
    var integrity = _integrity_check(conn)
    if integrity != "ok":
        raise SqliteError.not_a_state_store(
            "the file is damaged (" + integrity + ")"
        )
    var keys = _key_count(conn)
    var epoch = _epoch(conn)
    var head = _head(conn)
    return Summary(epoch, head, keys)


def _single_file(header: List[UInt8]) raises SqliteError:
    """Refuses a header that is not a SQLite database's, or one of a WAL-mode
    file (bytes 18 and 19, the write and read version, are 2 and 2 there; a
    rollback-journal file has 1 and 1)."""
    var text = String("SQLite format 3")
    var magic = text.as_bytes()
    var is_sqlite = len(header) >= 16 and header[15] == 0
    if is_sqlite:
        for i in range(15):
            if header[i] != magic[i]:
                is_sqlite = False
                break
    if not is_sqlite:
        raise SqliteError.not_a_state_store(String("not a SQLite database"))
    if len(header) < 20 or header[18] != 1 or header[19] != 1:
        raise SqliteError.not_a_state_store(
            String(
                "a WAL-mode file, which a log beside it may complete; a backup"
                " is a single file (take it with the online backup)"
            )
        )
