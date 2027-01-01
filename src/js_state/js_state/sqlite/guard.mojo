# =============================================================================
# guard.mojo: what keeps one process on one state file: the lock beside it.
#
# The port of crates/js-state/src/sqlite/guard.rs. The lock is an `flock` on
# `<file>.lock`, taken without waiting, beside the file's one name (the
# canonical path), so every spelling of the file, a link to it or to its
# directory, names the same lock. A holder writes `<pid>@<micros>\n` into the
# lock file once it has the lock and empties the file before it lets the lock
# go, so a file written by the Rust store is read here and the reverse.
#
# Not ported (each is a Decision of the step that ports this package):
# - the network filesystem refusal (`NETWORK_FILESYSTEMS`, `filesystem_type`,
#   `refuse_network_filesystem`): komira's `libc` has no `statfs`;
# - `WriterLock.probe`, `LockState`, `LockHolder` and `WriterTarget`, which
#   `recorded_holder` is the SQLite half of: the update hook (step J32) calls
#   `recorded_holder` itself;
# - the test seam `probe_lock(db, probing)`: `StoreLock.is_held` is its only
#   caller.
#
# Differences from the Rust code:
# - The lock file is opened with komira's `RawWriteFd`, which has no
#   "read-write, create if absent, never truncate" open. The file is created
#   with `open_create_exclusive` when it is absent (and opened with
#   `open_existing_append` when that loses a race, or when it is there), so an
#   existing lock file is never truncated on open. The token is written after
#   the flock is taken: `ftruncate_size(0)` then `write_bytes` (the handle is
#   O_APPEND, so the bytes land at offset 0 of the emptied file), which leaves
#   the file holding exactly the token, as Rust's write at 0 then `set_len`
#   does. Drop empties it (`ftruncate_size(0)`), unlocks (`flock_unlock`) and
#   closes. A new file is created with komira's fixed mode 0644 (less the
#   umask), not 0600: komira's `libc` has no way to give a mode, and this port
#   makes no FFI call of its own.
# - `live_holder` finds a process by `/proc/<pid>` (Linux), where Rust sends
#   signal 0, which komira's `libc` has not: a process that exists is one
#   either way, a zombie included.
# - `recorded_holder` opens the lock file with the standard library, and a
#   failure to read it is that call's text, not the operating system's.
# - `StoreLock.is_held` opens the existing lock file for append (komira has no
#   read-only open), where Rust opens it for reading; it never creates it.
# - The pid in the token is read from the link `/proc/self` (Linux; 0 when it
#   cannot be read) and the microseconds from komira's `now_unix_us`, not from
#   a `SystemClock`.
# - The text of an I/O failure is komira's or the standard library's text, not
#   the operating system's `Display` text of an `io::Error`.
# - `canonical_db` resolves the directory with `realpath` and follows the last
#   name with `lstat` and `readlink`, as Rust does with `canonicalize`,
#   `symlink_metadata` and `read_link`. A directory that does not exist is an
#   `IO` error, as in Rust; `is_held` answers False for it (Rust matches the
#   `NotFound` kind) by checking that the directory is there.
# =============================================================================

from clock import now_unix_us
from libc.fd_calls import FlockAnswer, FlockMode, flock_try, flock_unlock
from libc.path_calls import FileKind, FileStat, lstat, readlink
from libc.posix_io import RawWriteFd
from std.os import stat
from std.os.path import exists, realpath

from .error import SqliteError

# How many symbolic links `canonical_db` follows from one name, as Linux does.
comptime _MAX_LINKS: Int = 40

# The file type bits of `st_mode`, and the one of a regular file.
comptime _S_IFMT: Int = 0o170000
comptime _S_IFREG: Int = 0o100000


def lock_path(db: String) -> String:
    """The lock file of the state file `db`: its name with `.lock` after it."""
    return db + ".lock"


def _trimmed(path: String) -> String:
    """`path` without trailing slashes and without a trailing `.` component
    (a lone `/` stays), as the components of a Rust path read."""
    var text = path
    while True:
        var n = text.byte_length()
        if n > 1 and text.as_bytes()[n - 1] == 0x2F:
            var cut = String(text[byte=0 : n - 1])
            text = cut^
            continue
        if n == 2 and text == "/.":
            text = String("/")
            continue
        if n > 2 and text.endswith("/."):
            var cut = String(text[byte=0 : n - 2])
            text = cut^
            continue
        break
    return text^


