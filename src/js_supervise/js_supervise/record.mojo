# =============================================================================
# record.mojo: the values of an exit record, its constants and its paths.
#
# The port of the types, constants and path functions of
# `crates/js-supervise/src/lib.rs`. The Rust enum `RunEnd` is a struct with a
# tag (the way `js_types.Decision` is): build one with `RunEnd.Exited` or
# `RunEnd.Failed`, ask which it is with `is_exited` and `is_failed`. A Rust
# `Duration` is a count of milliseconds (`SUPERVISED_POLL_MS`,
# `READY_WAIT_MS`), and a Rust `&Path` or `PathBuf` is a `String`.
# =============================================================================

# The word a supervisor writes to its standard output once it has made its
# files.
comptime READY: String = "supervising\n"

# How often `Supervised.wait` looks for the end of the run, in milliseconds.
comptime SUPERVISED_POLL_MS: Int64 = 50

# How long a start waits for the ready word before it gives up on the
# supervisor, in milliseconds.
comptime READY_WAIT_MS: Int = 30_000

# How a run ends whose supervisor is gone and left no exit record.
comptime GONE: String = "the supervisor ended without an exit record"

# The most bytes of each stream's tail an exit record holds: the writer keeps
# the last bytes of a longer tail, so that a record is always one
# `read_exit_record` accepts.
comptime MAX_TAIL_RECORDED: Int = 4 * 1024 * 1024

# The most bytes of an exit record that are read: two streams of
# `MAX_TAIL_RECORDED` bytes in two hexadecimal digits each, and 64 KiB for the
# rest.
comptime MAX_RECORD: Int = 2 * 2 * MAX_TAIL_RECORDED + 64 * 1024


