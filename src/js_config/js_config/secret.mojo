# =============================================================================
# secret.mojo: reading the secret files of the server, and the bearer token a
# file holds.
#
# The port of `crates/js-lease-server/src/config/private.rs` (the owner-only
# read) and of `Token`, `parse_token` and `token_at` of `config/tokens.rs`.
#
# A secret file is read only when it is a regular file, owned by the user
# running the server, that nobody else can read or write (mode 0600 or 0400);
# a refusal names the path and never the content. A symbolic link is followed
# (secret mounts are links) and the checks are on what it leads to.
#
# `SecretFiles` is the seam every reader of a secret goes through: `HostFiles`
# reads the host's files, a test gives a set of files held in memory.
#
# What the port does differently from Rust:
#
#   - Rust opens the file and then asks the open file for its facts; here the
#     facts are asked of the path (`std.os.stat`, which follows links) and
#     then the file is opened. Nothing else uses the path between the two.
#   - A failure of the system is worded as Rust words an `io::Error`:
#     `{strerror} (os error {errno})`. Mojo's own file errors carry no errno,
#     so the errno is found by asking the path (`lstat`): a missing path or a
#     dangling link is 2, an `lstat` that fails says its errno, a path that is
#     there and could not be opened is 13 (permission denied).
#
# FFI-BOUNDARY: `geteuid` (`_effective_uid`) takes nothing and returns the
# user id by value; no pointer is passed, owned or kept. `faccessat`
# (`_can_read`) is given the NUL-terminated path of a local `String` that
# outlives the synchronous call; the callee reads it and keeps no pointer.
# =============================================================================

from std.ffi import ErrNo, external_call
from std.os import stat
from std.sys import CompilationTarget

from libc.path_calls import FileKind, lstat

from js_config.numbers import MIN_TOKEN_BYTES
from js_config.refusal import BadValue

comptime _MODE_BITS: Int = 0x1FF
"""The permission bits of a mode: 0o777."""
comptime _TYPE_BITS: Int = 0xF000
"""The file-type bits of a mode: 0o170000."""
comptime _TYPE_REGULAR: Int = 0x8000
"""The type bits of a regular file: 0o100000."""
comptime _TYPE_DIRECTORY: Int = 0x4000
"""The type bits of a directory: 0o040000."""
comptime _R_OK: Int32 = 4
"""`faccessat`'s mode for read access."""
comptime _OWNER_ONLY_RW: UInt32 = 0x180
"""Mode 0600."""
comptime _OWNER_ONLY_R: UInt32 = 0x100
"""Mode 0400."""

comptime _ENOENT: Int = 2
comptime _EACCES: Int = 13
comptime _EISDIR: Int = 21


trait SecretFiles:
    """The files the secrets of the server are read from."""

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        """The bytes of the secret file at `path`, or the whole reason it was
        not read: `{path}: {io error}` when the system failed, or the
        `must be a regular file owned by ...` text when the file is not the
        server's own private file. The reason never holds the content."""
        ...

    def read_plain(self, path: String) raises BadValue -> String:
        """The text of the file at `path`, as Rust's `read_to_string` reads
        it, or the io error alone, without the path (`No such file or
        directory (os error 2)`, `stream did not contain valid UTF-8`)."""
        ...


def trusted(is_file: Bool, mode: UInt32, owner: UInt32, euid: UInt32) -> Bool:
    """Whether a secret file may be trusted: a regular file, owned by the user
    running the server (`euid`), that nobody else can read or write (mode 0600
    or 0400)."""
    return is_file and (mode == _OWNER_ONLY_RW or mode == _OWNER_ONLY_R) and owner == euid


def untrusted_reason(path: String, mode: UInt32, owner: UInt32) -> String:
    """Why the file at `path`, of permission bits `mode` owned by user
    `owner`, is not trusted."""
    return (
        path
        + " must be a regular file owned by the user running the server and"
        " readable only by that user (mode 0600 or 0400), not mode "
        + _octal4(mode)
        + " owned by uid "
        + String(owner)
    )


def _octal4(mode: UInt32) -> String:
    """`mode` in octal, at least four digits (Rust `{mode:04o}`)."""
    var digits = String()
    var rest = mode
    while rest > 0:
        var joined = String(rest % 8) + digits
        digits = joined^
        rest = rest // 8
    while digits.byte_length() < 4:
        var joined = String("0") + digits
        digits = joined^
    return digits^


def _effective_uid() -> UInt32:
    """The user id the server runs as."""
    # FFI-BOUNDARY: geteuid takes no argument and returns the id by value.
    return external_call["geteuid", UInt32]()


