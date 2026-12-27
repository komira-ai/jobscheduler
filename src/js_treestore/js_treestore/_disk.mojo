# =============================================================================
# _disk.mojo: the file-system calls of the tree store, each answering a failure
# as the store's own error (or as the system's words, for a caller that
# branches on the failure). Internal to the package.
#
# Every path is a `String`. The calls are komira's `libc`: `mkdirat`,
# `openat`, `renameat`, `unlinkat`, `list_dir`, `lstat`, `fsync_dir` and
# `fdatasync`; nothing here declares a system call.
# =============================================================================

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, fchmodat, mkdirat, openat, renameat, unlinkat
from libc.dir_walk import list_dir
from libc.fd_calls import fdatasync
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from libc.posix_io import fsync_dir
from std.os.path import exists, isdir

from .error import StoreError


def exists_path(path: String) -> Bool:
    """Whether `path` names something (a link is followed)."""
    return exists(path)


def is_dir_path(path: String) -> Bool:
    """Whether `path` names a directory (a link is followed)."""
    return isdir(path)


def _make_one(path: String, mode: Int) raises StoreError:
    """Makes the one directory `path` (an existing directory is left), with
    `mode` before the umask."""
    var text = String()
    var failed = False
    try:
        var answer = mkdirat(at_cwd(), path, mode)
        if answer == MkdirAnswer.EXISTS and not isdir(path):
            text = String("File exists: ") + path + " is not a directory"
            failed = True
    except e:
        text = String(e)
        failed = True
    if failed:
        raise StoreError.io("create store directory", text^)


def make_dirs(path: String) raises StoreError:
    """Makes `path` and every missing directory above it (`create_dir_all`).
    A name on the way that is not a directory is an `IO` failure."""
    var bytes = path.as_bytes()
    for i in range(1, len(bytes)):
        if bytes[i] == UInt8(ord("/")):
            _make_one(String(path[byte=0:i]), 0o777)
    _make_one(path, 0o777)


def make_dir(path: String, mode: Int) raises StoreError:
    """`path` as a directory with exactly `mode`, whatever the umask (its
    missing parents are made too)."""
    make_dirs(path)
    var text = String()
    var failed = False
    try:
        fchmodat(at_cwd(), path, mode)
    except e:
        text = String(e)
        failed = True
    if failed:
        raise StoreError.io("create store directory", text^)


def sync_dir(path: String) raises StoreError:
    """Flushes the directory `path` to the drive."""
    var text = String()
    var failed = False
    try:
        fsync_dir(path)
    except e:
        text = String(e)
        failed = True
    if failed:
        raise StoreError.io("sync directory", text^)


def sync_fd(fd: Int32, what: String) raises StoreError:
    """Flushes the open file `fd` to the drive; a failure is an `IO` failure
    of `what`."""
    var text = String()
    var failed = False
    try:
        fdatasync(fd)
    except e:
        text = String(e)
        failed = True
    if failed:
        raise StoreError.io(what, text^)


def names(dir: String) raises StoreError -> List[String]:
    """The names in `dir`, in byte order."""
    var out = List[String]()
    var text = String()
    var failed = False
    try:
        var entries = list_dir(dir)
        for i in range(len(entries)):
            out.append(entries[i].path)
    except e:
        text = String(e)
        failed = True
    if failed:
        raise StoreError.io("read directory", text^)
    return out^


def names_or_none(dir: String) -> List[String]:
    """The names in `dir`, or none when it cannot be read."""
    try:
        return names(dir)
    except:
        return List[String]()


def create_exclusive(path: String, mode: Int, what: String) raises StoreError -> OwnedFd:
    """Makes the new file `path`, for writing, with `mode`; a name that is
    taken, or any other failure, is an `IO` failure of `what`."""
    var text = String()
    var failed = False
    try:
        return openat(
            at_cwd(),
            path,
            OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE,
            mode,
        )
    except e:
        text = String(e)
        failed = True
    raise StoreError.io(what, text^)


def write_fd(fd: Int32, data: Span[UInt8, _], what: String) raises StoreError:
    """Writes every byte of `data` to the open file `fd`; a failure is an `IO`
    failure of `what`."""
    var text = String()
    var failed = False
    try:
        _ = write_all_fd(fd, data, what)
    except e:
        text = String(e)
        failed = True
    if failed:
        raise StoreError.io(what, text^)


def rename_path(from_path: String, to_path: String) -> Optional[String]:
    """Renames `from_path` to `to_path`; the system's words when it fails."""
    try:
        renameat(at_cwd(), from_path, at_cwd(), to_path)
        return None
    except e:
        return Optional[String](String(e))


def remove_file(path: String):
    """Removes the file `path`; a failure is left to the next start's sweep."""
    try:
        unlinkat(at_cwd(), path, False)
    except:
        pass


def remove_tree(path: String):
    """Removes `path` and everything under it, following no link; a failure is
    left to the next start's sweep."""
    try:
        var entries = list_dir(path)
        for i in range(len(entries)):
            var child = path + "/" + entries[i].path
            if entries[i].stat.kind == FileKind.DIRECTORY:
                remove_tree(child)
            else:
                remove_file(child)
        unlinkat(at_cwd(), path, True)
    except:
        pass