struct RunEnd(Copyable, Equatable, Movable, Writable):
    """How one `crun run` ended: `RunEnd.Exited(code)`, `crun` exited with
    this status (the container's exit code, `128 + n` if it was killed by
    signal `n`, or `crun`'s own failure, told apart by the log), or
    `RunEnd.Failed(why)`, `crun` could not be run or its task did not finish."""

    comptime EXITED: UInt8 = 0
    comptime FAILED: UInt8 = 1

    var kind: UInt8
    var code: Int32
    var why: String

    def __init__(out self, kind: UInt8, code: Int32, var why: String):
        """Internal: build a value from its raw parts. Use `Exited` or
        `Failed`; this takes any parts, and a value with a payload its kind
        does not carry still compares and writes without failing."""
        self.kind = kind
        self.code = code
        self.why = why^

    @staticmethod
    def Exited(code: Int32) -> Self:
        """`crun run` exited with the status `code`."""
        return Self(Self.EXITED, code, String())

    @staticmethod
    def Failed(var why: String) -> Self:
        """`crun` could not be run, or its task did not finish, for the
        reason `why`."""
        return Self(Self.FAILED, Int32(0), why^)

    def is_exited(self) -> Bool:
        """Whether this is `Exited`."""
        return self.kind == Self.EXITED

    def is_failed(self) -> Bool:
        """Whether this is `Failed`."""
        return self.kind == Self.FAILED

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.EXITED:
            return self.code == other.code
        return self.why == other.why

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Exited(<code>)` or `Failed(<why>)`."""
        if self.kind == Self.EXITED:
            writer.write("Exited(", self.code, ")")
        else:
            writer.write("Failed(", self.why, ")")


struct StreamTail(Copyable, Equatable, Movable, Writable):
    """What one stream of a job wrote."""

    # The last bytes: at most the capture's tail limit of them, as written (not
    # necessarily UTF-8, and cut anywhere).
    var bytes: List[UInt8]
    # How many bytes the job wrote in all.
    var total: UInt64
    # Whether the stream's file lacks bytes the job wrote: past the cap, or
    # after the file could not be written.
    var file_cut: Bool

    def __init__(out self):
        """An empty stream: no bytes, none written, nothing cut."""
        self.bytes = List[UInt8]()
        self.total = 0
        self.file_cut = False

    def __init__(out self, var bytes: List[UInt8], total: UInt64, file_cut: Bool):
        """A stream of the last `bytes` of `total` written."""
        self.bytes = bytes^
        self.total = total
        self.file_cut = file_cut

    def __eq__(self, other: Self) -> Bool:
        return (
            self.bytes == other.bytes
            and self.total == other.total
            and self.file_cut == other.file_cut
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the byte count of the tail, the total and the cut flag."""
        writer.write(
            "StreamTail(", len(self.bytes), " bytes of ", self.total, ", file_cut: ", self.file_cut, ")"
        )


struct LogTail(Copyable, Equatable, Movable, Writable):
    """What a job wrote to its two streams, apart."""

    var stdout: StreamTail
    var stderr: StreamTail

    def __init__(out self):
        """Both streams empty."""
        self.stdout = StreamTail()
        self.stderr = StreamTail()

    def __init__(out self, var stdout: StreamTail, var stderr: StreamTail):
        """The tails of the standard output and the standard error."""
        self.stdout = stdout^
        self.stderr = stderr^

    def __eq__(self, other: Self) -> Bool:
        return self.stdout == other.stdout and self.stderr == other.stderr

    def write_to(self, mut writer: Some[Writer]):
        """Writes both streams."""
        writer.write("LogTail(stdout: ", self.stdout, ", stderr: ", self.stderr, ")")


struct ExitRecord(Copyable, Equatable, Movable, Writable):
    """How a supervised container ended, as its supervisor wrote it."""

    # How `crun run` ended: the container's exit status, or why `crun` could
    # not be run.
    var end: RunEnd
    # What the container wrote, as the supervisor's capture ended with it.
    var tail: LogTail
    # The wall clock, in milliseconds since the Unix epoch, when the
    # supervisor wrote it.
    var finished_ms: UInt64

    def __init__(out self, var end: RunEnd, var tail: LogTail, finished_ms: UInt64):
        """A record of the end, the tails and the time it was written."""
        self.end = end^
        self.tail = tail^
        self.finished_ms = finished_ms

    def __eq__(self, other: Self) -> Bool:
        return (
            self.end == other.end
            and self.tail == other.tail
            and self.finished_ms == other.finished_ms
        )

    def write_to(self, mut writer: Some[Writer]):
        """Writes the end, the tails and the time."""
        writer.write("ExitRecord(", self.end, ", ", self.tail, ", finished_ms: ", self.finished_ms, ")")


struct ExitRecordError(Copyable, Equatable, Movable, Writable):
    """Why an exit record was not read or written: the file it names (`path`,
    empty when the text of a record was decoded alone) and the reason in words.
    The Rust functions return this as a `String`, `<path>: <reason>`, and so
    does `write_to`."""

    var path: String
    var reason: String

    def __init__(out self, var path: String, var reason: String):
        """The failure `reason` of the file `path`."""
        self.path = path^
        self.reason = reason^

    def __eq__(self, other: Self) -> Bool:
        return self.path == other.path and self.reason == other.reason

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<path>: <reason>`, or the reason alone for no path."""
        if self.path.byte_length() == 0:
            writer.write(self.reason)
        else:
            writer.write(self.path, ": ", self.reason)


def _join(dir: String, name: String) -> String:
    """`dir/name`, as Rust's `Path::join` makes it: no second slash after a
    directory that ends in one."""
    if dir.endswith("/"):
        return dir + name
    return dir + "/" + name


def exit_record_path(lease: String) -> String:
    """The exit record of the lease directory `lease`: `<lease>/exit.json`."""
    return _join(lease, "exit.json")


def staged_record_path(lease: String) -> String:
    """The file the record is written to before it is renamed into place."""
    return _join(lease, ".exit.json.tmp")


def supervisor_path(lease: String) -> String:
    """The file in the lease directory `lease` that names the supervisor
    started for it."""
    return _join(lease, "supervisor")