def dir_part(path: String) -> String:
    """The directory `path` is in: the text before its last `/` (`/` when that
    is the first character), and `.` when it has no `/`."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return String(".")
    if cut == 0:
        return String("/")
    return String(path[byte=0:cut])


def _has_no_name(text: String) -> Bool:
    """Whether the trimmed path ends in no file name: `/`, `.`, `..`, or a
    path ending in `/..`."""
    return (
        text == "/"
        or text == "."
        or text == ".."
        or text.endswith("/..")
        or text.byte_length() == 0
    )


def _resolved(path: String) raises SqliteError -> String:
    """`path` with every link and `..` resolved; it must exist."""
    try:
        return realpath(path)
    except e:
        raise SqliteError.io(String(e))


def _lstat_of(path: String) raises SqliteError -> Optional[FileStat]:
    """The facts of `path`, a link not followed; None when it is absent."""
    try:
        return lstat(path)
    except e:
        raise SqliteError.io(String(e))


def _target_of(path: String) raises SqliteError -> String:
    """The target of the symbolic link `path`."""
    try:
        return readlink(path)
    except e:
        raise SqliteError.io(String(e))


def canonical_db(db: String) raises SqliteError -> String:
    """The one name of the state file `db`, whichever spelling of it is given:
    its directory with every link and `..` resolved, and its own name,
    followed while it is a symbolic link (to a file that may not exist yet).
    Every name of one file gives the same path, so every process that opens it
    agrees on its lock.

    Raises `SqliteError.io` when the directory cannot be resolved (it does not
    exist), a link cannot be read, or more than 40 links follow one another (a
    loop)."""
    var path = db
    for _ in range(_MAX_LINKS + 1):
        var text = _trimmed(path)
        # No name (`/`, `.`, `..`): not a file, and whatever it is has no
        # links left.
        if _has_no_name(text):
            return _resolved(text)
        var name = String(text[byte = text.rfind("/").or_else(-1) + 1 :])
        var dir = _resolved(dir_part(text))
        var full = dir + name
        if dir != "/":
            full = dir + "/" + name
        var meta = _lstat_of(full)
        if not meta:
            return full^
        if meta.value().kind != FileKind.SYMLINK:
            return full^
        var target = _target_of(full)
        if target.startswith("/"):
            path = target^
        else:
            # A doubled slash after the root reads as one.
            path = dir + "/" + target
    raise SqliteError.io(
        db
        + ": more than "
        + String(_MAX_LINKS)
        + " symbolic links follow one another"
    )


def canonical_lock(db: String) raises SqliteError -> String:
    """The lock file of the state file `db`, by its one name
    (`canonical_db`)."""
    return lock_path(canonical_db(db))


def refuse_hard_link(db: String) raises SqliteError:
    """Refuses `db` when the file has more than one name: the lock is beside
    one name, so a process that opened the file by another would lock
    elsewhere. A file that does not exist yet has one name (the one it is
    created under); so has anything that is not a regular file (the open that
    follows says what is wrong)."""
    var links = 0
    try:
        var meta = stat(db)
        if (Int(meta.st_mode) & _S_IFMT) == _S_IFREG:
            links = Int(meta.st_nlink)
    except:
        return
    if links > 1:
        raise SqliteError.hard_linked(db, UInt64(links))


def _process_id() -> Int:
    """This process's id, read from the link `/proc/self`; 0 when it cannot be
    read (not Linux)."""
    try:
        return Int(readlink("/proc/self"))
    except:
        return 0


def _holder_token() -> String:
    """The token a holder writes into its lock file: this process's id and the
    time it took the lock, in microseconds since the Unix epoch, as
    `<pid>@<micros>` and a newline."""
    return (
        String(_process_id()) + "@" + String(Int(now_unix_us())) + "\n"
    )


struct LockFile(Movable):
    """A lock file with its `flock` held, released when this is dropped (or the
    process ends).

    An `flock` belongs to the open file description, not to the descriptor, and
    a description lives until every copy of the descriptor is closed. A process
    forked while the lock is held carries a copy until it execs, so closing the
    file would leave the state file locked for as long as that takes. Dropping
    unlocks first, which no copy outlives, so the state file can be opened
    again once the drop returns.

    A holder (what `take_lock` returns) has written its token into the file;
    dropping it empties the file before it unlocks, so the token is gone
    before another process can take the lock and write its own."""

    var _fd: RawWriteFd
    var _recorded: Bool
    var _path: String

    def __init__(out self, var fd: RawWriteFd, var path: String):
        self._fd = fd^
        self._recorded = False
        self._path = path^

    def __deinit__(deinit self):
        # An error leaves the token in the file, which then names a process
        # that is alive but no longer holds the lock, until that process ends.
        if self._recorded:
            try:
                self._fd.ftruncate_size(0)
            except:
                pass
        # An error leaves the close that follows to release the lock.
        try:
            flock_unlock(self._fd.raw())
        except:
            pass

    def path(self) -> String:
        """The lock file this holds."""
        return self._path


def _open_lock_file(lock: String) raises -> RawWriteFd:
    """The lock file `lock` opened for writing without truncating it, created
    first when absent."""
    if exists(lock):
        return RawWriteFd.open_existing_append(lock)
    try:
        return RawWriteFd.open_create_exclusive(lock)
    except:
        # Another process created it between the check and the create.
        return RawWriteFd.open_existing_append(lock)


def _opened(lock: String) raises SqliteError -> RawWriteFd:
    """`_open_lock_file` with its failure as an `IO` error."""
    try:
        return _open_lock_file(lock)
    except e:
        raise SqliteError.io(String(e))


def _try_lock(fd: RawWriteFd, lock: String) raises SqliteError -> Bool:
    """Tries the exclusive lock on `fd` without waiting: True when taken,
    False when another descriptor holds it, an `IO` error for any other
    failure of the call."""
    try:
        return flock_try(fd.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.TAKEN
    except e:
        raise SqliteError.io("could not take " + lock + ": " + String(e))


def take_lock(db: String) raises SqliteError -> LockFile:
    """Creates `db`'s lock file if missing, takes an exclusive `flock` on it
    and records this process in it; returns it. The lock file is beside the
    file's one name (`canonical_db`), so a link to the file, or a linked
    directory, names the same lock. Dropping the lock, or the process ending,
    releases it.

    Raises `SqliteError.locked` while another descriptor holds it, and
    `SqliteError.io` for a failing call."""
    var lock = canonical_lock(db)
    var fd = _opened(lock)
    if not _try_lock(fd, lock):
        raise SqliteError.locked(db, lock)
    var file = LockFile(fd^, lock)
    # Set before the write, so a token written in part is emptied on drop.
    file._recorded = True
    var token = _holder_token()
    try:
        file._fd.ftruncate_size(0)
        file._fd.write_bytes(token.as_bytes())
    except e:
        # The lock is released as `file` is dropped, since a holder no probe
        # can see would be reported free.
        raise SqliteError.io(
            "could not record the holder in " + lock + ": " + String(e)
        )
    return file^


# How much of a lock file `recorded_holder` reads: a token is a few dozen
# bytes, and a lock file holding more is read no further.
comptime _TOKEN_MAX: Int = 256


def _process_id_of(holder: String) -> Int:
    """The process id a holder token starts with (the text before its first
    `@`), read as Rust's `i32` parse reads it (an optional `+`, then digits),
    or 0 when it cannot be read or is not above 0."""
    var at = holder.find("@").or_else(-1)
    var text = holder.copy()
    if at >= 0:
        text = String(holder[byte=0:at])
    var bytes = text.as_bytes()
    var i = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i >= len(bytes):
        return 0
    var value = 0
    while i < len(bytes):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return 0
        value = value * 10 + Int(b - UInt8(ord("0")))
        if value > 2147483647:
            return 0
        i += 1
    return value


def live_holder(token: String) -> Optional[String]:
    """The holder `token` names, unless it names nobody: none for an empty
    token and for one whose process id (the text before the first `@`) is a
    process that does not exist. A token whose process id cannot be read (not a
    number, or not above 0) is kept as it is: it cannot be shown to be stale, so
    it is not reported free. Process ids are those of the probing process's pid
    namespace, so the probe runs in the holder's; and a holder that ended
    without its drop, whose id another process has since taken (after a reboot,
    say), reads as held until that process ends or the next holder overwrites
    the token."""
    var holder = String(token.strip())
    if holder.byte_length() == 0:
        return None
    var pid = _process_id_of(holder)
    if pid > 0 and not exists("/proc/" + String(pid)):
        return None
    return Optional[String](holder^)


def recorded_holder(db: String) raises SqliteError -> Optional[String]:
    """Who holds the writer lock of the state file `db`, read from the token in
    its lock file without taking the lock or changing anything: none when
    there is no lock file (or its directory is missing: a host where the server
    never ran), when it is empty, or when the process it names does not exist
    (`live_holder`). The answer can be stale the moment it is given.

    Raises `SqliteError.io` (`the lock of <db>: ...`) when the file's name
    cannot be resolved or the lock file cannot be read."""
    var lock = String()
    try:
        lock = canonical_lock(db)
    except e:
        if not exists(dir_part(_trimmed(db))):
            return None
        raise SqliteError.io("the lock of " + db + ": " + e.message)
    if not exists(lock):
        return None
    var token = List[UInt8]()
    try:
        with open(lock, "r") as file:
            token = file.read_bytes(_TOKEN_MAX)
    except e:
        raise SqliteError.io("the lock of " + db + ": " + String(e))
    return live_holder(String(from_utf8_lossy=Span(token)))


struct StoreLock(Movable):
    """The lock a store holds on its state file for as long as it is open,
    taken instead by a tool that works on the file while no store may have it
    (a restore). It is the same `flock` on the same `<file>.lock` (beside the
    file's one name, whichever name of it the store or the tool was given), so
    a store cannot open the file while this is held, and this cannot be taken
    while a store is open."""

    var _db: String
    var _file: LockFile

    def __init__(out self, var db: String, var file: LockFile):
        self._db = db^
        self._file = file^

    @staticmethod
    def take(db: String) raises SqliteError -> StoreLock:
        """Takes the lock of the state file `db`, creating the lock file if
        missing. Raises `SqliteError.hard_linked` for a file with several
        names, `SqliteError.locked` while a process (a store) holds it, and
        otherwise the failing call's `SqliteError.io`."""
        refuse_hard_link(db)
        var file = take_lock(db)
        return StoreLock(db, file^)

    @staticmethod
    def is_held(db: String) raises SqliteError -> Bool:
        """Whether a process holds the lock of the state file `db` now, found
        without creating or changing anything: an absent lock file is a lock
        nobody holds (a store creates it before it opens the file), and so is
        one in a directory that does not exist. The answer can be stale the
        moment it is given, so only a plan uses it; a change takes the lock.
        It answers by trying the lock and letting it go at once, so a writer
        starting in that instant can be refused.

        Raises `SqliteError.io` when the file's name cannot be resolved, the
        lock file cannot be opened, or the lock call failed."""
        var lock = String("")
        try:
            lock = canonical_lock(db)
        except e:
            if not exists(dir_part(_trimmed(db))):
                return False
            # Every other failure names the lock, as Rust's `probe_lock` does
            # (`canonical_db` fails only with `IO`).
            raise SqliteError.io("the lock of " + db + ": " + e.message)
        if not exists(lock):
            return False
        var fd = RawWriteFd()
        try:
            fd = RawWriteFd.open_existing_append(lock)
        except e:
            raise SqliteError.io("the lock of " + db + ": " + String(e))
        if _try_lock(fd, lock):
            # Taken: nobody held it. Let it go before the descriptor closes.
            try:
                flock_unlock(fd.raw())
            except:
                pass
            return False
        return True

    def db(self) -> String:
        """The state file this locks, as the caller named it."""
        return self._db

    def lock_file(self) -> String:
        """The lock file: the state file's one name with `.lock` after it."""
        return self._file.path()

    def into_file(deinit self) -> LockFile:
        """The held lock itself, for a store that adopts it: it stays held."""
        return self._file^