def _can_read(path: String) -> Bool:
    """Whether the effective user can open `path` for reading, as the open of
    Rust (`O_RDONLY | O_NONBLOCK`) would find: the answer of the kernel for
    this user (owner, group, other, root and ACLs), not of the mode bits."""
    var p = path
    # `faccessat(AT_FDCWD, path, R_OK, AT_EACCESS)`: the constants differ
    # between Linux and macOS.
    var cwd = Int32(-2) if CompilationTarget.is_macos() else Int32(-100)
    var eaccess = Int32(0x10) if CompilationTarget.is_macos() else Int32(0x200)
    # FFI-BOUNDARY: `p` owns the NUL-terminated path; faccessat reads it
    # during the call and keeps no pointer; nothing is returned but the status.
    # SAFETY: `p` is a local that outlives the synchronous call, and the
    # pointer does not escape this function.
    var rc = external_call["faccessat", Int32](
        cwd, p.as_c_string_span().ptr(), _R_OK, eaccess
    )
    return rc == 0


def _os_error(errno: Int) -> String:
    """An io error as Rust's `Display` writes it: `{strerror} (os error N)`."""
    return String(ErrNo(errno)) + " (os error " + String(errno) + ")"


def _errno_in(text: String, fallback: Int) -> Int:
    """The number N of the first `(errno N)` in `text`, else `fallback`."""
    var needle = String("(errno ")
    var hay = text.as_bytes()
    var pin = needle.as_bytes()
    var n = len(hay)
    var m = len(pin)
    var at = 0
    while at + m <= n:
        var same = True
        for k in range(m):
            if hay[at + k] != pin[k]:
                same = False
                break
        if same:
            var i = at + m
            var value = 0
            var seen = False
            while i < n and hay[i] >= UInt8(ord("0")) and hay[i] <= UInt8(ord("9")):
                value = value * 10 + Int(hay[i] - UInt8(ord("0")))
                seen = True
                i += 1
            if seen:
                return value
            return fallback
        at += 1
    return fallback


def _errno_of(path: String) -> Int:
    """The errno of a failure to open or inspect `path`: see the header."""
    try:
        var found = lstat(path)
        if not found:
            return _ENOENT
        if found.value().kind == FileKind.SYMLINK:
            return _ENOENT
        return _EACCES
    except e:
        return _errno_in(String(e), _EACCES)


@fieldwise_init
struct _Facts(Copyable, Movable):
    """What `stat` says about a path, or the errno of why it said nothing."""

    var found: Bool
    var errno: Int
    var is_file: Bool
    var is_dir: Bool
    var mode: UInt32
    var owner: UInt32


def _facts(path: String) -> _Facts:
    """The facts of the file `path` leads to (links followed)."""
    try:
        var st = stat(path)
        var kind = Int(st.st_mode) & _TYPE_BITS
        return _Facts(
            True,
            0,
            kind == _TYPE_REGULAR,
            kind == _TYPE_DIRECTORY,
            UInt32(Int(st.st_mode) & _MODE_BITS),
            UInt32(Int(st.st_uid)),
        )
    except e:
        pass
    return _Facts(False, _errno_of(path), False, False, 0, 0)


def _read_bytes(path: String) -> Optional[List[UInt8]]:
    """The whole content of `path`, none when it could not be read."""
    try:
        with open(path, "r") as f:
            return Optional[List[UInt8]](f.read_bytes())
    except e:
        pass
    return None


