# =============================================================================
# replace.mojo: a file replaced whole, readable by its owner only, and read back.
#
# The port of `replace` and `read_if_present` of crates/js-lease-server/src/
# agent_state.rs, the narrow piece the shell's two state files (the records and the
# hosts the registry refused to remove) are written and read with.
#
# `replace` writes the whole text to a new file beside the file (`<file>.tmp`,
# made new with mode 0600 after any file a crash left under that name is
# removed), syncs it, renames it over the file and syncs the directory, so a
# reader sees the old file or the new one. It goes through komira's `libc`
# (`unlinkat`, `openat`, `write_all_fd`, `fdatasync`, `renameat`, `fsync_dir`), as
# `js_supervise`'s exit file does, because komira's `write_file_atomic` makes its
# temporary file with mode 0666.
#
# `read_if_present` reads the bytes of an owner-only regular file with
# `js_config`'s `HostFiles.read_private`, and says none for no file.
# =============================================================================

from std.os.path import exists

from libc.at_calls import OpenFlags, at_cwd, openat, renameat, unlinkat
from libc.fd_calls import fdatasync
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.posix_io import fsync_dir
from libc.sys_error import Errno

from js_config.secret import HostFiles


@fieldwise_init
struct IoError(Copyable, Movable, Equatable, Writable):
    """A file that could not be written or read: the text names the file and the
    step that failed (`<path>: <step>: <reason>`), or for a file that is not the
    server's own private file, says why it is refused."""

    var text: String

    def __eq__(self, other: Self) -> Bool:
        return self.text == other.text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _step(path: String, step: String, reason: String) -> IoError:
    return IoError(path + ": " + step + ": " + reason)


def _directory_of(path: String) -> String:
    """The directory `path` is in: `.` for a name with no directory."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return String(".")
    if cut == 0:
        return String("/")
    return String(path[byte=0:cut])


def _stage(temp: String, bytes: List[UInt8]) raises IoError:
    """Makes the new file `temp` (mode 0600) hold `bytes` and syncs it."""
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE
    var opened = Optional[OwnedFd]()
    try:
        opened = Optional[OwnedFd](openat(at_cwd(), temp, flags, 0o600))
    except e:
        raise _step(temp, "open", String(e))
    var fd = opened.take()
    try:
        _ = write_all_fd(fd.raw(), Span(bytes), "the file")
    except e:
        raise _step(temp, "write", String(e))
    try:
        fdatasync(fd.raw())
    except e:
        raise _step(temp, "sync", String(e))
    # The descriptor stays open until the sync is done.
    _ = fd^


def replace(path: String, bytes: List[UInt8]) raises IoError:
    """Replaces the file at `path` with `bytes`, readable by its owner only:
    written and synced beside it (in a file made new, whatever an earlier crash
    left under that name), renamed over it, and the directory synced.

    Raises:
        `IoError` naming the file of the step that failed and the step; the old
        file is then still there.
    """
    var temp = path + ".tmp"
    try:
        unlinkat(at_cwd(), temp, False)
    except e:
        if e.errno != Errno.ENOENT:
            raise _step(temp, "remove", String(e))
    _stage(temp, bytes)
    try:
        renameat(at_cwd(), temp, at_cwd(), path)
    except e:
        raise _step(path, "rename", String(e))
    try:
        fsync_dir(_directory_of(path))
    except e:
        raise _step(_directory_of(path), "sync", String(e))


def read_if_present(path: String) raises IoError -> Optional[List[UInt8]]:
    """The bytes of the owner-only file at `path`; none when there is no file.

    Raises:
        `IoError` for a file that is not a regular file owned by the user running
        the server and readable by that user only (mode 0600 or 0400), and for one
        that cannot be read.
    """
    if not exists(path):
        return None
    try:
        return Optional[List[UInt8]](HostFiles().read_private(path))
    except e:
        raise IoError(e.reason.copy())
