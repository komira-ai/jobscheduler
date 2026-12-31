# =============================================================================
# host.mojo: the host a plan is made against and carried out on.
#
# The port of `crates/js-host-step/src/host.rs`: what a path is (`Kind`,
# `Meta`), the owner of a file (`Ids`), a program and its arguments (`Cmd`),
# what a program printed (`RunOutput`), the error of a host call (`HostError`)
# and the `Host` trait.
#
# A Rust `io::Error` is a `HostError`: a kind and a message. Its text is what
# the Rust `Display` of the same kind shows for the three kinds the tests read
# ("entity not found", "permission denied", "file too large"), and the message
# of any other. A system error a real host meets carries komira's text
# (`openat(fd 5, 'x'): ENOENT (errno 2)`), not the operating system's.
# =============================================================================

from .consts import RUNUSER


def octal4(n: Int) -> String:
    """`n` as Rust's `{:04o}`: octal, padded with zeros to four digits, never
    cut (0o12345 is "12345")."""
    var digits = String()
    var rest = n
    if rest == 0:
        digits = String("0")
    while rest > 0:
        var joined = String(rest % 8) + digits
        digits = joined^
        rest //= 8
    while digits.byte_length() < 4:
        var joined = "0" + digits
        digits = joined^
    return digits^


def _hex(n: Int) -> String:
    """`n` in lower-case hexadecimal, no prefix."""
    var digits = String()
    var rest = n
    if rest == 0:
        return "0"
    while rest > 0:
        var d = rest % 16
        var joined = chr(48 + d if d < 10 else 87 + d) + digits
        digits = joined^
        rest //= 16
    return digits^


def _quote(text: String) -> String:
    """`text` in double quotes with the escapes of Rust's `Debug` for a string:
    a quote, a backslash, a line end, a carriage return and a tab are escaped
    with a backslash, and any other control character is written `\\u{N}` with
    N in hexadecimal."""
    var out = List[UInt8]()
    out.append(34)
    for b in text.as_bytes():
        var escaped = String()
        if b == 34:
            escaped = '\\"'
        elif b == 92:
            escaped = "\\\\"
        elif b == 10:
            escaped = "\\n"
        elif b == 13:
            escaped = "\\r"
        elif b == 9:
            escaped = "\\t"
        elif b < 32 or b == 127:
            escaped = "\\u{" + _hex(Int(b)) + "}"
        if escaped.byte_length() > 0:
            out.extend(Span(escaped.as_bytes()))
        else:
            out.append(b)
    out.append(34)
    return String(unsafe_from_utf8=Span(out))


def _list_text(items: List[String]) -> String:
    """`["a", "b"]` as Rust's `Debug` of a `Vec<String>`."""
    var out = String("[")
    for i in range(len(items)):
        if i > 0:
            out += ", "
        out += _quote(items[i])
    out += "]"
    return out^


struct Kind(Equatable, ImplicitlyCopyable, Writable):
    """What kind of thing a path is. A link is not followed."""

    var _v: Int

    comptime FILE = Kind(0)
    """A regular file."""
    comptime DIR = Kind(1)
    """A directory."""
    comptime OTHER = Kind(2)
    """Anything else, a symbolic link included."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the Rust variant: `File`, `Dir` or `Other`."""
        if self._v == 0:
            writer.write("File")
        elif self._v == 1:
            writer.write("Dir")
        else:
            writer.write("Other")


