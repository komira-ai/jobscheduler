# =============================================================================
# token.mojo: the bearer token, read from a file that only its owner can use,
# checked as the server checks its own.
#
# The port of `token.rs` of the Rust crate js-client. `bearer` opens the file
# without blocking (so a named pipe is refused instead of waited on; a
# symbolic link is followed, as secret mounts are links), looks at the open
# file (`fstat`), and reads its first 4096 bytes only when it is a regular
# file owned by the user running the program with mode 0600 or 0400. A file
# that fails the check is never read, so a message never holds its content.
# The content must be one run of printable ASCII once its trailing white
# space is dropped.
#
# The bytes are read through `/dev/fd/<n>` of the descriptor that was
# checked, so the file read is the file checked, whatever happens to its name
# meanwhile.
# =============================================================================

from std.ffi import ErrNo

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.path_calls import FileKind
from libc.process_calls import geteuid

from .error import JobError

comptime MAX_TOKEN_FILE: Int = 4096
"""The most bytes of a token file that are read."""
comptime _FLAG: StaticString = "--token-file"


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


def _read_fd(fd: Int32, max: Int, mut into: List[UInt8]) -> String:
    """Appends the first `max` bytes of the file open as `fd` to `into`, read
    through `/dev/fd/<fd>`. Answers the reason it could not, empty when it
    did."""
    try:
        with open("/dev/fd/" + String(Int(fd)), "r") as file:
            into.extend(file.read_bytes(max))
    except e:
        return "cannot be read: " + String(e)
    return String()


def _owner_only(path: String, max: Int) raises -> List[UInt8]:
    """The first `max` bytes of the file at `path`, when it is a regular file
    owned by the user running the program that nobody else can read or write
    (mode 0600 or 0400). Raises the reason, which follows the path in a
    message and never holds the file's content."""
    var euid = geteuid()
    var bytes = List[UInt8]()
    var problem = String()
    try:
        var opened = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NONBLOCK)
        var facts = fstat(opened.raw())
        var mode = facts.mode & 0o777
        if facts.kind == FileKind.REGULAR and (mode == 0o600 or mode == 0o400) and facts.uid == euid:
            problem = _read_fd(opened.raw(), max, bytes)
        else:
            problem = String(
                "must be a regular file owned by you and readable only by you"
                " (mode 0600 or 0400), not mode "
            ) + _octal4(mode) + " owned by uid " + String(Int(facts.uid))
        # The descriptor stays open until the bytes are read.
        _ = opened^
    except failed:
        raise Error("cannot be read: " + _os_error(Int(failed.code)))
    if problem.byte_length() > 0:
        raise Error(problem)
    return bytes^


def _is_space(b: UInt8) -> Bool:
    return b == UInt8(0x20) or b == UInt8(0x09) or b == UInt8(0x0A) or b == UInt8(0x0C) or b == UInt8(0x0D)


def _token(bytes: List[UInt8]) raises -> String:
    """The token a file's bytes hold: the content without trailing white
    space, which must be one run of printable ASCII (a header value can
    carry nothing else). Raises the reason."""
    var end = len(bytes)
    while end > 0 and _is_space(bytes[end - 1]):
        end -= 1
    if end == 0:
        raise Error("is empty")
    for i in range(end):
        if bytes[i] < UInt8(0x21) or bytes[i] > UInt8(0x7E):
            raise Error(
                "must hold one token of printable ASCII with no space or line"
                " break inside it"
            )
    return String(unsafe_from_utf8=Span(bytes)[0:end])


def bearer(path: String) raises JobError -> String:
    """The `Authorization` header value for the token in the file at `path`:
    `Bearer <token>`. The file must be a regular file owned by the user
    running the program that nobody else can read or write (mode 0600 or
    0400), and hold one token of printable ASCII (trailing white space is
    dropped).

    Raises a `FLAG` `JobError` naming `--token-file` and the path, then why:
    `cannot be read: <errno text> (os error N)`, `must be a regular file
    owned by you and readable only by you (mode 0600 or 0400), not mode
    <mode> owned by uid <uid>`, `is empty`, or `must hold one token of
    printable ASCII with no space or line break inside it`."""
    var token = String()
    try:
        token = _token(_owner_only(path, MAX_TOKEN_FILE))
    except why:
        raise JobError.flag_error(String(_FLAG), path + " " + String(why))
    return "Bearer " + token
