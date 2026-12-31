# =============================================================================
# _log.mojo: `LogSink`, where the store says what it passes over, and the
# lines a test reads back. Internal to the package (its name starts with an
# underscore); the root re-exports `LogSink` and `LogLevel`.
#
# The port of the `tracing::warn!` and `tracing::info!` calls of crates/js-jobs
# (store/*.rs) and of the `Lines` writer the Rust tests of store/tests.rs and
# store/ending.rs read them through (`said.contains(..)`).
#
# A line is `<LEVEL> <message>` and then, for each field, ` <name>=<value>`:
# `WARN a job row a later build wrote is left out of the list key=job/later`,
# `INFO freed allocations past their retention deleted collected=1`. The
# message comes first and the fields after it in the order given, as tracing's
# `fmt` writes them.
#
# Differences from the Rust code:
#
#   - There is no global subscriber: a `JobStore` holds its `LogSink`
#     (`JobStore.with_log`). A sink made by `LogSink()` only writes to stderr;
#     one made by `LogSink.capturing()` also keeps every line for `lines()`.
#   - A line carries no timestamp and no module path; tracing's layout is not
#     copied.
# =============================================================================

from std.memory import ArcPointer
from std.sys import stderr

from sync import SpinMutex


@fieldwise_init
struct LogLevel(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How loudly a line speaks: `LogLevel.Warn`, `LogLevel.Info` or `LogLevel.Error`."""

    var _v: UInt8

    comptime Warn = LogLevel(_v=0)
    comptime Info = LogLevel(_v=1)
    comptime Error = LogLevel(_v=2)

    def name(self) -> String:
        """`WARN`, `INFO` or `ERROR`, as tracing writes the level."""
        if self._v == 0:
            return "WARN"
        if self._v == 2:
            return "ERROR"
        return "INFO"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name()`."""
        writer.write(self.name())


@fieldwise_init
struct LogField(Copyable, Movable):
    """One field of a line: a name and the text of its value (a key, a count),
    written ` name=value`."""

    # The field's name.
    var name: String
    # The value's text.
    var value: String


def render_line(level: LogLevel, message: String, fields: List[LogField]) -> String:
    """The line `level` says: `<LEVEL> <message>` and ` <name>=<value>` for each
    of `fields`, in order."""
    var out = level.name() + " " + message
    for i in range(len(fields)):
        out += " " + fields[i].name + "=" + fields[i].value
    return out^


struct _LogCell(Movable):
    """The lock and what it guards, shared by the copies of one sink."""

    var mutex: SpinMutex
    var capturing: Bool
    var lines: List[String]

    def __init__(out self, capturing: Bool):
        self.mutex = SpinMutex()
        self.capturing = capturing
        self.lines = List[String]()


struct LogSink(Copyable, Movable):
    """Where a store says what it passes over. A copy is a handle to the same
    sink, so every holder's lines land in the one list."""

    var _cell: ArcPointer[_LogCell]

    def __init__(out self):
        """A sink that only writes its lines to stderr."""
        self._cell = ArcPointer[_LogCell](_LogCell(False))

    @staticmethod
    def capturing() -> Self:
        """A sink that writes its lines to stderr and keeps them for `lines`."""
        var sink = Self()
        sink._cell = ArcPointer[_LogCell](_LogCell(True))
        return sink^

    def is_capturing(self) -> Bool:
        """Whether this sink keeps its lines."""
        return self._cell[].capturing

    def say(self, level: LogLevel, line: String):
        """Says `line` (a message and its fields, as `render_line` after the
        level): to stderr as `<LEVEL> <line>`, and into the list when this sink
        captures."""
        var full = level.name() + " " + line
        ref cell = self._cell[]
        if cell.capturing:
            cell.mutex.lock()
            cell.lines.append(full.copy())
            cell.mutex.unlock()
        print(full, file=stderr)

    def say_fields(self, level: LogLevel, message: String, fields: List[LogField]):
        """Says `message` with `fields` after it, as tracing writes an event:
        ` name=value` for each field in order."""
        var line = message.copy()
        for i in range(len(fields)):
            line += " " + fields[i].name + "=" + fields[i].value
        self.say(level, line)

    def lines(self) -> List[String]:
        """The lines said so far, each as `<LEVEL> <line>`, oldest first; empty
        when this sink does not capture."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.lines.copy()
        cell.mutex.unlock()
        return out^

    def text(self) -> String:
        """The lines said so far, each followed by a newline: what the Rust
        tests read as `said`."""
        var all = self.lines()
        var out = String()
        for i in range(len(all)):
            out += all[i] + "\n"
        return out^
