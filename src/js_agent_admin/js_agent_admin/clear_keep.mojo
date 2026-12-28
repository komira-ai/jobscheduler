# =============================================================================
# clear_keep.mojo: what a clear keeps, and the record of it.
#
# The port of crates/js-agent/src/clear_taint/keep.rs: the names the files are
# kept under, the moves that never write over a file, the words that say what
# was kept, and the record of the clear in the state root.
#
#   taint.json    kept as taint.json.cleared-<stamp>-by-<operator>
#   taint.pinned  kept as taint.pinned.cleared-<stamp>-by-<operator>
#   owed-<run>    kept as owed.<run>.cleared-<stamp>-by-<operator>
#   (the record)  taint.cleared-<stamp>-by-<operator>.json
#
# A kept owed record does not begin `owed-`: the agent reads every such name as
# a run whose checks are owed.
#
# Differences from Rust: the files of the record are made durable with
# fdatasync (komira's libc has no fsync), and the typed error of this port is
# `ClearError`, a message that the verb puts in its report.
# =============================================================================

from std.os import remove

from libc.at_calls import OpenFlags, at_cwd, openat, renameat
from libc.fd_calls import fdatasync
from libc.fd_write_all import write_all_fd
from libc.path_calls import LinkAnswer, link_create_only

from js_agent_core.state_root import StateRoot
from js_wire import Taint
from js_wire.codec import begin_array, begin_object, end_array, end_object, item, member, text_of, write_string, write_u64

comptime MAX_OPERATOR: Int = 64
"""The most bytes of an operator's name."""


