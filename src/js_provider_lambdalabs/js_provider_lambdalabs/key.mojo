# =============================================================================
# key.mojo: the API key: read from a file that only its owner can use, held so
# that it cannot be printed.
#
# The port of `key.rs` of the Rust crate js-provider-lambdalabs. `ApiKey.load`
# opens the file without blocking (so a named pipe is refused instead of
# waited on; a symbolic link is followed, as secret mounts are links), looks at
# the open file (`fstat`), and reads it, through `/dev/fd/<n>` of the
# descriptor that was checked, only when it is a regular file owned by the
# given user with no group or other permission bit. A file that fails the
# check is never read, so a refusal never holds its content.
# =============================================================================

from std.ffi import ErrNo

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.path_calls import FileKind
from libc.process_calls import geteuid

comptime _MAX_KEY_FILE: Int = 4096


def _os_error(code: Int) -> String:
    """An errno as Rust's `io::Error` writes it:
    `No such file or directory (os error 2)`."""
    return String(ErrNo(code)) + " (os error " + String(code) + ")"


def _octal4(mode: Int) -> String:
    """`mode` in octal, at least four digits, as Rust's `{:04o}`."""
    var digits = List[UInt8]()
    var rest = mode
    while rest > 0:
        digits.append(UInt8(ord("0") + rest % 8))
        rest //= 8
    while len(digits) < 4:
        digits.append(UInt8(ord("0")))
    var out = List[UInt8]()
    for i in range(len(digits)):
        out.append(digits[len(digits) - 1 - i])
    return String(unsafe_from_utf8=Span(out))


@fieldwise_init
struct KeyFileError(Copyable, Movable, Equatable, Writable):
    """Why a key file was refused. No field holds any of the file's content.
    `kind` is one of `READ`, `UNTRUSTED`, `EMPTY`, `TOO_LARGE` and
    `NOT_PLAIN`; `mode` and `owner` are meaningful for `UNTRUSTED` only, `why`
    for `READ` only."""

    # The kind of refusal.
    var kind: Int
    # The file.
    var path: String
    # The operating system's reason (`READ`).
    var why: String
    # The file's permission bits (`UNTRUSTED`).
    var mode: Int
    # The file's owner (`UNTRUSTED`).
    var owner: Int

    # The file cannot be opened or read.
    comptime READ: Int = 0
    # The file is not a regular file owned by the user running the program, or
    # others can use it.
    comptime UNTRUSTED: Int = 1
    # The file holds nothing but white space.
    comptime EMPTY: Int = 2
    # The file is longer than a key can be.
    comptime TOO_LARGE: Int = 3
    # The file holds more than one token, or a character a header cannot
    # carry.
    comptime NOT_PLAIN: Int = 4

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.path == other.path
            and self.why == other.why
            and self.mode == other.mode
            and self.owner == other.owner
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal as Rust's `Display` of the error does."""
        if self.kind == Self.READ:
            writer.write(self.path, ": cannot be read: ", self.why)
        elif self.kind == Self.UNTRUSTED:
            writer.write(
                self.path,
                ": must be a regular file owned by you that nobody else can"
                " read or write, not mode ",
                _octal4(self.mode),
                " owned by uid ",
                self.owner,
            )
        elif self.kind == Self.EMPTY:
            writer.write(self.path, ": is empty")
        elif self.kind == Self.TOO_LARGE:
            writer.write(self.path, ": is longer than ", _MAX_KEY_FILE, " bytes")
        else:
            writer.write(
                self.path,
                ": must hold one key of printable ASCII with no space or line"
                " break inside it",
            )


def _refusal(kind: Int, path: String) -> KeyFileError:
    return KeyFileError(kind, path, String(), 0, 0)


struct _Probe(Movable):
    """What opening a key file showed."""

    var is_file: Bool
    var mode: Int
    var owner: Int
    var bytes: List[UInt8]

    def __init__(out self, is_file: Bool, mode: Int, owner: Int):
        self.is_file = is_file
        self.mode = mode
        self.owner = owner
        self.bytes = List[UInt8]()


