# =============================================================================
# seal.mojo: the sealer: owned by one user, read-only, `uchg` on every file and
# directory.
#
# The port of crates/js-treestore/src/mac/seal.rs (the part that is plain code
# over the seams; the Darwin calls are `MacOps`, in sys.mojo).
#
# `FlagSealer` gives a tree to one owner, takes its write bits and sets the
# immutable flag on every file and directory, through the `SealOps` it is
# generic over.
#
# Sealing re-checks the stage by descriptor, never following a link: only
# directories, regular files and symlinks with a relative target pass (that a
# target stays inside the tree is the extractor's check, not repeated here); a
# file with a second hard link is refused, and so is nesting deeper than
# `js_bundle.MAX_DEPTH`. Directories end `0555`, files `0555` if the owner could
# execute them and `0444` otherwise, and every file and directory is synced. The
# entry and byte ceilings belong to the extraction, which has the limits; this
# walk does not repeat them.
#
# Unsealing clears the flags of everything under a path (and gives directories
# their owner's `rwx` back so they can be emptied), carries on past a failure
# and reports the first one. Links are skipped: they carry no flag.
#
# A writable clone is made with `ops.clone_dir` or `ops.clone_file`, which copy
# owner, mode and flags along with the data, so the copy of a sealed tree is as
# sealed as the original. Then, top down and by descriptor, for each entry: the
# flags are cleared (a directory first, since an immutable directory refuses new
# entries and changes), the entry is given to the new owner, and it gets mode
# `0700` (directories, executables) or `0600`. Links are given over without
# being followed. Only metadata changes, so the blocks stay shared. A hard link,
# a device or pipe, or nesting past `MAX_DEPTH` in the copy is refused.
#
# Differences from the Rust code:
#   - One type parameter, `SealOps`, which is both of Rust's `UserFlags` and
#     `Cloner`: a test fake that clones a tree must give the copy the flags the
#     original has, so it holds one table, and Mojo has no shared pointer to
#     hold it by in two values.
#   - `SealOps` has `sync`, the flush of a file or directory to the drive: komira
#     has one call that works on any descriptor and on every platform
#     (`libc.fd_calls.fdatasync`) but it is not Darwin's `F_FULLFSYNC`; the Mac
#     implementation is `macos_sys.barrier_fsync`.
#   - `clear_acl` takes the directory and the name, not the file: komira's
#     `macos_sys` removes an ACL by name.
#   - There is no check for extended attributes: neither `libc` nor `macos_sys`
#     has a call that lists them.
#   - The bytes a tree takes are the sum, over directories and regular files, of
#     the size rounded up to the 4096-byte allocation unit; komira's `FileStat`
#     has no `st_blocks`. A symlink counts 0.
#   - The files of a directory are listed by its path (`libc.dir_walk.list_dir`
#     has no descriptor form) and everything else is done by descriptor; the
#     stage is the store's own private directory.
#   - A symlink target the check refuses is written with the defect's message,
#     where Rust writes its variant name.
# =============================================================================

from js_bundle import MAX_DEPTH, check_target
from libc.at_calls import OpenFlags, at_cwd, fchownat, fstatat, openat, unlinkat
from libc.dir_walk import list_dir
from libc.file_calls import fchmod, fchown, fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, readlink
from libc.sys_error import Errno

from ..sealer import Owner, SealError, Sealed, Sealer

comptime IMMUTABLE: UInt32 = 0x2
"""`UF_IMMUTABLE`, the `uchg` user flag."""
comptime _BLOCK: UInt64 = 4096


