# =============================================================================
# _fs.mojo: the file-system calls the commands make, worded as Rust's `std::fs` words its failures
# (`File exists (os error 17)`).
#
# Internal to the package. Every call is a komira `libc` `*at` call on a path; a failure is a `BundleError` that names
# the path (`{path}: {os words}`), as the Rust `at(path)` conversion does.
# =============================================================================

from std.ffi import ErrNo

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, mkdirat, openat, renameat, unlinkat
from libc.dir_walk import list_dir
from libc.fd_write_all import write_all_fd
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from supervisor.proc_ffi import proc_read

from .error import BundleError

comptime _CHUNK: Int = 64 << 10
comptime _EEXIST: Int = 17
comptime _EISDIR: Int = 21


def join_path(base: String, name: String) -> String:
    """`base` and `name` joined as Rust's `Path::join` does: no second separator when `base` already ends in one."""
    if base.endswith("/"):
        return base + name
    return base + "/" + name


def os_words(code: Int) -> String:
    """An errno as Rust's `io::Error` writes it: `No such file or directory (os error 2)`."""
    return String(ErrNo(code)) + " (os error " + String(code) + ")"


def make_dir(path: String) raises BundleError:
    """Makes the directory `path` (mode 0777 less the umask); one that exists is an error, as `fs::create_dir`'s."""
    var made = False
    try:
        made = mkdirat(at_cwd(), path, 0o777) == MkdirAnswer.MADE
    except e:
        raise BundleError.at_path(path, os_words(Int(e.code)))
    if not made:
        raise BundleError.at_path(path, os_words(_EEXIST))


def make_dirs(path: String) raises BundleError:
    """Makes `path` and the directories above it that are missing (`fs::create_dir_all`)."""
    var bytes = path.as_bytes()
    for at in range(1, len(bytes) + 1):
        if at == len(bytes) or bytes[at] == UInt8(ord("/")):
            var prefix = String(path[byte=0:at])
            try:
                _ = mkdirat(at_cwd(), prefix, 0o777)
            except e:
                raise BundleError.at_path(prefix, os_words(Int(e.code)))


def write_file(path: String, data: Span[UInt8, _]) raises BundleError:
    """Writes `data` to the file `path`, made or truncated (`fs::write`)."""
    var fd = _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o666)
    try:
        _ = write_all_fd(fd.raw(), data, path)
    except e:
        raise BundleError.at_path(path, String(e))
    # the descriptor must outlive the write above: a value is destroyed after its last use
    _ = fd.is_valid()


def rename(from_: String, to: String) raises BundleError:
    """Renames `from_` to `to`, naming `to` in a failure (`fs::rename(...).map_err(at(to))`)."""
    try:
        renameat(at_cwd(), from_, at_cwd(), to)
    except e:
        raise BundleError.at_path(to, os_words(Int(e.code)))


def _is_regular(fd: Int32) -> Bool:
    try:
        return fstat(fd).kind == FileKind.REGULAR
    except:
        return False


def _slurp(fd: Int32, limit: Int, path: String) raises BundleError -> List[UInt8]:
    """Everything of the file open as `fd`, at most `limit` bytes of it."""
    var out = List[UInt8]()
    var chunk = List[UInt8](length=_CHUNK, fill=UInt8(0))
    while len(out) < limit:
        var want = min(_CHUNK, limit - len(out))
        var n = proc_read(fd, chunk, want)
        if n < 0:
            raise BundleError.at_path(path, os_words(-n))
        if n == 0:
            break
        out.extend(Span(chunk)[0:n])
    return out^


def _open(path: String, flags: OpenFlags, mode: Int = 0o600) raises BundleError -> OwnedFd:
    """The file `path` opened with `flags`; a failure names the path."""
    try:
        return openat(at_cwd(), path, flags, mode)
    except e:
        raise BundleError.at_path(path, os_words(Int(e.code)))


def read_regular(path: String, limit: Int) raises BundleError -> List[UInt8]:
    """The first `limit` bytes of the regular file `path`: opened without following a link and without blocking, and
    checked to be a regular file through the descriptor, as every read of a layout is."""
    var fd = _open(path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)
    if not _is_regular(fd.raw()):
        raise BundleError.not_regular(path)
    var bytes = _slurp(fd.raw(), limit, path)
    # the descriptor must outlive the read above: a value is destroyed after its last use
    _ = fd.is_valid()
    return bytes^


def read_whole(path: String) raises -> List[UInt8]:
    """All the bytes of the file `path` (`fs::read`); raises the words Rust's `io::Error` has for what went wrong."""
    var fd = OwnedFd(Int32(-1))
    try:
        fd = openat(at_cwd(), path, OpenFlags.READ_ONLY)
    except e:
        raise Error(os_words(Int(e.code)))
    if _is_directory(fd.raw()):
        raise Error(os_words(_EISDIR))
    var bytes = List[UInt8]()
    try:
        bytes = _slurp(fd.raw(), 1 << 40, path)
    except e:
        raise Error(String(e))
    # the descriptor must outlive the read above: a value is destroyed after its last use
    _ = fd.is_valid()
    return bytes^


def _is_directory(fd: Int32) -> Bool:
    try:
        return fstat(fd).kind == FileKind.DIRECTORY
    except:
        return False


def _remove_children(dir: Int32) raises:
    """Removes everything in the directory open as `dir`, each directory by a descriptor of its own, so a tree of any
    depth is removed with names of one component."""
    var entries = list_dir("/dev/fd/" + String(Int(dir)))
    for i in range(len(entries)):
        var name = entries[i].path
        if entries[i].stat.kind == FileKind.DIRECTORY:
            var child = openat(dir, name, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW)
            _remove_children(child.raw())
            # the descriptor must outlive the removal above: a value is destroyed after its last use
            _ = child.is_valid()
            unlinkat(dir, name, True)
        else:
            unlinkat(dir, name, False)


def _remove_all(path: String) raises:
    var root = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW)
    _remove_children(root.raw())
    # the descriptor must outlive the removal above: a value is destroyed after its last use
    _ = root.is_valid()
    unlinkat(at_cwd(), path, True)


def remove_tree(path: String) -> Bool:
    """Removes the directory `path` and everything in it (`fs::remove_dir_all`), without following a link. Whether it
    was removed; a caller that cleans up after a failure has nothing to do with the answer."""
    try:
        _remove_all(path)
        return True
    except:
        return False


def remove_dir(path: String) -> Bool:
    """Removes the empty directory `path` (`fs::remove_dir`). Whether it was removed."""
    try:
        unlinkat(at_cwd(), path, True)
        return True
    except:
        return False


def open_directory(path: String) raises BundleError -> OwnedFd:
    """The directory `path`, opened; a failure names the path."""
    return _open(path, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
