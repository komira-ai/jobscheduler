# =============================================================================
# real.mojo: the machine.
#
# The port of `crates/js-host-step/src/real.rs`. Every change to the file
# system walks from the root directory one component at a time with
# `openat(O_NOFOLLOW | O_DIRECTORY)`, so a symbolic link in any directory on the
# way (a directory the service user owns can be made one at any time) is
# refused instead of followed. Directories are made with `mkdirat`, and mode
# and owner are set on the open descriptor (`fchmod`, `fchown`), never on a
# path. A file is written to a temporary name in its directory through the
# parent's descriptor and renamed over the target with `renameat`. Every
# directory on the way must be owned by root, by the effective user or by the
# owner the step asks for.
#
# A descriptor is lent to komira's `*at` calls as a plain number, so each
# function that opens one keeps its owner alive to the end (`_ = owner^`).
#
# What differs from Rust: a failed system call reads as komira's text
# (`openat(fd 5, 'x'): ENOENT (errno 2)`); a file or a directory is made durable
# with `fdatasync` (komira's sync of a descriptor), not `fsync`.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, fstatat, mkdirat, openat, renameat, unlinkat
from libc.fd_calls import fdatasync
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod, fchown, fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, lstat, readlink
from libc.process_calls import getegid, geteuid
from libc.sys_error import Errno, SysError

from ._fdio import read_fd
from .host import Cmd, Host, HostError, HostErrorKind, Ids, Kind, Meta, RunOutput
from .real_run import lossy_utf8, run_program

# The longest chain of links `canonical` follows before it gives up.
comptime _MAX_HOPS: Int = 40
# More bytes than any file holds: the limit of a read with no limit.
comptime _NO_LIMIT: Int = 1 << 62


def _sys(e: SysError) -> HostError:
    """The host error of a failed system call: its kind from the errno, its
    words komira's."""
    var kind = HostErrorKind.OTHER
    if e.errno == Errno.ENOENT:
        kind = HostErrorKind.NOT_FOUND
    elif e.errno == Errno.EACCES or e.errno == Errno.EPERM:
        kind = HostErrorKind.PERMISSION_DENIED
    return HostError(kind, String(e))


def _refused_at(path: String, what: String) -> HostError:
    """A refusal that names the path and then what is wrong, as
    `refused: PATH: WHAT`."""
    return HostError.other("refused: " + path + ": " + what)


def _refused(path: String, why: String) -> HostError:
    """A refusal of the whole path, as `refused: PATH WHY`."""
    return HostError.other("refused: " + path + " " + why)


def _names(path: String) raises HostError -> List[String]:
    """The components of `path`, refusing `.` and `..`."""
    var names = List[String]()
    for part in path.split("/"):
        if part.byte_length() > 0:
            names.append(String(part))
    for name in names:
        if name == "." or name == "..":
            raise _refused(path, "has a . or .. component")
    return names^


def _is_link(dir: Int32, name: String) -> Bool:
    """Whether `name` in `dir` is a symbolic link (not followed). The system
    says "not a directory" for a link opened as one, so this is how a link is
    told from a file."""
    try:
        var seen = fstatat(dir, name)
        return Bool(seen) and seen.value().kind == FileKind.SYMLINK
    except:
        return False


def _walk_error(path: String, component: String, linked: Bool, e: SysError) -> HostError:
    """The error for the directory `component` that could not be opened on the
    way to `path`; `linked` is whether it is a symbolic link."""
    if (e.errno == Errno.ELOOP or e.errno == Errno.ENOTDIR) and linked:
        return _refused_at(path, component + " is a symbolic link; give the real path")
    if e.errno == Errno.ENOTDIR:
        return _refused_at(path, component + " is not a directory")
    return _sys(e)


def _link_failure(path: String, component: String, e: SysError, dirs: List[OwnedFd]) -> HostError:
    """The error for `component` that could not be opened in the last of the
    open directories `dirs`; `dirs` is a parameter so that they stay open (a
    descriptor is lent as a number) while the link is looked for."""
    return _walk_error(path, component, _is_link(dirs[len(dirs) - 1].raw(), component), e)


def _text_error(text: String) -> HostError:
    """The host error for a failed call whose error is known only by its text
    (`<call>: <NAME> (errno N)`): the kind is read from the errno's name."""
    var other = HostErrorKind.PERMISSION_DENIED if ("EACCES" in text or "EPERM" in text) else HostErrorKind.OTHER
    var kind = HostErrorKind.NOT_FOUND if "ENOENT" in text else other
    return HostError(kind, text)


