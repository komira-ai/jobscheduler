# =============================================================================
# fakes.mojo: `FakeOps`, the platform of the flag sealer for tests: it records
# the flags it is asked to set, by inode, and copies trees as `clonefile` does,
# so the walks of seal.mojo run on every platform.
#
# The port of the `FakeFlags` and `FakeClone` of
# crates/js-treestore/tests/treestore/mac_seal.rs, in one value (see seal.mojo
# for why). Differences from the Rust fakes:
#   - The directory a clone is made in is `dst_parent`, a path the test sets,
#     where Rust read it from `/proc/self/fd` or `F_GETPATH`.
#   - A copy keeps directories, files, links and hard links; it does not copy
#     pipes (there is no call in komira that makes one), so the clones of a
#     pipe are not tested.
# =============================================================================

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, fchmodat, fstatat, mkdirat, openat, symlinkat
from libc.dir_walk import list_dir
from libc.fd_write_all import write_all_fd
from libc.file_calls import fstat
from libc.unix_socket import unix_listen
from libc.path_calls import FileKind, FileStat, link_create_only, lstat, readlink
from std.pathlib import Path

from ..sealer import SealError
from .seal import SealOps


struct _Flag(Copyable, Movable):
    var ino: Int
    var flags: UInt32

    def __init__(out self, ino: Int, flags: UInt32):
        self.ino = ino
        self.flags = flags


