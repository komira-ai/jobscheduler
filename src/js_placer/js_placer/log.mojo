# =============================================================================
# log.mojo: `PlaceLog`, where the placer says what it does (the learned sizes,
# the checks of the profiles, the store writes), and the lines a test reads back.
#
# The port of the `tracing` events (`info!`, `warn!`, `debug!`) of
# crates/js-sched-placer and of the `Lines` writer its tests read them through,
# a `tracing_subscriber::fmt()` without time and without colour.
#
# A line is `<L> <message>` or, with the target, `<L> <target>: <message>`, and
# then ` <name>=<value>` for each field in the order given, where `<L>` is the
# level right-aligned to five characters: `DEBUG`, ` INFO`, ` WARN`.
#
# Differences from Rust:
#
#   - There is no global subscriber: a `JobSizes` holds its `PlaceLog` and
#     every function that says a line reads it from there (or is given it).
#     A `PlaceLog.silent()` drops every line; the capturing logs keep them for
#     `taken` and `lines` and write nothing to a stream.
#   - A field's value is the text the caller rendered: a `Display` field is its
#     text, a `&str` field without `%` is `quoted(text)`, as `tracing` writes a
#     string value.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex


struct LogLevel(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How loudly a line speaks: `LogLevel.Debug`, `LogLevel.Info` or
    `LogLevel.Warn`."""

    var _v: UInt8

    # The quietest level.
    comptime Debug = LogLevel(0)
    # What a run of the placer is told of.
    comptime Info = LogLevel(1)
    # What went wrong and was let go.
    comptime Warn = LogLevel(2)

    def __init__(out self, v: UInt8):
        """The level numbered `v` (the constants name the valid ones)."""
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def at_least(self, floor: LogLevel) -> Bool:
        """Whether this level is `floor` or louder."""
        return self._v >= floor._v

    def label(self) -> String:
        """The level as the line writes it: `DEBUG`, ` INFO` or ` WARN`."""
        if self._v == 0:
            return String("DEBUG")
        if self._v == 1:
            return String(" INFO")
        return String(" WARN")


@fieldwise_init
struct LogField(Copyable, Equatable, Movable):
    """One field of a line: a name and the text of its value, written
    ` name=value`."""

    var name: String
    """The field's name."""
    var value: String
    """The value's text, rendered by the caller."""

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value


def quoted(text: String) -> String:
    """`text` in double quotes with the escapes Rust's `Debug` for a string
    writes: a backslash before a quote and a backslash, and the backslash
    escapes of a newline, a carriage return, a tab and a zero character."""
    var out = String('"')
    for ch in text.codepoint_slices():
        var piece = String(ch)
        if piece == '"':
            out += '\\"'
        elif piece == "\\":
            out += "\\\\"
        elif piece == "\n":
            out += "\\n"
        elif piece == "\r":
            out += "\\r"
        elif piece == "\t":
            out += "\\t"
        elif piece == chr(0):
            out += "\\0"
        else:
            out += piece
    out += '"'
    return out^


struct _LogCell(Movable):
    """The lock and what it guards, shared by the copies of one log."""

    var mutex: SpinMutex
    var floor: Optional[LogLevel]
    var targets: Bool
    var lines: List[String]

    def __init__(out self, floor: Optional[LogLevel], targets: Bool):
        self.mutex = SpinMutex()
        self.floor = floor.copy()
        self.targets = targets
        self.lines = List[String]()


struct PlaceLog(Copyable, Movable):
    """A shared handle: a copy says its lines into the same list."""

    var _cell: ArcPointer[_LogCell]

    def __init__(out self):
        """A log that drops every line (`silent`)."""
        self._cell = ArcPointer[_LogCell](_LogCell(Optional[LogLevel](), False))

    @staticmethod
    def silent() -> Self:
        """A log that drops every line: what a `JobSizes` has until
        `with_log` gives it another."""
        return Self()

    @staticmethod
    def capturing() -> Self:
        """A log that keeps the INFO and WARN lines, with no target in the
        text."""
        var log = Self()
        log._cell = ArcPointer[_LogCell](_LogCell(Optional[LogLevel](LogLevel.Info), False))
        return log^

    @staticmethod
    def capturing_targets() -> Self:
        """A log that keeps the INFO and WARN lines, each with its target."""
        var log = Self()
        log._cell = ArcPointer[_LogCell](_LogCell(Optional[LogLevel](LogLevel.Info), True))
        return log^

    @staticmethod
    def capturing_debug_targets() -> Self:
        """A log that keeps the DEBUG, INFO and WARN lines, each with its
        target."""
        var log = Self()
        log._cell = ArcPointer[_LogCell](_LogCell(Optional[LogLevel](LogLevel.Debug), True))
        return log^

    def enabled(self, level: LogLevel) -> Bool:
        """Whether a line at `level` is kept: a caller that builds its fields
        at some cost asks first."""
        ref cell = self._cell[]
        if not cell.floor:
            return False
        return level.at_least(cell.floor.value())

    def say(self, level: LogLevel, target: String, message: String, fields: List[LogField]):
        """Says `message` at `level` from `target` with `fields` after it, when
        the log keeps lines of that level."""
        ref cell = self._cell[]
        if not cell.floor:
            return
        if not level.at_least(cell.floor.value()):
            return
        var line = level.label() + " "
        if cell.targets:
            line += target + ": "
        line += message
        for i in range(len(fields)):
            line += " " + fields[i].name + "=" + fields[i].value
        cell.mutex.lock()
        cell.lines.append(line^)
        cell.mutex.unlock()

    def taken(self) -> List[String]:
        """Every line said so far, oldest first, and the list emptied: the next
        call answers only the lines said after this one."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.lines.copy()
        cell.lines = List[String]()
        cell.mutex.unlock()
        return out^

    def lines(self) -> List[String]:
        """Every line said so far, oldest first, kept."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.lines.copy()
        cell.mutex.unlock()
        return out^