def _put_file(dir: Int32, temp: String, name: String, mode: Int, owner: Ids, bytes: List[UInt8]) raises HostError:
    """Writes `bytes` to `temp` in `dir`, sets mode and owner on the
    descriptor and renames it to `name`."""
    try:
        unlinkat(dir, temp, False)
    except e:
        if e.errno != Errno.ENOENT:
            raise _sys(e)
    # Created 0600 so the bytes are never readable wider than the mode asked for.
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW
    var fd = OwnedFd(Int32(-1))
    try:
        fd = openat(dir, temp, flags, 0o600)
    except e:
        raise _sys(e)
    try:
        _ = write_all_fd(fd.raw(), Span(bytes), "write")
        fchmod(fd.raw(), mode)
        fchown(fd.raw(), UInt32(owner.uid), UInt32(owner.gid))
        fdatasync(fd.raw())
        renameat(dir, temp, dir, name)
        # The new name is on disk only once the directory is.
        fdatasync(dir)
    except e:
        raise _text_error(String(e))
    _ = fd^


struct _Parent(Movable):
    """The directory that holds a path, open, and the name in it."""

    var dir: OwnedFd
    var name: String

    def __init__(out self, var dir: OwnedFd, name: String):
        self.dir = dir^
        self.name = name


# ---------------------------------------------------------------------------
# canonical: the one operation that follows links
# ---------------------------------------------------------------------------


def _resolve(path: String) raises HostError -> String:
    """`path` (absolute) with every link resolved. Raises `NOT_FOUND` for a
    component that is not there, and another error for a file where a
    directory should be and for more than 40 links."""
    var todo = List[String]()
    for part in path.split("/"):
        if part.byte_length() > 0:
            todo.append(String(part))
    todo.reverse()
    var done = List[String]()
    var hops = 0
    while len(todo) > 0:
        var component = todo.pop()
        if component == ".":
            continue
        if component == "..":
            if len(done) > 0:
                _ = done.pop()
            continue
        var here = "/" + "/".join(done)
        if len(done) > 0:
            here += "/"
        here += component
        var seen = Optional[FileKind]()
        var target = String()
        try:
            var st = lstat(here)
            if st:
                seen = Optional[FileKind](st.value().kind)
                if st.value().kind == FileKind.SYMLINK:
                    target = readlink(here)
        except e:
            raise HostError.other(String(e))
        if not seen:
            raise HostError.not_found()
        if seen.value() == FileKind.SYMLINK:
            hops += 1
            if hops > _MAX_HOPS:
                raise HostError.other("too many levels of symbolic links")
            if target.startswith("/"):
                done.clear()
            var parts = List[String]()
            for part in target.split("/"):
                if part.byte_length() > 0:
                    parts.append(String(part))
            parts.reverse()
            todo.extend(parts^)
        else:
            if len(todo) > 0 and seen.value() != FileKind.DIRECTORY:
                raise HostError.other(here + ": not a directory")
            done.append(component)
    return "/" + "/".join(done)


def _join(root: String, rest: String) -> String:
    """`root` and `rest` as one path, with one slash between."""
    if root.endswith("/"):
        return root + rest
    return root + "/" + rest