trait UserFlags(Deinitable, Movable):
    """The per-file metadata a sealed tree carries beyond its mode: the BSD user
    flags and the access control list, on an open file."""

    def set_flags(mut self, fd: Int32, flags: UInt32) raises SealError:
        """Sets the flags of the open file `fd` to exactly `flags`."""
        ...

    def has_acl(mut self, fd: Int32) raises SealError -> Bool:
        """Whether the open file `fd` has an access control list (which a clone
        copies and a listing of extended attributes does not show)."""
        ...

    def clear_acl(mut self, dir: Int32, name: String) raises SealError:
        """Removes the access control list of `name` in the directory `dir`."""
        ...

    def sync(mut self, fd: Int32) raises SealError:
        """Flushes the open file or directory `fd` to the drive."""
        ...


trait Cloner(Deinitable, Movable):
    """Copy-on-write copies, as `clonefile(2)` makes them: the copy has its own
    inodes and shares the data blocks, and keeps the owner, mode and flags of
    what it copies."""

    def clone_dir(mut self, src: String, dst_dir: Int32, name: String) raises SealError:
        """Clones the directory tree at `src` to `name` in the directory
        `dst_dir`, which must not hold `name`."""
        ...

    def clone_file(mut self, src: Int32, dst_dir: Int32, name: String) raises SealError:
        """Clones the open file `src` to `name` in the directory `dst_dir`,
        which must not hold `name`."""
        ...


trait SealOps(Cloner, UserFlags):
    """What a `FlagSealer` needs of the platform: user flags and ACLs, a sync,
    and clones."""

    pass


def _dir_open() -> OpenFlags:
    return OpenFlags.READ_ONLY | OpenFlags.DIRECTORY | OpenFlags.NO_FOLLOW


def _file_open() -> OpenFlags:
    return OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK


def _refuse(at: String, what: String) -> SealError:
    return SealError(at + ": " + what)


def _join(at: String, name: String) -> String:
    if at.byte_length() == 0:
        return name
    return at + "/" + name


def _open(dir: Int32, name: String, flags: OpenFlags) raises SealError -> OwnedFd:
    try:
        return openat(dir, name, flags)
    except e:
        raise SealError(String(e))


def _fstat(fd: Int32) raises SealError -> FileStat:
    try:
        return fstat(fd)
    except e:
        raise SealError(String(e))


def _statat(dir: Int32, name: String) raises SealError -> FileStat:
    """The facts of `name` in `dir`, a link described and not followed."""
    try:
        var facts = fstatat(dir, name)
        if facts:
            return facts.value()
    except e:
        raise SealError(String(e))
    raise SealError("fstatat(fd " + String(dir) + ", '" + name + "'): ENOENT (errno 2)")


def _fchown(fd: Int32, owner: Owner) raises SealError:
    try:
        fchown(fd, owner.uid(), owner.gid())
    except e:
        raise SealError(String(e))


def _fchmod(fd: Int32, mode: Int) raises SealError:
    try:
        fchmod(fd, mode)
    except e:
        raise SealError(String(e))


def _chown_link(dir: Int32, name: String, owner: Owner) raises SealError:
    try:
        fchownat(dir, name, owner.uid(), owner.gid())
    except e:
        raise SealError(String(e))


def _unlink(dir: Int32, name: String, directory: Bool) raises SealError:
    try:
        unlinkat(dir, name, directory)
    except e:
        raise SealError(String(e))


def _list(path: String) raises SealError -> List[String]:
    """The names in the directory `path`, in byte order."""
    var out = List[String]()
    try:
        var entries = list_dir(path)
        for i in range(len(entries)):
            out.append(entries[i].path)
    except e:
        raise SealError(String(e))
    return out^


