# =============================================================================
# _fs.mojo: the file-system calls of this package, over komira's `libc`.
#
# The Rust crate calls `std::fs` (`symlink_metadata`, `canonicalize`, `read_dir`, `metadata`). Mojo's `std` has no
# `realpath`, so `canonicalize` is a walk of `lstat` and `readlink`. The `libc` calls raise a plain `Error` whose
# text names the errno (`ENOENT`, `EACCES`, `ENOTDIR`); `io_kind_of` reads that name as Rust's `io::ErrorKind`.
# Not part of the public API.
# =============================================================================

from libc.dir_walk import DirEntry, list_dir
from libc.path_calls import FileKind, FileStat, lstat, readlink

from ._text import split_on

comptime _MAX_LINKS = 40
"""The most links a `canonicalize` follows (the limit of Linux's `ELOOP`)."""


struct IoKind(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """The kind of a file-system error, by the names of Rust's `io::ErrorKind` this package tells apart. It writes
    as Rust's `{:?}` writes the kind."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime NotFound = IoKind(_v=0)
    """The path does not exist."""
    comptime PermissionDenied = IoKind(_v=1)
    """The path cannot be searched or read."""
    comptime NotADirectory = IoKind(_v=2)
    """A part of the path is a file."""
    comptime Other = IoKind(_v=3)
    """Any other failure."""

    def name(self) -> String:
        """The kind's name."""
        if self._v == 0:
            return "NotFound"
        if self._v == 1:
            return "PermissionDenied"
        if self._v == 2:
            return "NotADirectory"
        return "Other"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


def io_kind_of(error: String) -> IoKind:
    """The kind an error text of `libc` names by its errno."""
    if "ENOENT" in error:
        return IoKind.NotFound
    if "EACCES" in error or "EPERM" in error:
        return IoKind.PermissionDenied
    if "ENOTDIR" in error:
        return IoKind.NotADirectory
    return IoKind.Other


struct IoError(Copyable, Movable, Writable):
    """A file-system call failed: its kind and the text of the call."""

    var kind: IoKind
    var text: String

    def __init__(out self, kind: IoKind, text: String):
        self.kind = kind
        self.text = text

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def stat_of(path: String) raises IoError -> FileStat:
    """The facts of `path` (a link is described, not followed); `IoError` for a missing or unreadable path."""
    var found = Optional[FileStat]()
    try:
        found = lstat(path)
    except e:
        raise IoError(io_kind_of(String(e)), String(e))
    if not found:
        raise IoError(IoKind.NotFound, "ENOENT: " + path)
    return found.value()


def _pieces(path: String) -> List[String]:
    """The components of `path`, in order, with empty and `.` ones left out."""
    var out = List[String]()
    var parts = split_on(path, 47)
    for i in range(len(parts)):
        if parts[i].byte_length() > 0 and parts[i] != ".":
            out.append(parts[i])
    return out^


def canonicalize(path: String) raises IoError -> String:
    """The real path of the absolute `path`: every link followed and every `..` resolved; `IoError` when a component
    is missing (`NotFound`), is a file in the middle (`NotADirectory`), cannot be searched, or when more than
    `_MAX_LINKS` links are followed."""
    var pending = _pieces(path)
    # `pending` is read from `next` on; a link's target is put in front of the rest.
    var next = 0
    var real = List[String]()
    var links = 0
    while next < len(pending):
        var part = pending[next]
        next += 1
        if part == "..":
            if len(real) > 0:
                _ = real.pop()
            continue
        var candidate = String("")
        for i in range(len(real)):
            candidate += "/" + real[i]
        candidate += "/" + part
        var found = stat_of(candidate)
        if found.kind == FileKind.SYMLINK:
            links += 1
            if links > _MAX_LINKS:
                raise IoError(IoKind.Other, "ELOOP: " + path)
            var target = String("")
            try:
                target = readlink(candidate)
            except e:
                raise IoError(io_kind_of(String(e)), String(e))
            var rest = List[String]()
            for i in range(next, len(pending)):
                rest.append(pending[i])
            var front = _pieces(target)
            if target.startswith("/"):
                real = List[String]()
            pending = front^
            for i in range(len(rest)):
                pending.append(rest[i])
            next = 0
        else:
            if found.kind != FileKind.DIRECTORY and next < len(pending):
                raise IoError(IoKind.NotADirectory, "ENOTDIR: " + candidate)
            real.append(part)
    var out = String("")
    for i in range(len(real)):
        out += "/" + real[i]
    if out.byte_length() == 0:
        return String("/")
    return out^


def entries_of(path: String) raises IoError -> List[DirEntry]:
    """The entries of the directory `path`, each with its facts, by name; `IoError` when it cannot be read."""
    try:
        return list_dir(path)
    except e:
        raise IoError(io_kind_of(String(e)), String(e))