struct RealHost(Copyable, Host):
    """The real file system and the real programs, under a root directory."""

    var root: String
    """The directory that stands in for `/`."""
    var trusted: List[Int]
    """The users whose directories are trusted on the way to a path."""

    def __init__(out self):
        """The machine itself: paths are the system's."""
        self.root = "/"
        self.trusted = [0, Int(geteuid())]

    def __init__(out self, root: String, trusted: List[Int]):
        """The machine with every path taken below `root`, trusting directories
        owned by `trusted` (and by the owner a step asks for)."""
        self.root = root
        self.trusted = trusted.copy()

    @staticmethod
    def under(root: String) -> RealHost:
        """The machine with every path taken below `root` (a directory
        standing in for `/`). Programs still run on the machine. Directories
        owned by root or by the effective user are trusted on the way to a
        path."""
        return RealHost.trusting(root, [0, Int(geteuid())])

    @staticmethod
    def trusting(root: String, uids: List[Int]) -> RealHost:
        """Like `under`, trusting directories owned by `uids` (and by the owner
        a step asks for) on the way to a path."""
        return RealHost(root, uids)

    def _at(self, path: String) -> String:
        """`path` below the root."""
        var rest = path.as_bytes()
        var skip = 0
        while skip < len(rest) and rest[skip] == 47:
            skip += 1
        return _join(self.root, String(unsafe_from_utf8=rest[skip:]))

    def _vet(self, dir: OwnedFd, owner: Int, path: String, label: String) raises HostError:
        """Refuses a directory owned by a user that is neither trusted nor
        `owner`."""
        var uid = 0
        try:
            uid = Int(fstat(dir.raw()).uid)
        except e:
            raise _sys(e)
        for trusted in self.trusted:
            if trusted == uid:
                return
        if uid != owner:
            raise _refused_at(
                path, label + " is owned by uid " + String(uid) + ", which is not trusted for this path"
            )

    def _parent(self, path: String, create: Bool, owner: Int) raises HostError -> _Parent:
        """The directory that holds `path` as a descriptor, and the name in it.
        The root and each directory on the way are opened without following
        links (the root too), made (0755) when `create` and missing, and must
        be owned by a trusted user or by `owner`. A `.` or `..` component is
        refused here, whatever the caller checked."""
        var names = _names(path)
        if len(names) == 0:
            raise _refused(path, "names no file")
        var name = names.pop()
        var flags = OpenFlags.DIRECTORY | OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW
        # Every directory opened on the way stays open until the walk ends, so
        # the descriptor a call borrows is never closed under it.
        var open_dirs = List[OwnedFd]()
        try:
            open_dirs.append(openat(at_cwd(), self.root, flags))
        except e:
            raise _walk_error(path, self.root, _is_link(at_cwd(), self.root), e)
        self._vet(open_dirs[0], owner, path, self.root)
        for component in names:
            var dir = open_dirs[len(open_dirs) - 1].raw()
            try:
                open_dirs.append(openat(dir, component, flags))
            except e:
                if e.errno == Errno.ENOENT and create:
                    try:
                        _ = mkdirat(dir, component, 0o755)
                    except made:
                        raise _sys(made)
                    try:
                        open_dirs.append(openat(dir, component, flags))
                    except again:
                        raise _link_failure(path, component, again, open_dirs)
                else:
                    raise _link_failure(path, component, e, open_dirs)
            self._vet(open_dirs[len(open_dirs) - 1], owner, path, component)
        return _Parent(open_dirs.pop(), name)

    def _found(self, path: String, create: Bool, owner: Int) raises HostError -> Optional[_Parent]:
        """`_parent`, or `None` when a directory on the way is not there."""
        try:
            return Optional[_Parent](self._parent(path, create, owner))
        except e:
            if e.kind == HostErrorKind.NOT_FOUND:
                return None
            raise e^

    def euid(self) -> Int:
        """The effective user id of the process."""
        return Int(geteuid())

    def egid(self) -> Int:
        """The effective group id of the process."""
        return Int(getegid())

    def canonical(self, path: String) raises HostError -> String:
        """`path` with every symbolic link on the way resolved, the part that
        does not exist kept as given, relative to the real root (`/` for the
        root itself). Unlike every other operation this follows links on
        purpose: it is for a path the user gave about their own account, and
        what it is for is to see where the links lead."""
        var root = _resolve(self.root)
        var rest = List[String]()
        var near = List[String]()
        for part in self._at(path).split("/"):
            if part.byte_length() > 0:
                near.append(String(part))
        # The longest part that exists is resolved; the part that does not
        # stays as given.
        var real = String()
        while True:
            try:
                real = _resolve("/" + "/".join(near))
                break
            except e:
                if e.kind != HostErrorKind.NOT_FOUND or len(near) == 0:
                    raise e^
                var last = near.pop()
                if last != "..":
                    rest.append(last)
        rest.reverse()
        var full = real
        for part in rest:
            full = _join(full, part)
        var below = String()
        if full == root:
            below = String()
        elif root == "/":
            below = String(unsafe_from_utf8=full.as_bytes()[1:])
        elif full.startswith(root + "/"):
            below = String(unsafe_from_utf8=full.as_bytes()[root.byte_length() + 1 :])
        return "/" + below

    def stat(self, path: String) raises HostError -> Optional[Meta]:
        """`lstat` of `path`: a link on the way is refused, a link at the end is
        reported as `Kind.OTHER`; `None` when there is nothing there."""
        var found = self._found(path, False, self.euid())
        if not found:
            return None
        var parent = found.take()
        var seen = Optional[FileStat]()
        try:
            seen = fstatat(parent.dir.raw(), parent.name)
        except e:
            raise _sys(e)
        _ = parent^
        if not seen:
            return None
        var st = seen.take()
        var kind = Kind.OTHER
        if st.kind == FileKind.REGULAR:
            kind = Kind.FILE
        elif st.kind == FileKind.DIRECTORY:
            kind = Kind.DIR
        return Optional[Meta](Meta(kind, st.mode, Int(st.uid), Int(st.gid), st.size))

    def read(self, path: String) raises HostError -> Optional[List[UInt8]]:
        """The bytes of the file at `path`; `None` when there is nothing
        there. No link is followed: not one on the way, and not the file
        itself."""
        return self.read_limited(path, _NO_LIMIT)

    def read_limited(self, path: String, limit: Int) raises HostError -> Optional[List[UInt8]]:
        """Like `read`, but a file longer than `limit` bytes raises
        `FILE_TOO_LARGE`; no more than `limit + 1` bytes are read, from the
        one descriptor the file was opened as."""
        var found = self._found(path, False, self.euid())
        if not found:
            return None
        var parent = found.take()
        var opened = Optional[OwnedFd]()
        try:
            opened = Optional[OwnedFd](
                openat(parent.dir.raw(), parent.name, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW)
            )
        except e:
            if e.errno == Errno.ELOOP:
                raise _refused_at(path, parent.name + " is a symbolic link; give the real path")
            if e.errno == Errno.ENOENT:
                return None
            raise _sys(e)
        _ = parent^
        var fd = opened.take()
        var got = read_fd(fd.raw(), limit + 1)
        _ = fd^
        if got.errno != 0:
            raise _sys(SysError("read", Int32(got.errno)))
        if len(got.bytes) > limit:
            raise HostError.file_too_large()
        return Optional[List[UInt8]](got.bytes.copy())

    def write(mut self, path: String, mode: Int, owner: Ids, bytes: List[UInt8]) raises HostError:
        """Writes `bytes` to `path` with exactly `mode`, owned by `owner`,
        replacing any file there in one step: written to `NAME.js-host.tmp`
        (0600, created exclusively, removed first if it is there, removed
        again when the write fails), synced, renamed."""
        var parent = self._parent(path, False, owner.uid)
        var temp = parent.name + ".js-host.tmp"
        try:
            _put_file(parent.dir.raw(), temp, parent.name, mode, owner, bytes)
        except e:
            # A failed write leaves no temporary file behind.
            try:
                unlinkat(parent.dir.raw(), temp, False)
            except:
                pass
            _ = parent^
            raise e^
        _ = parent^

    def mkdir(mut self, path: String, mode: Int, owner: Ids) raises HostError:
        """Makes the directory `path` (and any parent that is missing, as
        root's 0755) with exactly `mode`, owned by `owner`; one that is there
        is brought to them. A link or a file in the place of the directory is
        refused."""
        var parent = self._parent(path, True, owner.uid)
        try:
            _ = mkdirat(parent.dir.raw(), parent.name, 0o700)
        except e:
            raise _sys(e)
        var flags = OpenFlags.DIRECTORY | OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW
        var made = OwnedFd(Int32(-1))
        try:
            made = openat(parent.dir.raw(), parent.name, flags)
        except e:
            raise _refused_at(path, parent.name + " is a symbolic link or not a directory; give the real path")
        try:
            # The directory's entry is on disk only once its parent is.
            fdatasync(parent.dir.raw())
            fchmod(made.raw(), mode)
            fchown(made.raw(), UInt32(owner.uid), UInt32(owner.gid))
        except e:
            raise _text_error(String(e))
        _ = made^
        _ = parent^

    def remove(mut self, path: String) raises HostError:
        """Removes the file at `path` (a link is removed, not followed);
        nothing there is not an error."""
        var found = self._found(path, False, self.euid())
        if not found:
            return
        var parent = found.take()
        try:
            # What the directory holds is on disk before the name goes, and
            # the removal is on disk once the directory is.
            fdatasync(parent.dir.raw())
            unlinkat(parent.dir.raw(), parent.name, False)
            fdatasync(parent.dir.raw())
        except e:
            if "ENOENT" not in String(e):
                raise _text_error(String(e))
        _ = parent^

    def run(mut self, cmd: Cmd) raises HostError -> RunOutput:
        """Runs `cmd` to its end with no shell, an empty environment and no
        standard input; the code is -1 when a signal ended it."""
        return run_program(cmd)
