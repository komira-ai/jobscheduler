# =============================================================================
# journal.mojo: the one handle the shell writes its log lines through.
#
# The Rust shell logs with `tracing` and its tests read the log through a captured
# writer. komira's `log` has one global engine, so the shell takes its lines
# through a `Journal`: the one of production writes each line through `log`, and a
# recording one also keeps each line (`WARN text`, `INFO text`, `DEBUG text`), so
# a test can read what the shell said word for word.
# =============================================================================

import log
from log import ArgStr
from std.memory import ArcPointer
from sync import SpinMutex


def _hex_digit(d: Int) -> UInt8:
    if d < 10:
        return UInt8(0x30 + d)
    return UInt8(0x57 + d)  # `a` is 0x61


def debug_text(text: String) -> String:
    """`text` in double quotes, escaped as Rust's `{:?}` of a `str` escapes it:
    `\\"`, `\\\\`, `\\n`, `\\r`, `\\t`, `\\0`, and `\\u{<hex>}` for any other ASCII
    control character. Characters beyond ASCII are copied."""
    var out = List[UInt8]()
    out.append(UInt8(ord('"')))
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var c = bytes[i]
        if c == UInt8(ord('"')) or c == UInt8(ord("\\")):
            out.append(UInt8(ord("\\")))
            out.append(c)
        elif c == UInt8(0x0A):
            out.extend(Span("\\n".as_bytes()))
        elif c == UInt8(0x0D):
            out.extend(Span("\\r".as_bytes()))
        elif c == UInt8(0x09):
            out.extend(Span("\\t".as_bytes()))
        elif c == UInt8(0):
            out.extend(Span("\\0".as_bytes()))
        elif c < UInt8(0x20) or c == UInt8(0x7F):
            out.extend(Span("\\u{".as_bytes()))
            var high = Int(c) >> 4
            if high > 0:
                out.append(_hex_digit(high))
            out.append(_hex_digit(Int(c) & 0xF))
            out.append(UInt8(ord("}")))
        else:
            out.append(c)
    out.append(UInt8(ord('"')))
    # Only ASCII bytes were added, and the other bytes of `text` copied in order,
    # so the UTF-8 stays well formed.
    return String(unsafe_from_utf8=Span(out))


struct _Lines(Movable):
    """The lines a recording journal keeps, under `mutex`."""

    var mutex: SpinMutex
    var lines: List[String]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.lines = List[String]()


struct Journal(Copyable, Movable):
    """Where the shell's log lines go. A copy is the same journal: a recording
    journal's copies share its lines."""

    var _kept: Optional[ArcPointer[_Lines]]

    def __init__(out self, *, copy: Self):
        """A handle on the same journal."""
        self._kept = copy._kept.copy()

    def __init__(out self):
        """The journal of production: each line goes to `log` and none is kept."""
        self._kept = None

    @staticmethod
    def to_log() -> Self:
        """The journal of production: each line goes to `log` and none is kept."""
        return Self()

    @staticmethod
    def recording() -> Self:
        """A journal that keeps each line as well as writing it."""
        var journal = Self()
        journal._kept = Optional[ArcPointer[_Lines]](ArcPointer[_Lines](_Lines()))
        return journal^

    def _keep(self, level: String, text: String):
        if not self._kept:
            return
        ref state = self._kept.value()[]
        state.mutex.lock()
        state.lines.append(level + " " + text)
        state.mutex.unlock()

    def warn(self, text: String):
        """Writes `text` as a warning."""
        self._keep("WARN", text)
        log.warn["{}", "js_scaler_shell"](ArgStr(text))

    def info(self, text: String):
        """Writes `text` as information."""
        self._keep("INFO", text)
        log.info["{}", "js_scaler_shell"](ArgStr(text))

    def debug(self, text: String):
        """Writes `text` as a debug line."""
        self._keep("DEBUG", text)
        log.debug["{}", "js_scaler_shell"](ArgStr(text))

    def lines(self) -> List[String]:
        """The lines kept so far, oldest first, each `LEVEL text`; none for a
        journal that writes to `log`."""
        if not self._kept:
            return List[String]()
        ref state = self._kept.value()[]
        state.mutex.lock()
        var out = state.lines.copy()
        state.mutex.unlock()
        return out^

    def contains(self, part: String) -> Bool:
        """Whether any kept line holds `part`."""
        for ref line in self.lines():
            if line.find(part).or_else(-1) >= 0:
                return True
        return False
