# =============================================================================
# exit_file.mojo: the exit record on disk: `read_exit_record` and
# `write_record`.
#
# The port of `load`, `read_exit_record` and `write_record` of
# `crates/js-supervise/src/lib.rs`.
#
# `write_record` makes the staged file `.exit.json.tmp` with mode 0600 through
# komira's `libc` (`openat`, `write_all_fd`, `fdatasync`, `renameat`,
# `fsync_dir`), as the Rust writer does: komira's `fs.write_file_atomic` names
# its temporary file at random and makes it with mode 0666, which the record
# must not have. `fdatasync` is the file's sync: it writes the data and the
# length that reads it back.
#
# `read_exit_record` opens the file without following a link and without
# waiting on a pipe, asks the descriptor what it is (`fstat`), and reads at
# most `MAX_RECORD` bytes of a regular file. The text of a refusal is the Rust
# one, `<path>: <reason>`, where the reason of a failed system call is komira's
# (`openat(...): ELOOP (errno 40)`) in place of the operating system's message.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat, renameat
from libc.fd_calls import fdatasync
from libc.fd_write_all import write_all_fd
from libc.file_calls import fstat
from libc.path_calls import FileKind
from libc.posix_io import fsync_dir
from libc.owned_fd import OwnedFd
from libc.sys_error import Errno

from ._fdio import read_fd
from .codec import decode_record, encode_record
from .record import (
    ExitRecord,
    ExitRecordError,
    MAX_RECORD,
    MAX_TAIL_RECORDED,
    exit_record_path,
    staged_record_path,
)


def _open_record(path: String) raises ExitRecordError -> Optional[OwnedFd]:
    """Opens `path` for reading, refusing a link and not waiting on a pipe;
    nothing when there is no such file."""
    try:
        var flags = OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK
        return Optional[OwnedFd](openat(at_cwd(), path, flags))
    except e:
        if e.errno == Errno.ENOENT:
            return None
        raise ExitRecordError(path, String(e))


def _kind_of(fd: Int32, path: String) raises ExitRecordError -> FileKind:
    """What the file open as `fd` is."""
    try:
        return fstat(fd).kind
    except e:
        raise ExitRecordError(path, String(e))


def load_record_fd(fd: Int32, path: String) raises ExitRecordError -> List[UInt8]:
    """The bytes of the record file open as `fd` (`path` names it in a
    refusal): a regular file of at most `MAX_RECORD` bytes.

    Raises:
        `ExitRecordError` for a file that is not a regular file, one longer
        than an exit record can be, and a read that fails.
    """
    if _kind_of(fd, path) != FileKind.REGULAR:
        raise ExitRecordError(path, "not a regular file")
    var read = read_fd(fd, MAX_RECORD + 1)
    var errno = read.errno
    var bytes = read^.into_bytes()
    if errno != 0:
        raise ExitRecordError(path, "read failed: errno " + String(errno))
    if len(bytes) > MAX_RECORD:
        raise ExitRecordError(path, "longer than an exit record can be")
    return bytes^


def read_exit_record(lease: String) raises ExitRecordError -> Optional[ExitRecord]:
    """Reads the exit record of `lease`: nothing when there is none yet.
    Opened without following a link.

    Raises:
        `ExitRecordError` naming the file, when it is a link, not a regular
        file, longer than an exit record can be, or not a record.
    """
    var path = exit_record_path(lease)
    var opened = _open_record(path)
    if not opened:
        return None
    var fd = opened.take()
    var bytes = load_record_fd(fd.raw(), path)
    _ = fd^
    try:
        return Optional[ExitRecord](decode_record(bytes))
    except e:
        raise ExitRecordError(path, e.reason)


def _stage(staged: String, bytes: List[UInt8]) raises ExitRecordError:
    """Makes the file `staged` (mode 0600) hold `bytes` and syncs it."""
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE
    var opened = Optional[OwnedFd]()
    try:
        opened = Optional[OwnedFd](openat(at_cwd(), staged, flags, 0o600))
    except e:
        raise ExitRecordError(staged, String(e))
    var fd = opened.take()
    try:
        _ = write_all_fd(fd.raw(), Span(bytes), "the exit record")
        fdatasync(fd.raw())
    except e:
        raise ExitRecordError(staged, String(e))
    _ = fd^


def write_record(lease: String, record: ExitRecord) raises ExitRecordError:
    """Writes the exit record of `lease` whole: a temporary file in the
    directory (mode 0600), synced, renamed over `exit.json`, and the directory
    synced.

    Raises:
        `ExitRecordError` naming the file of the step that failed: the
        temporary file could not be made, written or synced, it could not be
        renamed into place, or the directory could not be synced.
    """
    var staged = staged_record_path(lease)
    var path = exit_record_path(lease)
    _stage(staged, encode_record(record, MAX_TAIL_RECORDED))
    try:
        renameat(at_cwd(), staged, at_cwd(), path)
    except e:
        raise ExitRecordError(path, String(e))
    try:
        fsync_dir(lease)
    except e:
        raise ExitRecordError(lease, String(e))