@fieldwise_init
struct ClearError(Copyable, Movable, Writable):
    """Why a clear's step failed: the text the report carries."""

    # The text, as the Rust verb words it.
    var message: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct Operator(Copyable, Movable):
    """Who clears the taint: 1 to `MAX_OPERATOR` of `A-Z a-z 0-9 . _ @ -`,
    not starting with `.` or `-`, so it can stand in a file name."""

    # The name.
    var name: String

    def __init__(out self, var name: String):
        """The operator of the given, already checked, name."""
        self.name = name^

    @staticmethod
    def parse(text: String) raises ClearError -> Operator:
        """The operator `--by` names; raises with the text that names the flag
        and the rule."""
        var bytes = text.as_bytes()
        var ok = len(bytes) >= 1 and len(bytes) <= MAX_OPERATOR and bytes[0] != UInt8(ord(".")) and bytes[0] != UInt8(ord("-"))
        for b in bytes:
            var alnum = (
                (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
                or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
                or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
            )
            if not (alnum or b == UInt8(ord(".")) or b == UInt8(ord("_")) or b == UInt8(ord("@")) or b == UInt8(ord("-"))):
                ok = False
        if not ok:
            raise ClearError("--by: 1 to 64 of A-Z a-z 0-9 . _ @ -, not starting with . or -")
        return Operator(text.copy())


@fieldwise_init
struct Stamp(Copyable, Movable):
    """When the clear was made: Unix seconds."""

    # Whole seconds since the epoch.
    var secs: UInt64

    @staticmethod
    def at(now_ms: UInt64) -> Stamp:
        """The stamp of `now_ms`, milliseconds since the epoch."""
        return Stamp(now_ms // 1000)


@fieldwise_init
struct Kept(Copyable, Movable):
    """A file kept aside: its name, and the name it is kept under."""

    # The file's name in the state root.
    var file: String
    # The name it is kept under.
    var kept_as: String


@fieldwise_init
struct KeepFailed(Copyable, Movable, Writable):
    """A move failed: what was kept before it, and why."""

    # What was kept before the failing move.
    var kept: List[Kept]
    # The failing move and the system's words.
    var message: String

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def _tail(stamp: Stamp, who: Operator) -> String:
    """The end of every kept name."""
    return "cleared-" + String(stamp.secs) + "-by-" + who.name


def kept_name(file: String, stamp: Stamp, who: Operator) -> String:
    """The name `file` is kept under; an owed record `owed-<run>` becomes
    `owed.<run>...`, which the agent does not read as owed."""
    if file.startswith("owed-"):
        return "owed." + String(file[byte=5:]) + "." + _tail(stamp, who)
    return file + "." + _tail(stamp, who)


def record_name(stamp: Stamp, who: Operator) -> String:
    """The name of the record of the clear."""
    return "taint.cleared-" + String(stamp.secs) + "-by-" + who.name + ".json"


def _move(from_path: String, to_path: String) raises:
    """Gives the file a second name that is not taken, then removes the first;
    a link is moved, not followed."""
    if link_create_only(from_path, to_path) == LinkAnswer.EXISTS:
        raise Error("File exists (the name is taken)")
    remove(from_path)


def keep_all(root: StateRoot, names: List[String], stamp: Stamp, who: Operator) raises KeepFailed -> List[Kept]:
    """Keeps each of `names` aside in `root`, in order, each under
    `kept_name`. A move never writes over a file: a name that is taken stops
    the clear. The sync of the directory that `record` ends with makes the
    moves durable."""
    var kept = List[Kept]()
    for file in names:
        var kept_as = kept_name(file, stamp, who)
        try:
            _move(root.path + "/" + file, root.path + "/" + kept_as)
        except e:
            raise KeepFailed(kept^, file + " could not be kept as " + kept_as + ": " + String(e))
        kept.append(Kept(file.copy(), kept_as^))
    return kept^


def said(kept: List[Kept]) -> String:
    """What was kept, in words: `kept a as b, c as d`, or that nothing was."""
    if len(kept) == 0:
        return "nothing was kept aside"
    var out = String("kept ")
    for i in range(len(kept)):
        if i > 0:
            out += ", "
        out += kept[i].file + " as " + kept[i].kept_as
    return out^


def _taint_said(taint: Optional[Taint]) -> String:
    """The taint in words: its reason, and its check and run when it names
    them."""
    if not taint:
        return "no marker"
    var found = taint.value().copy()
    var check = found.check.or_else(String("none"))
    var run = found.run_id.or_else(String("none"))
    return "reason " + found.reason + ", check " + check + ", run " + run


def told(stamp: Stamp, who: Operator, reason: String, taint: Optional[Taint], kept: List[Kept]) -> String:
    """The line that says what the clear did, for the journal and the last
    line."""
    return (
        "cleared the taint ("
        + _taint_said(taint)
        + ") at "
        + String(stamp.secs)
        + " by "
        + who.name
        + ": "
        + said(kept)
        + "; reason: "
        + reason
        + "; the lease server ends its record of the taint at the restarted agent's first heartbeat, except a host-job"
        " or host-unsafe taint, which stays until the operator's ClearHostTaint"
    )


def _body(stamp: Stamp, who: Operator, reason: String, taint: Optional[Taint], kept: List[Kept]) -> String:
    """The record's JSON, keys in byte order as serde_json writes them."""
    var buf = List[UInt8]()
    var sep = begin_object(buf)
    member(buf, sep, "by")
    write_string(buf, who.name)
    member(buf, sep, "cleared_at_unix_secs")
    write_u64(buf, stamp.secs)
    member(buf, sep, "kept")
    var items = begin_array(buf)
    for one in kept:
        item(buf, items)
        var pair = begin_object(buf)
        member(buf, pair, "file")
        write_string(buf, one.file)
        member(buf, pair, "kept_as")
        write_string(buf, one.kept_as)
        end_object(buf)
    end_array(buf)
    member(buf, sep, "reason")
    write_string(buf, reason)
    member(buf, sep, "taint")
    if taint:
        var found = taint.value().copy()
        var fields = begin_object(buf)
        if found.check:
            member(buf, fields, "check")
            write_string(buf, found.check.value())
        member(buf, fields, "reason")
        write_string(buf, found.reason)
        if found.run_id:
            member(buf, fields, "run_id")
            write_string(buf, found.run_id.value())
        end_object(buf)
    else:
        for b in "null".as_bytes():
            buf.append(b)
    end_object(buf)
    return text_of(buf)


def _sync_dir(dir: String) raises:
    """Makes what was created or moved in `dir` durable."""
    var fd = openat(at_cwd(), dir, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
    fdatasync(fd.raw())
    _ = fd^


def _write_record(dir: String, name: String, body: String) raises:
    """Writes the record to a temporary file of its own that must be new,
    syncs it, renames it into place and syncs the directory."""
    var temp = name + ".tmp"
    var fd = openat(at_cwd(), dir + "/" + temp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, 0o600)
    var text = body + "\n"
    _ = write_all_fd(fd.raw(), text.as_bytes(), name)
    fdatasync(fd.raw())
    _ = fd^
    renameat(at_cwd(), dir + "/" + temp, at_cwd(), dir + "/" + name)
    _sync_dir(dir)


def record(
    root: StateRoot, stamp: Stamp, who: Operator, reason: String, taint: Optional[Taint], kept: List[Kept]
) raises ClearError -> String:
    """Records the clear in `root` as `record_name`: written to a file of its
    own that must be new, synced and renamed into place, the directory synced
    (which also makes the moves of `keep_all` durable). It names when, by whom
    and why, the taint the marker held (null when there was none), and each
    file and the name it is kept under. Returns the record's name."""
    var name = record_name(stamp, who)
    try:
        _write_record(root.path, name, _body(stamp, who, reason, taint, kept))
    except e:
        raise ClearError(name + ": " + String(e))
    return name^
