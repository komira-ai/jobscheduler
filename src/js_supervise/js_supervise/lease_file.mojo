# =============================================================================
# lease_file.mojo: the file in a lease directory that names its supervisor.
#
# The port of `recorded_supervisor` and `note_supervisor` of
# `crates/js-supervise/src/lib.rs`. The file holds `<pid> <start>\n`. It is
# opened without following a link and without waiting on a pipe, and at most 64
# bytes of it are read; the words are split at white space as Rust's
# `split_whitespace` does for ASCII (a space, tab, newline, vertical tab, form
# feed, carriage return), and a number is decimal digits with an optional `+`
# before them, as `u32::from_str` and `u64::from_str` read one.
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat, unlinkat
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.path_calls import _valid_utf8

from ._fdio import FdRead, read_fd
from .identity import SupervisorId
from .record import supervisor_path

# The most bytes of the supervisor file that are read.
comptime _MAX_FILE: Int = 64


def _is_space(byte: UInt8) -> Bool:
    """Whether `byte` is ASCII white space."""
    return byte == 32 or (byte >= 9 and byte <= 13)


def _words(bytes: Span[UInt8, _]) -> List[List[UInt8]]:
    """The runs of `bytes` between white space."""
    var words = List[List[UInt8]]()
    var word = List[UInt8]()
    for i in range(len(bytes)):
        if _is_space(bytes[i]):
            if len(word) > 0:
                words.append(word^)
                word = List[UInt8]()
        else:
            word.append(bytes[i])
    if len(word) > 0:
        words.append(word^)
    return words^


def parse_unsigned(word: Span[UInt8, _], limit: UInt64) -> Optional[UInt64]:
    """The number `word` writes in decimal, with an optional `+` before the
    digits; nothing for another word or a number above `limit`."""
    var at = 0
    if len(word) > 0 and word[0] == UInt8(ord("+")):
        at = 1
    if at >= len(word):
        return None
    var value = UInt64(0)
    for i in range(at, len(word)):
        if word[i] < UInt8(ord("0")) or word[i] > UInt8(ord("9")):
            return None
        var digit = UInt64(word[i] - UInt8(ord("0")))
        if value > (limit - digit) // 10:
            return None
        value = value * 10 + digit
    return Optional[UInt64](value)


def _read_file(path: String) -> Optional[FdRead]:
    """The first bytes of the file `path`, opened without following a link or
    waiting on a pipe; nothing when it cannot be opened."""
    try:
        var flags = OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK
        var fd = openat(at_cwd(), path, flags)
        var read = read_fd(fd.raw(), _MAX_FILE)
        _ = fd^
        return Optional[FdRead](read^)
    except:
        return None


def recorded_supervisor(lease: String) -> Optional[SupervisorId]:
    """The supervisor the lease directory `lease` names: the pid and start
    time `note_supervisor` wrote there, for a teardown that has no other
    record of the lease. Nothing when there is no such file or it names none.
    It is opened without following a link or waiting on a pipe. The directory
    is the job user's: a caller signals the process only when it runs as the
    job user (`SupervisorId.runs_as`) and supervises this lease
    (`SupervisorId.supervises`)."""
    var found = _read_file(supervisor_path(lease))
    if not found:
        return None
    var read = found.take()
    if read.errno != 0 or not _valid_utf8(Span(read.bytes)):
        return None
    var words = _words(Span(read.bytes))
    if len(words) < 2:
        return None
    var pid = parse_unsigned(Span(words[0]), UInt64(UInt32.MAX))
    var start = parse_unsigned(Span(words[1]), UInt64.MAX)
    if not pid or not start:
        return None
    return Optional[SupervisorId](SupervisorId(UInt32(pid.value()), start.value()))


def note_supervisor(lease: String, id: SupervisorId):
    """Writes `id` to the supervisor file of `lease`, as root into a directory
    the job user writes: what is in its place is removed (a link is removed,
    not followed) and the file is made new, so a link put there cannot send the
    write elsewhere. Best effort: the ledger's record is the agent's own, and
    this file only serves a teardown that has lost that, so a step that fails
    is not reported."""
    var path = supervisor_path(lease)
    try:
        unlinkat(at_cwd(), path, False)
    except:
        pass
    var flags = OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE
    var opened = Optional[OwnedFd]()
    try:
        opened = Optional[OwnedFd](openat(at_cwd(), path, flags, 0o644))
    except:
        return
    var fd = opened.take()
    var text = String(id.pid) + " " + String(id.start) + "\n"
    try:
        _ = write_all_fd(fd.raw(), Span(text.as_bytes()), "the supervisor file")
    except:
        pass
    _ = fd^
