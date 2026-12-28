# =============================================================================
# trusted_file.mojo: reading a file the host trusts: the bundle lists and
# manifests the store reads, and the `--registry-credentials` files.
#
# The port of crates/js-agent/src/trusted_file.rs. The file is opened without
# following a link and without blocking, then looked at through the
# descriptor (so the file looked at is the file read). It must be a regular
# file of the expected owner, carry none of the permission bits its `Rule`
# forbids, be no larger than its cap, and be in a directory of that owner that
# group and others cannot write. A link, a pipe, a device, a file another user
# could change (or, for a secret, read) and a file of unbounded size are all
# refused.
#
# Differences from Rust: the refusal is a `TrustedFileError` that names its
# kind (`TrustedRefusal`) where Rust's `io::Error` has an `ErrorKind` or an
# errno; a failed call has komira's text of it (`openat(fd -100, 'x'): ENOENT
# (errno 2)`), not the C library's.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat
from libc.sys_error import Errno

from .seams import read_descriptor
from .text import is_utf8

# What an error says of a file larger than its cap.
comptime _TOO_LARGE: StaticString = "larger than the size cap"
# What an error says of a file that is not UTF-8.
comptime _NOT_TEXT: StaticString = "not UTF-8 text"
# The bits of group and others a directory may not carry.
comptime _DIRECTORY_FORBIDDEN: Int = 0o022


@fieldwise_init
struct Rule(ImplicitlyCopyable, Movable):
    """The permission bits of group and others a file may not carry, and how
    an error says so."""

    var forbidden: Int
    """The bits that refuse the file."""
    var says: StaticString
    """How an error words the refusal."""


comptime NOT_WRITABLE_BY_OTHERS = Rule(0o022, "writable by group or others")
"""A file no one but its owner may change: a list of digests, a manifest."""

comptime SECRET = Rule(0o077, "readable or writable by group or others")
"""A secret: no one but its owner may read or change it."""


@fieldwise_init
struct TrustedRefusal(Equatable, ImplicitlyCopyable, Movable):
    """Why a file was refused: its kind. `LINK`: the open answered ELOOP, the
    path is a link. `SYSTEM`: another open, stat or read failed. `NOT_REGULAR`:
    a directory, a pipe or a device. `OWNER_OR_MODE`: another user's file, or
    one with a forbidden bit. `TOO_LARGE`: larger than its cap. `DIRECTORY`:
    its directory is another user's or writable by others. `NOT_TEXT`: not
    UTF-8."""

    var _kind: Int

    comptime LINK = TrustedRefusal(1)
    comptime SYSTEM = TrustedRefusal(2)
    comptime NOT_REGULAR = TrustedRefusal(3)
    comptime OWNER_OR_MODE = TrustedRefusal(4)
    comptime TOO_LARGE = TrustedRefusal(5)
    comptime DIRECTORY = TrustedRefusal(6)
    comptime NOT_TEXT = TrustedRefusal(7)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind


struct TrustedFileError(Copyable, Movable, Writable):
    """A file `read_trusted` refused. `kind` says which rule it broke and
    `message` says it in words; the text never holds a byte of the file."""

    var kind: TrustedRefusal
    """Which rule the file broke."""
    var message: String
    """The words of it."""

    def __init__(out self, kind: TrustedRefusal, var message: String):
        self.kind = kind
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


def directory_of(path: String) -> String:
    """The directory `path` is in, as Rust's `Path::parent` gives it for a
    path with no `.` component (Rust drops a trailing `/.`; this does not): the
    parent with trailing slashes dropped, `.` for a bare file name, and `/`
    for `/` itself. `creds` is `.`, `conf/creds` is `conf`, `/etc/js/creds`
    is `/etc/js`, `/creds` is `/`, and `conf/creds/` is `conf`."""
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 0 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    if end == 0:
        return String("/")
    var slash = end
    while slash > 0 and bytes[slash - 1] != UInt8(ord("/")):
        slash -= 1
    if slash == 0:
        return String(".")
    var parent = slash - 1
    while parent > 0 and bytes[parent - 1] == UInt8(ord("/")):
        parent -= 1
    if parent == 0:
        return String("/")
    return String(unsafe_from_utf8=bytes[0:parent])


def _directory_refusal(path: String, owner: UInt32) raises TrustedFileError:
    """Raises when the directory of `path` (a link followed) is not `owner`'s
    or can be written by group or others. The directory is opened for its name
    alone (`O_PATH`), so, as Rust's `fs::metadata`, it needs no read
    permission: a directory the agent can pass through but not list is
    judged by its owner and mode."""
    var dir_fd: OwnedFd
    var seen: FileStat
    try:
        dir_fd = openat(
            at_cwd(),
            directory_of(path),
            OpenFlags.PATH | OpenFlags.DIRECTORY,
        )
        seen = fstat(dir_fd.raw())
    except e:
        raise TrustedFileError(TrustedRefusal.SYSTEM, String(e))
    _ = dir_fd^
    if seen.uid != owner or (seen.mode & _DIRECTORY_FORBIDDEN) != 0:
        raise TrustedFileError(
            TrustedRefusal.DIRECTORY,
            "its directory is not owned by the expected user, or is writable"
            + " by group or others",
        )


def read_trusted(
    path: String, owner: UInt32, rule: Rule, cap: UInt64
) raises TrustedFileError -> String:
    """The text of the file at `path`, read as the module says: owned by
    `owner`, without the bits `rule` forbids, at most `cap` bytes.

    Raises a `TrustedFileError` when the file cannot be opened (a link is
    `LINK`), is not a regular file, breaks the owner or mode rule, is larger
    than `cap`, sits in a directory that is not `owner`'s or that group or
    others can write, or is not UTF-8. The text says which."""
    var fd: OwnedFd
    var seen: FileStat
    try:
        fd = openat(
            at_cwd(),
            path,
            OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK,
        )
        seen = fstat(fd.raw())
    except e:
        var kind = TrustedRefusal.SYSTEM
        if e.errno == Errno.ELOOP:
            kind = TrustedRefusal.LINK
        raise TrustedFileError(kind, String(e))
    if seen.kind != FileKind.REGULAR:
        raise TrustedFileError(
            TrustedRefusal.NOT_REGULAR, String("not a regular file")
        )
    if seen.uid != owner or (seen.mode & rule.forbidden) != 0:
        raise TrustedFileError(
            TrustedRefusal.OWNER_OR_MODE,
            "not owned by the expected user, or " + String(rule.says),
        )
    if UInt64(seen.size) > cap:
        raise TrustedFileError(TrustedRefusal.TOO_LARGE, String(_TOO_LARGE))
    _directory_refusal(path, owner)
    # The length was checked through the descriptor, but a file can grow after
    # that (and some report no length at all): one byte past the cap is read,
    # and refused, so a file is never taken for the prefix of it that fits.
    var bytes = List[UInt8]()
    try:
        bytes = read_descriptor(fd.raw(), Int(min(cap, UInt64(1) << 40)) + 1)
    except e:
        raise TrustedFileError(TrustedRefusal.SYSTEM, String(e))
    _ = fd^
    if UInt64(len(bytes)) > cap:
        raise TrustedFileError(TrustedRefusal.TOO_LARGE, String(_TOO_LARGE))
    if not is_utf8(Span(bytes)):
        raise TrustedFileError(TrustedRefusal.NOT_TEXT, String(_NOT_TEXT))
    return String(unsafe_from_utf8=Span(bytes))
