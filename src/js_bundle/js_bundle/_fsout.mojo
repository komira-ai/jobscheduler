# =============================================================================
# _fsout.mojo: creating the entries of a layer below a directory descriptor.
#
# Internal to the package. Every create is `mkdirat`, `openat` with
# `O_CREAT | O_EXCL | O_NOFOLLOW` or `symlinkat`, relative to a descriptor, and
# each parent is opened one component at a time with `O_NOFOLLOW |
# O_DIRECTORY`, so the kernel never resolves a path from the root. Modes are
# fixed: directories 0755, files 0644 or 0755, whatever the umask.
# =============================================================================

from libc.at_calls import MkdirAnswer, OpenFlags, mkdirat, openat, symlinkat
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod
from libc.owned_fd import OwnedFd
from libc.sys_error import SysError

comptime DIR_MODE: Int = 0o755
comptime FILE_MODE: Int = 0o644
comptime EXEC_MODE: Int = 0o755


def _dir_flags() -> OpenFlags:
    return OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW


def open_parent(root: Int32, parent: String) raises SysError -> Optional[OwnedFd]:
    """Opens `parent` (a relative path of directories made by this extraction,
    empty for the root) one component at a time without following a symlink.
    None when `parent` is the root itself."""
    var held = Optional[OwnedFd](None)
    var bytes = parent.as_bytes()
    var start = 0
    for end in range(len(bytes) + 1):
        if end < len(bytes) and bytes[end] != UInt8(ord("/")):
            continue
        if end > start:
            var part = String(unsafe_from_utf8=bytes[start:end])
            var at = held.value().raw() if held else root
            var next = Optional[OwnedFd](openat(at, part, _dir_flags()))
            # the parent must outlive the openat above: a value is destroyed after its last use
            _ = held.__bool__()
            held = next^
        start = end + 1
    return held^


def make_dir(dir: Int32, name: String) raises SysError:
    """Makes the directory `name` in `dir` with the mode 0755, whatever the
    umask. A name that exists is an error."""
    var answer = mkdirat(dir, name, DIR_MODE)
    if answer == MkdirAnswer.EXISTS:
        raise SysError("mkdirat " + name, 17)
    var made = openat(dir, name, _dir_flags())
    fchmod(made.raw(), DIR_MODE)
    # the descriptor must outlive the call above: a value is destroyed after its last use
    _ = made.is_valid()


def create_file(dir: Int32, name: String) raises SysError -> OwnedFd:
    """Creates the file `name` in `dir`, which must not exist, write-only and
    without following a link."""
    return openat(
        dir, name, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW, 0o600
    )


def finish_file(fd: OwnedFd, exec: Bool, data: Span[UInt8, _], name: String) raises:
    """Sets the mode of the created file (0644, or 0755 when `exec`), then
    writes `data` to it."""
    try:
        fchmod(fd.raw(), EXEC_MODE if exec else FILE_MODE)
    except e:
        raise Error(String(e))
    _ = write_all_fd(fd.raw(), data, "write " + name)


def make_link(dir: Int32, name: String, target: String) raises SysError:
    """Makes `name` in `dir` a symlink that holds `target`."""
    symlinkat(target, dir, name)