struct Meta(Equatable, ImplicitlyCopyable, Writable):
    """What `stat` says of a path."""

    var kind: Kind
    """The kind."""
    var mode: Int
    """The permission bits, `0o7777` at most."""
    var uid: Int
    """The owning user."""
    var gid: Int
    """The owning group."""
    var size: Int
    """The size in bytes."""

    def __init__(out self, kind: Kind, mode: Int, uid: Int, gid: Int, size: Int):
        """A meta of these facts."""
        self.kind = kind
        self.mode = mode
        self.uid = uid
        self.gid = gid
        self.size = size

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.mode == other.mode
            and self.uid == other.uid
            and self.gid == other.gid
            and self.size == other.size
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Meta { kind: File, mode: 0640, uid: 1, gid: 2, size: 3 }`."""
        writer.write(
            "Meta { kind: ", self.kind, ", mode: ", octal4(self.mode),
            ", uid: ", self.uid, ", gid: ", self.gid, ", size: ", self.size, " }",
        )


struct Ids(Equatable, ImplicitlyCopyable, Writable):
    """The owner of a file: a user id and a group id (the Rust `(u32, u32)`)."""

    var uid: Int
    """The user."""
    var gid: Int
    """The group."""

    def __init__(out self, uid: Int, gid: Int):
        """The owner `uid` and `gid`."""
        self.uid = uid
        self.gid = gid

    def __eq__(self, other: Self) -> Bool:
        return self.uid == other.uid and self.gid == other.gid

    def write_to(self, mut writer: Some[Writer]):
        """Writes `uid:gid`."""
        writer.write(self.uid, ":", self.gid)


struct Cmd(Copyable, Equatable, Movable, Writable):
    """A program and its arguments. The program is an absolute path; there is
    no shell and no environment, so nothing a name holds is interpreted."""

    var program: String
    """The program."""
    var arguments: List[String]
    """Its arguments."""

    def __init__(out self, program: String):
        """A command running `program`."""
        self.program = program
        self.arguments = List[String]()

    def arg(self, a: String) -> Cmd:
        """A copy with one more argument."""
        var out = self.copy()
        out.arguments.append(a)
        return out^

    def add_args(self, more: List[String]) -> Cmd:
        """A copy with these more arguments."""
        var out = self.copy()
        out.arguments.extend(more.copy())
        return out^

    def as_user(self, user: String) -> Cmd:
        """The same command run as `user` (`runuser -u USER -- PROGRAM ARGS`)."""
        return Cmd(RUNUSER).arg("-u").arg(user).arg("--").arg(self.program).add_args(self.arguments)

    def line(self) -> String:
        """The program and its arguments as one line, for a plan."""
        var out = self.program
        for a in self.arguments:
            out += " " + a
        return out^

    def argv(self) -> List[String]:
        """The program and the arguments, as `argv`."""
        var out = List[String]()
        out.append(self.program)
        out.extend(self.arguments.copy())
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.program == other.program and self.arguments == other.arguments

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Cmd { program: "/bin/x", args: ["go"] }`."""
        writer.write("Cmd { program: ", _quote(self.program), ", args: ", _list_text(self.arguments), " }")


struct RunOutput(Copyable, Equatable, Movable):
    """What a program printed and how it ended (the Rust `Output`)."""

    var code: Int
    """The exit status; -1 when a signal ended the program."""
    var stdout: String
    """What it wrote to standard output."""
    var stderr: String
    """What it wrote to standard error."""

    def __init__(out self, code: Int, stdout: String, stderr: String):
        """An output of these three."""
        self.code = code
        self.stdout = stdout
        self.stderr = stderr

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code and self.stdout == other.stdout and self.stderr == other.stderr


struct HostErrorKind(Equatable, ImplicitlyCopyable):
    """What kind of failure a `HostError` is (the Rust `io::ErrorKind`s the
    layer tells apart)."""

    var _v: Int

    comptime NOT_FOUND = HostErrorKind(0)
    """Nothing is there."""
    comptime PERMISSION_DENIED = HostErrorKind(1)
    """The system refused."""
    comptime FILE_TOO_LARGE = HostErrorKind(2)
    """A file above the limit of a limited read."""
    comptime OTHER = HostErrorKind(3)
    """Anything else, with its own message."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct HostError(Copyable, Movable, Writable):
    """The error of a host call (the Rust `io::Error`): a kind and a message.
    A message that is empty reads as the words of its kind."""

    var kind: HostErrorKind
    """The kind."""
    var message: String
    """The message; empty for the plain `not_found`, `permission_denied` and
    `file_too_large`."""

    def __init__(out self, kind: HostErrorKind, message: String):
        """An error of `kind` that reads as `message`."""
        self.kind = kind
        self.message = message

    @staticmethod
    def not_found() -> HostError:
        """Nothing is there."""
        return HostError(HostErrorKind.NOT_FOUND, "")

    @staticmethod
    def permission_denied() -> HostError:
        """The system refused."""
        return HostError(HostErrorKind.PERMISSION_DENIED, "")

    @staticmethod
    def file_too_large() -> HostError:
        """A file is above the limit."""
        return HostError(HostErrorKind.FILE_TOO_LARGE, "")

    @staticmethod
    def other(message: String) -> HostError:
        """Any other failure, in `message`."""
        return HostError(HostErrorKind.OTHER, message)

    def text(self) -> String:
        """What the error reads as: its message, or the words of its kind when
        it has none."""
        var words = self.message
        if self.message.byte_length() > 0:
            pass
        elif self.kind == HostErrorKind.NOT_FOUND:
            words = "entity not found"
        elif self.kind == HostErrorKind.PERMISSION_DENIED:
            words = "permission denied"
        elif self.kind == HostErrorKind.FILE_TOO_LARGE:
            words = "file too large"
        return words^

    def write_to(self, mut writer: Some[Writer]):
        """Writes `text()`."""
        writer.write(self.text())


trait Host(Movable):
    """The machine: files, programs and the effective user. Paths are
    absolute. A call that fails raises a `HostError`; `None` is "nothing is
    there". A call that records what it did (`run` on the fake host) takes
    `mut self`; the reads take `self`."""

    def euid(self) -> Int:
        """The effective user id."""
        ...

    def egid(self) -> Int:
        """The effective group id."""
        ...

    def canonical(self, path: String) raises HostError -> String:
        """`path` with every symbolic link on the way resolved. The part of
        the path that does not exist yet is kept as given. Raises the system's
        error, other than "not found"; too many links."""
        ...

    def stat(self, path: String) raises HostError -> Optional[Meta]:
        """`lstat` of `path` (a link on the way is refused, a link at the end
        is reported as such); `None` when there is nothing there."""
        ...

    def read(self, path: String) raises HostError -> Optional[List[UInt8]]:
        """The bytes of the file at `path`; `None` when there is nothing
        there. The real host follows no link: not one on the way, and not the
        file itself."""
        ...

    def read_limited(self, path: String, limit: Int) raises HostError -> Optional[List[UInt8]]:
        """Like `read`, but a file longer than `limit` bytes raises
        `FILE_TOO_LARGE`; no more than `limit + 1` bytes are read."""
        ...

    def write(mut self, path: String, mode: Int, owner: Ids, bytes: List[UInt8]) raises HostError:
        """Writes `bytes` to `path` with exactly `mode`, owned by `owner`,
        replacing any file there in one step."""
        ...

    def mkdir(mut self, path: String, mode: Int, owner: Ids) raises HostError:
        """Makes the directory `path` (and any parent that is missing, as
        root's 0755) with exactly `mode`, owned by `owner`; one that is there
        is brought to them."""
        ...

    def remove(mut self, path: String) raises HostError:
        """Removes the file at `path`; nothing there is not an error."""
        ...

    def run(mut self, cmd: Cmd) raises HostError -> RunOutput:
        """Runs `cmd` to its end. Raises when the program could not be started
        (a program that ran and failed is a `RunOutput`)."""
        ...