def _blocks(stat: FileStat) -> UInt64:
    """The bytes a directory or file takes: its size rounded up to the
    allocation unit."""
    var size = UInt64(stat.size)
    return ((size + _BLOCK - 1) // _BLOCK) * _BLOCK


def _note(mut first: Optional[SealError], error: SealError):
    """Keeps the first failure of an unsealing."""
    if not first:
        first = Optional[SealError](error.copy())


struct FlagSealer[O: SealOps](Sealer):
    """A `Sealer` that gives a tree to one owner, takes its write bits and sets
    the immutable flag on every file and directory, through `ops`."""

    var owner: Owner
    """Who trees are given to."""
    var ops: Self.O
    """The platform's flags, ACLs, sync and clones (public so a test reads its
    fake)."""

    def __init__(out self, owner: Owner, var ops: Self.O):
        """A sealer that gives trees to `owner`, through `ops`."""
        self.owner = owner
        self.ops = ops^

    # ---- sealing -----------------------------------------------------------

    def seal(mut self, stage: String) raises SealError -> Sealed:
        var bytes = UInt64(0)
        try:
            var root = _open(at_cwd(), stage, _dir_open())
            self._seal_dir(root.raw(), stage, "", 0, bytes)
            _ = root^
        except e:
            raise SealError("seal " + stage + ": " + e.message)
        return Sealed(bytes)

    def _seal_dir(
        mut self, dir: Int32, path: String, at: String, depth: Int, mut bytes: UInt64
    ) raises SealError:
        for name in _list(path):
            var here = _join(at, name)
            if depth + 1 > MAX_DEPTH:
                raise _refuse(here, "is deeper than the depth limit")
            var stat = _statat(dir, name)
            if stat.kind == FileKind.DIRECTORY:
                var child = _open(dir, name, _dir_open())
                self._seal_dir(child.raw(), path + "/" + name, here, depth + 1, bytes)
                _ = child^
            elif stat.kind == FileKind.REGULAR:
                self._seal_file(dir, name, here, bytes)
            elif stat.kind == FileKind.SYMLINK:
                self._seal_link(dir, path + "/" + name, name, here, bytes)
            else:
                raise _refuse(here, "has an unsupported file type")
        var stat = _fstat(dir)
        self._settle(dir, stat, True, at, bytes)

    def _seal_file(
        mut self, dir: Int32, name: String, at: String, mut bytes: UInt64
    ) raises SealError:
        var file = _open(dir, name, _file_open())
        var stat = _fstat(file.raw())
        if stat.link_count > 1:
            raise _refuse(
                at, "has " + String(stat.link_count) + " hard links, not one"
            )
        self._settle(file.raw(), stat, False, at, bytes)
        _ = file^

    def _seal_link(
        mut self,
        dir: Int32,
        path: String,
        name: String,
        at: String,
        mut bytes: UInt64,
    ) raises SealError:
        var target = String()
        try:
            target = readlink(path)
        except e:
            raise SealError(String(e))
        try:
            _ = check_target(target.as_bytes())
        except defect:
            raise _refuse(at, "symlink target refused: " + String(defect))
        _chown_link(dir, name, self.owner)

    def _settle(
        mut self,
        fd: Int32,
        stat: FileStat,
        dir: Bool,
        at: String,
        mut bytes: UInt64,
    ) raises SealError:
        """Owner, mode, immutability and sync of one open file or directory. The
        flags are cleared first, so that a tree already sealed can be sealed
        again."""
        if self.ops.has_acl(fd):
            raise _refuse(at, "has an ACL")
        var exec = (stat.mode & 0o100) != 0
        var mode = 0o444
        if dir or exec:
            mode = 0o555
        self.ops.set_flags(fd, 0)
        _fchown(fd, self.owner)
        _fchmod(fd, mode)
        self.ops.set_flags(fd, IMMUTABLE)
        self.ops.sync(fd)
        bytes += _blocks(stat)

    # ---- unsealing ---------------------------------------------------------

    def unseal_for_delete(mut self, tree: String) raises SealError:
        var root = OwnedFd(-1)
        try:
            root = openat(at_cwd(), tree, _file_open())
        except e:
            if e.errno == Errno.ENOENT:
                return
            raise _refuse(tree, "cannot be opened: " + String(e))
        var first = Optional[SealError]()
        self._unseal_root(root.raw(), tree, first)
        _ = root^
        if first:
            raise _refuse(tree, "not fully unsealed: " + first.value().message)

    def _unseal_root(mut self, root: Int32, path: String, mut first: Optional[SealError]):
        try:
            var stat = _fstat(root)
            if stat.kind == FileKind.DIRECTORY:
                self._unseal_dir(root, path, 0, first)
            else:
                self.ops.set_flags(root, 0)
        except e:
            _note(first, e)

    def _unseal_dir(
        mut self, dir: Int32, path: String, depth: Int, mut first: Optional[SealError]
    ) raises SealError:
        """Clears the flags of the directory and gives its owner `rwx` back,
        then goes through what is in it."""
        try:
            self._open_up(dir)
        except e:
            _note(first, e)
        for name in _list(path):
            try:
                self._unseal_entry(dir, path, name, depth, first)
            except e:
                _note(first, e)

    def _open_up(mut self, dir: Int32) raises SealError:
        self.ops.set_flags(dir, 0)
        var stat = _fstat(dir)
        _fchmod(dir, stat.mode | 0o700)

    def _unseal_entry(
        mut self,
        dir: Int32,
        path: String,
        name: String,
        depth: Int,
        mut first: Optional[SealError],
    ) raises SealError:
        if depth + 1 > MAX_DEPTH:
            raise _refuse(name, "is deeper than the depth limit")
        var stat = _statat(dir, name)
        if stat.kind == FileKind.DIRECTORY:
            var child = _open(dir, name, _dir_open())
            self._unseal_dir(child.raw(), path + "/" + name, depth + 1, first)
            _ = child^
        elif stat.kind == FileKind.REGULAR:
            # An inode with another name may belong to someone else: its flags
            # stay.
            if stat.link_count > 1:
                raise _refuse(
                    name,
                    "has " + String(stat.link_count) + " hard links, so its flags are left",
                )
            var file = _open(dir, name, _file_open())
            self.ops.set_flags(file.raw(), 0)
            _ = file^

    # ---- writable clones ---------------------------------------------------

    def clone_writable(mut self, src: String, dst: String, owner: Owner) raises SealError:
        try:
            self._clone_to(src, dst, owner)
        except e:
            raise SealError("clone " + src + " to " + dst + ": " + e.message)

    def _clone_to(mut self, src: String, dst: String, owner: Owner) raises SealError:
        var source = _open(at_cwd(), src, _file_open())
        var kind = _fstat(source.raw()).kind
        if kind != FileKind.DIRECTORY and kind != FileKind.REGULAR:
            raise _refuse(src, "is neither a directory nor a regular file")
        var cut = dst.rfind("/").or_else(-1)
        if cut < 0 or cut == dst.byte_length() - 1:
            raise _refuse(dst, "has no parent directory and name")
        var name = String(dst[byte = cut + 1 :])
        var parent = String(dst[byte=0:cut]) if cut > 0 else String("/")
        # The parent is opened once; the clone is made in it, found in it and,
        # if the walk fails, removed from it, so a path above `dst` swapped
        # meanwhile changes nothing.
        var dir = _open(at_cwd(), parent, _dir_open())
        var is_dir = kind == FileKind.DIRECTORY
        if is_dir:
            self.ops.clone_dir(src, dir.raw(), name)
        else:
            self.ops.clone_file(source.raw(), dir.raw(), name)
        # From here `dst` exists and is ours alone: a failure takes it away
        # again.
        try:
            self._convert(dir.raw(), name, dst, is_dir, owner)
        except error:
            var outcome = self._discard_clone(dir.raw(), name, dst, is_dir, error)
            _ = dir^
            _ = source^
            raise outcome^
        _ = dir^
        _ = source^

    def _convert(
        mut self, dir: Int32, name: String, path: String, is_dir: Bool, owner: Owner
    ) raises SealError:
        if is_dir:
            var root = _open(dir, name, _dir_open())
            self._writable_dir(root.raw(), dir, name, path, owner, "", 0)
            _ = root^
        else:
            var file = _open(dir, name, _file_open())
            self._writable_file(file.raw(), dir, name, owner, "")
            _ = file^

    def _discard_clone(
        mut self, dir: Int32, name: String, path: String, is_dir: Bool, error: SealError
    ) -> SealError:
        """Removes the part-made clone; `error`, with what went wrong in
        removing appended."""
        try:
            self._remove_clone(dir, name, path, is_dir)
            return error.copy()
        except left:
            return SealError(
                error.message + "; then removing the copy failed: " + left.message
            )

    def _remove_clone(
        mut self, dir: Int32, name: String, path: String, is_dir: Bool
    ) raises SealError:
        """Removes the clone `name` of `dir`, part made, by descriptor: flags
        first, then the entries."""
        if is_dir:
            var root = _open(dir, name, _dir_open())
            var first = Optional[SealError]()
            self._unseal_root(root.raw(), path, first)
            _remove_below(root.raw(), path)
            _ = root^
            _unlink(dir, name, True)
        else:
            var file = _open(dir, name, _file_open())
            # As in unsealing: an inode with another name may not be ours to
            # unflag.
            var links = _fstat(file.raw()).link_count
            if links > 1:
                raise _refuse(
                    name, "has " + String(links) + " hard links, so its flags are left"
                )
            self.ops.set_flags(file.raw(), 0)
            _ = file^
            _unlink(dir, name, False)

    def _writable_dir(
        mut self,
        dir: Int32,
        parent: Int32,
        name: String,
        path: String,
        owner: Owner,
        at: String,
        depth: Int,
    ) raises SealError:
        """Hands a cloned directory and everything in it to `owner`."""
        self._writable(dir, parent, name, owner, 0o700)
        for entry in _list(path):
            var here = _join(at, entry)
            if depth + 1 > MAX_DEPTH:
                raise _refuse(here, "is deeper than the depth limit")
            var stat = _statat(dir, entry)
            if stat.kind == FileKind.DIRECTORY:
                var child = _open(dir, entry, _dir_open())
                self._writable_dir(
                    child.raw(), dir, entry, path + "/" + entry, owner, here, depth + 1
                )
                _ = child^
            elif stat.kind == FileKind.REGULAR:
                var file = _open(dir, entry, _file_open())
                self._writable_file(file.raw(), dir, entry, owner, here)
                _ = file^
            elif stat.kind == FileKind.SYMLINK:
                _chown_link(dir, entry, owner)
            else:
                raise _refuse(here, "has an unsupported file type")

    def _writable_file(
        mut self, file: Int32, parent: Int32, name: String, owner: Owner, at: String
    ) raises SealError:
        var stat = _fstat(file)
        if stat.link_count > 1:
            raise _refuse(
                at, "has " + String(stat.link_count) + " hard links, not one"
            )
        var mode = 0o600
        if (stat.mode & 0o100) != 0:
            mode = 0o700
        self._writable(file, parent, name, owner, mode)

    def _writable(
        mut self, fd: Int32, parent: Int32, name: String, owner: Owner, mode: Int
    ) raises SealError:
        """Clears the flags of one open file or directory (before anything else,
        which an immutable one would refuse) and its access control list, gives
        it to `owner` and sets the exact mode."""
        self.ops.set_flags(fd, 0)
        if self.ops.has_acl(fd):
            self.ops.clear_acl(parent, name)
        _fchown(fd, owner)
        _fchmod(fd, mode)


def _remove_below(dir: Int32, path: String) raises SealError:
    """Removes everything under `dir`, by descriptor, following nothing."""
    for name in _list(path):
        var stat = _statat(dir, name)
        if stat.kind == FileKind.DIRECTORY:
            var child = _open(dir, name, _dir_open())
            _remove_below(child.raw(), path + "/" + name)
            _ = child^
            _unlink(dir, name, True)
        else:
            _unlink(dir, name, False)