def _trusted(probe: _Probe, euid: Int) -> Bool:
    """Whether the file may be trusted: regular, owned by `euid`, no group or
    other bits."""
    return probe.is_file and (probe.mode & 0o077) == 0 and probe.owner == euid


def _read_fd(fd: Int32, max: Int, mut into: List[UInt8]) -> String:
    """Appends the first `max` bytes of the file open as `fd` to `into`, read
    through `/dev/fd/<fd>`. Answers the reason it could not, empty when it
    did."""
    try:
        with open("/dev/fd/" + String(Int(fd)), "r") as file:
            into.extend(file.read_bytes(max))
    except e:
        return String(e)
    return String()


def _probe(path: String, euid: Int) raises KeyFileError -> _Probe:
    """Opens `path` without blocking and reads it only when the open file
    passes the checks."""
    var probe = Optional[_Probe]()
    var why = String()
    try:
        var opened = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NONBLOCK)
        var facts = fstat(opened.raw())
        var seen = _Probe(facts.kind == FileKind.REGULAR, facts.mode & 0o777, Int(facts.uid))
        if _trusted(seen, euid):
            why = _read_fd(opened.raw(), _MAX_KEY_FILE + 1, seen.bytes)
        probe = Optional[_Probe](seen^)
        # The descriptor stays open until the bytes are read.
        _ = opened^
    except failed:
        why = _os_error(Int(failed.code))
    if why.byte_length() > 0:
        raise KeyFileError(KeyFileError.READ, path, why^, 0, 0)
    return probe.take()


def _is_space(b: UInt8) -> Bool:
    return b == UInt8(0x20) or b == UInt8(0x09) or b == UInt8(0x0A) or b == UInt8(0x0C) or b == UInt8(0x0D)


struct ApiKey(Copyable, Movable, Writable):
    """The API key. Its text form leaves the key out: `ApiKey(<redacted>)`."""

    var _key: String

    def __init__(out self, *, _checked: String):
        self._key = _checked

    @staticmethod
    def from_file(path: String) raises KeyFileError -> ApiKey:
        """Reads the key in `path`: a regular file owned by the user running
        the program with no group or other permission bits, holding one key of
        printable ASCII (trailing white space, such as the final line end, is
        dropped).

        Raises `KeyFileError` naming the file and the rule it broke."""
        return ApiKey.load(path, Int(geteuid()))

    @staticmethod
    def load(path: String, euid: Int) raises KeyFileError -> ApiKey:
        """`from_file` for the user `euid`: the file must be owned by it."""
        var probe = _probe(path, euid)
        if not _trusted(probe, euid):
            raise KeyFileError(KeyFileError.UNTRUSTED, path, String(), probe.mode, probe.owner)
        return ApiKey.parse(path, probe.bytes)

    @staticmethod
    def parse(path: String, bytes: List[UInt8]) raises KeyFileError -> ApiKey:
        """The key in `bytes`, the content of the file at `path` that a caller
        with its own way of reading owner-only files has read. The same content
        rules as `from_file`: one key of printable ASCII, trailing white space
        dropped, at most 4096 bytes. `path` only names the file in the
        refusal.

        Raises `KeyFileError` of kind `TOO_LARGE`, `EMPTY` or `NOT_PLAIN`."""
        if len(bytes) > _MAX_KEY_FILE:
            raise _refusal(KeyFileError.TOO_LARGE, path)
        var end = len(bytes)
        while end > 0 and _is_space(bytes[end - 1]):
            end -= 1
        if end == 0:
            raise _refusal(KeyFileError.EMPTY, path)
        for i in range(end):
            if bytes[i] < UInt8(0x21) or bytes[i] > UInt8(0x7E):
                raise _refusal(KeyFileError.NOT_PLAIN, path)
        return ApiKey(_checked=String(unsafe_from_utf8=Span(bytes)[0:end]))

    def authorization(self) -> String:
        """The `Authorization` header value, `Bearer <key>`. A secret: it is
        never logged."""
        return "Bearer " + self._key

    def write_to(self, mut writer: Some[Writer]):
        """Writes `ApiKey(<redacted>)`."""
        writer.write("ApiKey(<redacted>)")
