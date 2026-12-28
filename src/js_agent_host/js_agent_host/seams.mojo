# =============================================================================
# seams.mojo: the machine, as the probes of the hello see it.
#
# The files the agent reads (`FileReader`) are a seam so that a test gives
# files that are not on the machine; the machine's own are `SystemFiles`. The
# programs the agent starts are a seam of komira's `hostkeeper_hook`
# (`CommandRunner`), which the caller gives, as Rust's js-agent is given
# `js_update_hook::CommandRunner`.
#
# `read_file_facts` and `read_descriptor` are the two reads of the machine this
# package makes: the facts of a file a flags file or a facts file is judged by,
# and the bytes of an open descriptor (komira's `libc` opens and checks a
# descriptor and has no read of one, so the file it holds is read through
# `/dev/fd/<fd>`, as `js_client`'s token file is).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat

from .text import is_utf8

# The most bytes the facts of a file hold, and one more when it is larger
# (`flags_file.MAX_BYTES`).
comptime _FACTS_CAP: UInt64 = 64 * 1024


@fieldwise_init
struct FileFacts(Copyable, Movable):
    """What is known of a file whose writer is checked: the facts a flags file
    or a facts file is judged by."""

    var regular: Bool
    """Whether it is a regular file after following links."""
    var mode: Int
    """Its permission bits (`st_mode & 0o7777`)."""
    var uid: UInt32
    """Its owner."""
    var bytes: List[UInt8]
    """Its content, at most the cap and one byte more when the file is larger;
    empty when it is not a regular file."""


struct ReadFailed(Copyable, Movable, Writable):
    """What a seam raises when a file cannot be read: the text says why."""

    var message: String
    """The text."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


trait FileReader(Movable, Deinitable):
    """The files the agent reads."""

    def read(self, path: String) raises ReadFailed -> String:
        """The text of the file at `path`, or `<path>: <why>` when it cannot
        be read or is not UTF-8."""
        ...

    def facts(self, path: String) raises ReadFailed -> FileFacts:
        """The facts of the file at `path` whose writer is checked: a link is
        followed, and a pipe is not waited on."""
        ...


def read_descriptor(fd: Int32, cap: Int) raises ReadFailed -> List[UInt8]:
    """The first `cap` bytes of the file open as `fd` (all of it when it is
    shorter), read through `/dev/fd/<fd>`, which opens the file the
    descriptor holds, not whatever its path names now. The descriptor stays
    open: its owner closes it."""
    var out = List[UInt8]()
    try:
        with open("/dev/fd/" + String(Int(fd)), "r") as file:
            out = file.read_bytes(cap)
    except e:
        raise ReadFailed(String(e))
    return out^


def read_file_facts(path: String, cap: UInt64) raises ReadFailed -> FileFacts:
    """The facts of the file at `path`: it is opened following links and
    without blocking, looked at through the descriptor, and, when it is a
    regular file, read for at most `cap + 1` bytes. A failure raises the text
    of the failed call."""
    var fd: OwnedFd
    var seen: FileStat
    try:
        fd = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NONBLOCK)
        seen = fstat(fd.raw())
    except e:
        raise ReadFailed(String(e))
    var regular = seen.kind == FileKind.REGULAR
    var bytes = List[UInt8]()
    if regular:
        bytes = read_descriptor(fd.raw(), Int(cap) + 1)
    _ = fd^
    return FileFacts(regular, seen.mode & 0o7777, seen.uid, bytes^)


@fieldwise_init
struct SystemFiles(FileReader, Copyable, Movable):
    """The machine's files."""

    def read(self, path: String) raises ReadFailed -> String:
        """The text of the file at `path`. A failure raises
        `<path>: <why>`; bytes that are not UTF-8 raise
        `<path>: stream did not contain valid UTF-8`."""
        var bytes = List[UInt8]()
        try:
            with open(path, "r") as f:
                bytes = f.read_bytes()
        except e:
            raise ReadFailed(path + ": " + String(e))
        if not is_utf8(Span(bytes)):
            raise ReadFailed(path + ": stream did not contain valid UTF-8")
        return String(unsafe_from_utf8=Span(bytes))

    def facts(self, path: String) raises ReadFailed -> FileFacts:
        """The facts of the file at `path`, read as `flags_file.read_system`
        reads them."""
        return read_file_facts(path, _FACTS_CAP)