def is_utf8(bytes: List[UInt8]) -> Bool:
    """Whether `bytes` are well-formed UTF-8 (RFC 3629): no overlong form, no
    surrogate, nothing above U+10FFFF, no sequence cut short."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var c = Int(bytes[i])
        if c < 0x80:
            i += 1
            continue
        var need = 0
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            need = 1
        elif c == 0xE0:
            need = 2
            lo = 0xA0
        elif c == 0xED:
            need = 2
            hi = 0x9F
        elif c >= 0xE1 and c <= 0xEF:
            need = 2
        elif c == 0xF0:
            need = 3
            lo = 0x90
        elif c == 0xF4:
            need = 3
            hi = 0x8F
        elif c >= 0xF1 and c <= 0xF3:
            need = 3
        else:
            return False
        if i + need >= n:
            return False
        var first = Int(bytes[i + 1])
        if first < lo or first > hi:
            return False
        for k in range(2, need + 1):
            var b = Int(bytes[i + k])
            if b < 0x80 or b > 0xBF:
                return False
        i += need + 1
    return True


struct HostFiles(SecretFiles, Copyable, Movable):
    """The files of the host the server runs on."""

    def __init__(out self):
        pass

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        """The bytes of the secret file at `path`, read when it is the
        server's own private file (see `trusted`); else the reason it was not,
        which names the path and never the content."""
        var facts = _facts(path)
        if not facts.found:
            raise BadValue(path + ": " + _os_error(facts.errno))
        var euid = _effective_uid()
        if not _can_read(path):
            # The open of Rust fails before any check of the file's facts.
            raise BadValue(path + ": " + _os_error(_EACCES))
        if not trusted(facts.is_file, facts.mode, facts.owner, euid):
            raise BadValue(untrusted_reason(path, facts.mode, facts.owner))
        var bytes = _read_bytes(path)
        if not bytes:
            raise BadValue(path + ": " + _os_error(_errno_of(path)))
        return bytes.take()

    def read_plain(self, path: String) raises BadValue -> String:
        """The text of the file at `path` (Rust `read_to_string`); the reason
        is the io error alone."""
        var facts = _facts(path)
        if not facts.found:
            raise BadValue(_os_error(facts.errno))
        if not _can_read(path):
            raise BadValue(_os_error(_EACCES))
        if facts.is_dir:
            raise BadValue(_os_error(_EISDIR))
        var bytes = _read_bytes(path)
        if not bytes:
            raise BadValue(_os_error(_errno_of(path)))
        var content = bytes.take()
        if not is_utf8(content):
            raise BadValue(String("stream did not contain valid UTF-8"))
        return String(unsafe_from_utf8=Span(content))


comptime HOOK_STORE_MAX: Int = 64 * 1024
"""The most bytes of the store file the update hook reads: one line."""

comptime HOOK_STORE_NOT_PRIVATE = "must be a regular file that only its owner can read or write"
"""Why the update hook refuses a store file that is not owner-only."""


def read_hook_store_file(path: String) raises BadValue -> List[UInt8]:
    """The bytes of the store file at `path` as the update hook reads it (the
    port of `read_store_file` of crates/js-lease-server/src/update_hook/
    machine.rs): a regular file (a link is followed) that only its owner can
    read or write (no group or other permission bit), of which at most
    `HOOK_STORE_MAX` bytes are read. Unlike `SecretFiles.read_private`, the
    owner may be any user: the hook runs as root and the server as its own
    user. The reason is the system's words (`No such file or directory (os
    error 2)`) or `HOOK_STORE_NOT_PRIVATE`; it never holds the content, and the
    caller names the path."""
    var facts = _facts(path)
    if not facts.found:
        raise BadValue(_os_error(facts.errno))
    if not _can_read(path):
        raise BadValue(_os_error(_EACCES))
    if not facts.is_file or (facts.mode & 0o077) != 0:
        raise BadValue(String(HOOK_STORE_NOT_PRIVATE))
    var bytes = _read_bytes(path)
    if not bytes:
        raise BadValue(_os_error(_errno_of(path)))
    var content = bytes.take()
    if len(content) <= HOOK_STORE_MAX:
        return content^
    var kept = List[UInt8]()
    kept.extend(Span(content)[0:HOOK_STORE_MAX])
    return kept^


struct Token(Copyable, Movable, Equatable, Writable):
    """The bearer token: printable ASCII, at least 32 bytes. It is never
    printed."""

    var bytes: List[UInt8]
    """The token's bytes, without the whitespace that ended its file."""

    def __init__(out self, var bytes: List[UInt8]):
        self.bytes = bytes^

    def __eq__(self, other: Self) -> Bool:
        if len(self.bytes) != len(other.bytes):
            return False
        for i in range(len(self.bytes)):
            if self.bytes[i] != other.bytes[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Token(..)`, never the token."""
        writer.write("Token(..)")


def _is_space(b: UInt8) -> Bool:
    """Rust's `u8::is_ascii_whitespace`: space, tab, line feed, form feed and
    carriage return."""
    return b == 0x20 or b == 0x09 or b == 0x0A or b == 0x0C or b == 0x0D


def parse_token(bytes: List[UInt8]) raises BadValue -> Token:
    """The token a file's bytes hold: its content without trailing
    whitespace, which must be one run of printable ASCII of at least 32
    bytes. The reason of a refusal never holds the content."""
    var stop = len(bytes)
    while stop > 0 and _is_space(bytes[stop - 1]):
        stop -= 1
    if stop == 0:
        raise BadValue(String("is empty"))
    var token = List[UInt8]()
    var printable = True
    for i in range(stop):
        token.append(bytes[i])
        if bytes[i] < 0x21 or bytes[i] > 0x7E:
            printable = False
    if not printable:
        raise BadValue(
            String(
                "must hold one token of printable ASCII with no space or line"
                " break inside it"
            )
        )
    if stop < MIN_TOKEN_BYTES:
        raise BadValue(
            "holds a token of "
            + String(stop)
            + " bytes; a token must have at least "
            + String(MIN_TOKEN_BYTES)
            + " (use a random one)"
        )
    return Token(token^)


def token_at[F: SecretFiles](path: String, files: F) raises BadValue -> Token:
    """The token of the secret file at `path`, read by `files`, or why there
    is none: a read refusal as it is (it names the path), a refusal of the
    token as `{path} {reason}`."""
    var bytes = files.read_private(path)
    try:
        return parse_token(bytes)
    except e:
        raise BadValue(path + " " + e.reason)