struct FakeOps(SealOps, Copyable, Movable):
    """Records flags by inode and clones by copying."""

    var flags: List[_Flag]
    """The flags last set on each inode touched."""
    var order: List[Int]
    """The inodes, in the order their flags were set."""
    var acls: List[Int]
    """The inodes that carry an access control list."""
    var fail: Int
    """The next this many `set_flags` calls fail with `fchflags refused`."""
    var fail_clears: Bool
    """Every `set_flags` call that clears (flags 0) fails."""
    var syncs: Int
    """Calls of `sync`."""
    var dst_parent: String
    """The directory the clones are made in (the test sets it)."""
    var extra_name: String
    """If set, the next file clone also gets this second name."""
    var source_path: String
    """The path of the file `clone_file` is asked to copy (the test sets it)."""

    def __init__(out self):
        self.flags = List[_Flag]()
        self.order = List[Int]()
        self.acls = List[Int]()
        self.fail = 0
        self.fail_clears = False
        self.syncs = 0
        self.dst_parent = String()
        self.extra_name = String()
        self.source_path = String()

    # ---- what a test reads --------------------------------------------------

    def flags_of_ino(self, ino: Int) -> UInt32:
        for i in range(len(self.flags)):
            if self.flags[i].ino == ino:
                return self.flags[i].flags
        return 0

    def of(self, path: String) raises -> UInt32:
        """The flags last set on `path`'s inode (0 when never set)."""
        return self.flags_of_ino(_ino(path))

    def touched(self, path: String) raises -> Bool:
        """Whether flags were ever set on `path`'s inode."""
        var ino = _ino(path)
        for i in range(len(self.flags)):
            if self.flags[i].ino == ino:
                return True
        return False

    def position(self, path: String) raises -> Int:
        """Where the flags of `path` were first set since the order was last
        forgotten, or -1."""
        var ino = _ino(path)
        for i in range(len(self.order)):
            if self.order[i] == ino:
                return i
        return -1

    def forget_order(mut self):
        """Starts the order again."""
        self.order = List[Int]()

    def flagged(self) -> Int:
        """How many inodes hold non-zero flags."""
        var n = 0
        for i in range(len(self.flags)):
            if self.flags[i].flags != 0:
                n += 1
        return n

    def plant_acl(mut self, path: String) raises:
        """Gives `path`'s inode an access control list."""
        self.acls.append(_ino(path))

    def acl_of(self, path: String) raises -> Bool:
        """Whether `path`'s inode has an access control list."""
        return self._has(_ino(path))

    def _has(self, ino: Int) -> Bool:
        for i in range(len(self.acls)):
            if self.acls[i] == ino:
                return True
        return False

    def _put(mut self, ino: Int, flags: UInt32):
        for i in range(len(self.flags)):
            if self.flags[i].ino == ino:
                self.flags[i].flags = flags
                return
        self.flags.append(_Flag(ino, flags))

    # ---- UserFlags ----------------------------------------------------------

    def set_flags(mut self, fd: Int32, flags: UInt32) raises SealError:
        if self.fail > 0 or (self.fail_clears and flags == 0):
            if self.fail > 0:
                self.fail -= 1
            raise SealError("fchflags refused")
        var ino = _fd_ino(fd)
        self._put(ino, flags)
        self.order.append(ino)

    def has_acl(mut self, fd: Int32) raises SealError -> Bool:
        return self._has(_fd_ino(fd))

    def clear_acl(mut self, dir: Int32, name: String) raises SealError:
        # The entry is found by name in `dir`, as the platform call does.
        try:
            var found = fstatat_ino(dir, name)
            var kept = List[Int]()
            for i in range(len(self.acls)):
                if self.acls[i] != found:
                    kept.append(self.acls[i])
            self.acls = kept^
        except e:
            raise SealError(String(e))

    def sync(mut self, fd: Int32) raises SealError:
        self.syncs += 1

    # ---- Cloner -------------------------------------------------------------

    def clone_dir(mut self, src: String, dst_dir: Int32, name: String) raises SealError:
        try:
            var seen = List[_Seen]()
            self._copy(src, self.dst_parent + "/" + name, seen)
        except e:
            raise SealError(String(e))

    def clone_file(mut self, src: Int32, dst_dir: Int32, name: String) raises SealError:
        try:
            self._clone_file(src, name)
        except e:
            raise SealError(String(e))

    def _clone_file(mut self, src: Int32, name: String) raises:
        var origin = fstat(src)
        var path = self.dst_parent + "/" + name
        var fd = openat(
            at_cwd(),
            path,
            OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE,
            origin.mode & 0o7777,
        )
        var to = fstat(fd.raw())
        var data = Path(self.source_path).read_bytes()
        write_all_fd(fd.raw(), Span(data), "clone " + path)
        _ = fd^
        if self.extra_name.byte_length() > 0:
            var extra = self.extra_name
            self.extra_name = String()
            _ = link_create_only(path, extra)
        if self._known(origin.inode):
            self._put(to.inode, self.flags_of_ino(origin.inode))

    def _known(self, ino: Int) -> Bool:
        for i in range(len(self.flags)):
            if self.flags[i].ino == ino:
                return True
        return False

    def _copy(mut self, src: String, dst: String, mut seen: List[_Seen]) raises:
        var meta = lstat(src).value()
        if meta.kind == FileKind.DIRECTORY:
            if mkdirat(at_cwd(), dst, 0o700) == MkdirAnswer.EXISTS:
                raise Error(dst + ": EEXIST (errno 17)")
            var entries = list_dir(src)
            for i in range(len(entries)):
                self._copy(src + "/" + entries[i].path, dst + "/" + entries[i].path, seen)
            fchmodat(at_cwd(), dst, meta.mode & 0o7777)
        elif meta.kind == FileKind.SYMLINK:
            symlinkat(readlink(src), at_cwd(), dst)
        elif meta.kind == FileKind.OTHER:
            # A socket file: komira has no call that makes a pipe or a device.
            _ = unix_listen(dst)
        else:
            var first = -1
            for i in range(len(seen)):
                if seen[i].ino == meta.inode:
                    first = i
            if first >= 0:
                _ = link_create_only(seen[first].path, dst)
            else:
                Path(dst).write_bytes(Path(src).read_bytes())
                fchmodat(at_cwd(), dst, meta.mode & 0o7777)
                seen.append(_Seen(meta.inode, dst))
        if meta.kind != FileKind.SYMLINK:
            var now = lstat(dst).value()
            if self._known(meta.inode):
                self._put(now.inode, self.flags_of_ino(meta.inode))
            if self._has(meta.inode):
                self.acls.append(now.inode)


struct _Seen(Copyable, Movable):
    var ino: Int
    var path: String

    def __init__(out self, ino: Int, path: String):
        self.ino = ino
        self.path = path


def _ino(path: String) raises -> Int:
    return lstat(path).value().inode


def _fd_ino(fd: Int32) raises SealError -> Int:
    try:
        return fstat(fd).inode
    except e:
        raise SealError(String(e))


def fstatat_ino(dir: Int32, name: String) raises -> Int:
    """The inode of `name` in the directory `dir`, a link not followed."""
    return fstatat(dir, name).value().inode
