# =============================================================================
# flags_file.mojo: `--flags-file <PATH>`: flags kept in a file, so a unit or a
# launchd job that cannot name the host's server and pool (a package is public
# and the same on every host) still passes them as flags.
#
# The port of crates/js-agent/src/flags_file.rs. `expand` runs before the
# flags are read. It replaces the pair `--flags-file PATH` (or the one word
# `--flags-file=PATH`) by the words of the file, in place, so a word given after
# the pair on the command line is read after the file's. The file has one
# argument word per line, such as `--server=https://leases.example:7300`;
# surrounding whitespace is trimmed, and empty lines and lines that start with
# `#` are skipped. `words` is that line rule alone.
#
# The file is trusted like a command line: it must be a regular file (a link is
# followed), owned by the user running the agent or by root, not writable by
# group or others, and at most `MAX_BYTES` of UTF-8. Every line must start with
# `--`, none may be `FLAG` again, and the flag may be given only once.
#
# Differences from Rust: a file that cannot be read says what komira's call
# said (`openat(fd -100, 'x'): ENOENT (errno 2)`), not the C library's text;
# the words are `String`s of UTF-8 (the arguments of Mojo's `argv` are), so the
# Rust case of a word that is not UTF-8 does not exist.
# =============================================================================

from libc.process_calls import geteuid

from .seams import (
    FileFacts,
    FileReader,
    ReadFailed,
    SystemFiles,
    read_file_facts,
)
from .text import is_utf8, octal, rust_lines, rust_trim

comptime FLAG = "--flags-file"
"""The flag that names the file."""

comptime MAX_BYTES: UInt64 = 64 * 1024
"""The most bytes a flags file may hold."""


@fieldwise_init
struct FlagsFileErrorKind(Equatable, ImplicitlyCopyable, Movable):
    """Why a flags file was refused: its kind. `REPEATED`: the flag was given
    twice. `MISSING_PATH`: the flag was the last word. `UNREADABLE`: the file
    cannot be read. `NOT_REGULAR`: it is not a regular file. `WRITABLE`: group
    or others can write it. `OWNER`: it is neither the agent's user's nor
    root's. `TOO_LARGE`: it is larger than `MAX_BYTES`. `NOT_UTF8`: it is not
    text. `NESTED`: a line is `--flags-file`. `NOT_A_FLAG`: a line does not
    start with `--`. `LINE`: a line of the file is wrong (the kind of the line
    is `FlagsFileError.line_kind`)."""

    var _kind: Int

    comptime REPEATED = FlagsFileErrorKind(1)
    comptime MISSING_PATH = FlagsFileErrorKind(2)
    comptime UNREADABLE = FlagsFileErrorKind(3)
    comptime NOT_REGULAR = FlagsFileErrorKind(4)
    comptime WRITABLE = FlagsFileErrorKind(5)
    comptime OWNER = FlagsFileErrorKind(6)
    comptime TOO_LARGE = FlagsFileErrorKind(7)
    comptime NOT_UTF8 = FlagsFileErrorKind(8)
    comptime NESTED = FlagsFileErrorKind(9)
    comptime NOT_A_FLAG = FlagsFileErrorKind(10)
    comptime LINE = FlagsFileErrorKind(11)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind


struct FlagsFileError(Copyable, Movable, Writable):
    """Why a flags file was refused. `message` is the whole text: it names the
    file and says why, and never holds a byte of a line that is wrong beyond
    its number."""

    var kind: FlagsFileErrorKind
    """Which rule was broken."""
    var message: String
    """The whole text of the error."""
    var line_kind: FlagsFileErrorKind
    """For a `LINE` error, the kind of the line rule that failed (`NESTED` or
    `NOT_A_FLAG`); for any other, the same as `kind`."""

    def __init__(out self, kind: FlagsFileErrorKind, var message: String):
        self.kind = kind
        self.message = message^
        self.line_kind = kind

    def __init__(
        out self,
        kind: FlagsFileErrorKind,
        var message: String,
        line_kind: FlagsFileErrorKind,
    ):
        self.kind = kind
        self.message = message^
        self.line_kind = line_kind

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


