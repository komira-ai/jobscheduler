# =============================================================================
# log.mojo: where the provider says what it passes over, and the lines a test
# reads back.
#
# The Mojo form of the `tracing` events of the Rust crate js-provider-gce. A
# line is `<LEVEL> <message>` and then ` <name>=<value>` for each field in the
# order given. There is no global subscriber: the provider and the catalog hold
# a `GceLog`. A log made by `silent()` keeps and writes nothing; one made by
# `capturing()` keeps every line, up to `MAX_LINES`, for `lines()` and drops the
# lines after that. A copy of a log is the same log.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

# The most lines a capturing log keeps.
comptime MAX_LINES: Int = 4096


@fieldwise_init
struct LogLevel(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How loudly a line speaks."""

    var _v: UInt8

    comptime Debug = LogLevel(_v=0)
    comptime Info = LogLevel(_v=1)
    comptime Warn = LogLevel(_v=2)
    comptime Error = LogLevel(_v=3)

    def name(self) -> String:
        """`DEBUG`, `INFO`, `WARN` or `ERROR`, as tracing writes the level."""
        if self._v == 0:
            return "DEBUG"
        if self._v == 1:
            return "INFO"
        if self._v == 2:
            return "WARN"
        return "ERROR"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name()`."""
        writer.write(self.name())


@fieldwise_init
struct LogField(Copyable, Movable):
    """One field of a line: a name and the text of its value, written
    ` name=value`."""

    # The field's name.
    var name: String
    # The value's text.
    var value: String


struct _LogCell(Movable):
    """The lock and what it guards, shared by the copies of one log."""

    var mutex: SpinMutex
    var capturing: Bool
    var lines: List[String]

    def __init__(out self, capturing: Bool):
        self.mutex = SpinMutex()
        self.capturing = capturing
        self.lines = List[String]()


struct GceLog(Copyable, Movable):
    """Where the provider says what it passes over. A copy is a handle to the
    same log, so every holder's lines land in the one list."""

    var _cell: ArcPointer[_LogCell]

    def __init__(out self, *, capturing: Bool):
        self._cell = ArcPointer[_LogCell](_LogCell(capturing))

    @staticmethod
    def silent() -> Self:
        """A log that keeps nothing."""
        return Self(capturing=False)

    @staticmethod
    def capturing() -> Self:
        """A log that keeps every line (up to `MAX_LINES`) for `lines`."""
        return Self(capturing=True)

    def say(self, level: LogLevel, message: String, fields: List[LogField]):
        """Says `message` at `level` with `fields` after it, in order."""
        ref cell = self._cell[]
        if not cell.capturing:
            return
        var line = level.name() + " " + message
        for i in range(len(fields)):
            line += " " + fields[i].name + "=" + fields[i].value
        cell.mutex.lock()
        if len(cell.lines) < MAX_LINES:
            cell.lines.append(line^)
        cell.mutex.unlock()

    def lines(self) -> List[String]:
        """The lines said so far, oldest first; empty for a silent log."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.lines.copy()
        cell.mutex.unlock()
        return out^