def words(text: String) raises FlagsFileError -> List[String]:
    """The words of a flags file's text, one per line: each line trimmed,
    empty lines and lines that start with `#` skipped.

    Raises `NESTED` for a line that names `--flags-file` (alone or with `=`)
    and `NOT_A_FLAG` for a line that does not start with `--` (or is only
    `--`)."""
    var found = List[String]()
    var lines = rust_lines(text)
    for at in range(len(lines)):
        var line = rust_trim(lines[at])
        if line.byte_length() == 0 or line.startswith("#"):
            continue
        var number = at + 1
        if line == String(FLAG) or line.startswith(String(FLAG) + "="):
            raise FlagsFileError(
                FlagsFileErrorKind.NESTED,
                "line "
                + String(number)
                + ": "
                + String(FLAG)
                + " may not appear in a flags file",
            )
        if line.byte_length() <= 2 or not line.startswith("--"):
            raise FlagsFileError(
                FlagsFileErrorKind.NOT_A_FLAG,
                "line "
                + String(number)
                + ": not a flag (every line must start with --)",
            )
        found.append(line^)
    return found^


def read_system(path: String) raises ReadFailed -> FileFacts:
    """The facts of the file at `path` from the system: the file is opened (a
    link is followed, a pipe is not waited on) and looked at through the
    descriptor; a regular file is read for at most `MAX_BYTES + 1` bytes. A
    failure raises the text of the failed call."""
    return read_file_facts(path, MAX_BYTES)


def _words_of[
    R: FileReader
](path: String, euid: UInt32, files: R) raises FlagsFileError -> List[String]:
    """The words of the file at `path`, after the checks of `expand_with`."""
    var named = String(FLAG) + " " + path
    var facts: FileFacts
    try:
        facts = files.facts(path)
    except e:
        raise FlagsFileError(
            FlagsFileErrorKind.UNREADABLE,
            named + ": cannot be read: " + e.message,
        )
    if not facts.regular:
        raise FlagsFileError(
            FlagsFileErrorKind.NOT_REGULAR, named + ": not a regular file"
        )
    if (facts.mode & 0o022) != 0:
        raise FlagsFileError(
            FlagsFileErrorKind.WRITABLE,
            named
            + ": writable by group or others (mode "
            + octal(facts.mode, 4)
            + ")",
        )
    if facts.uid != euid and facts.uid != 0:
        raise FlagsFileError(
            FlagsFileErrorKind.OWNER,
            named
            + ": owned by user "
            + String(Int(facts.uid))
            + ", not by the user running the agent or root",
        )
    if UInt64(len(facts.bytes)) > MAX_BYTES:
        raise FlagsFileError(
            FlagsFileErrorKind.TOO_LARGE,
            named + ": larger than " + String(MAX_BYTES) + " bytes",
        )
    if not is_utf8(Span(facts.bytes)):
        raise FlagsFileError(
            FlagsFileErrorKind.NOT_UTF8, named + ": not UTF-8 text"
        )
    var text = String(unsafe_from_utf8=Span(facts.bytes))
    try:
        return words(text)
    except e:
        raise FlagsFileError(
            FlagsFileErrorKind.LINE, named + ": " + e.message, e.kind
        )


def expand_with[
    R: FileReader
](args: List[String], euid: UInt32, files: R) raises FlagsFileError -> List[
    String
]:
    """`args` (the program name first) with `--flags-file PATH` replaced by
    the file's words, in place. `euid` is the user the file may belong to
    besides root; `files` gives the facts of a file.

    The pair `--flags-file PATH` or the one word `--flags-file=PATH` is
    replaced; the program name is never read as a flag. Raises a
    `FlagsFileError`: the flag twice (`REPEATED`, before the second file is
    read) or without a path, a file that cannot be read, is not a regular
    file, is writable by group or others, belongs to another user, is too
    large or not UTF-8, or a line that breaks the rule of `words` (`LINE`)."""
    var out = List[String]()
    var given = False
    if len(args) > 0:
        out.append(args[0].copy())
    var flag = String(FLAG)
    var attached = flag + "="
    var i = 1
    while i < len(args):
        var word = args[i].copy()
        var path = String()
        if word == flag:
            if i + 1 >= len(args):
                raise FlagsFileError(
                    FlagsFileErrorKind.MISSING_PATH,
                    flag + ": needs a path",
                )
            path = args[i + 1].copy()
            i += 2
        elif word.startswith(attached):
            var from_at = attached.byte_length()
            path = String(unsafe_from_utf8=word.as_bytes()[from_at:])
            i += 1
        else:
            out.append(word^)
            i += 1
            continue
        if given:
            raise FlagsFileError(
                FlagsFileErrorKind.REPEATED, flag + ": given more than once"
            )
        given = True
        var found = _words_of(path, euid, files)
        for k in range(len(found)):
            out.append(found[k].copy())
    return out^


def expand(args: List[String]) raises FlagsFileError -> List[String]:
    """`expand_with` for the user running the agent and the machine's files."""
    return expand_with(args, geteuid(), SystemFiles())
