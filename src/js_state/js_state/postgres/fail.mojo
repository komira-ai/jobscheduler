# =============================================================================
# fail.mojo: how an error of the Postgres client is read and told.
#
# The port of `Fail` and `describe` of crates/js-state/src/postgres/mod.rs and
# of `connection_lost` (with its ENDED list) of conn.rs, and of the Rust
# `Debug` text of a `Duration` the pool's busy sentence uses.
#
# Differences from the Rust code:
# - komira's client raises `Error(String)`, not a typed error with a SQLSTATE:
#   a server's ErrorResponse reads `PgError[<SEVERITY> <SQLSTATE>]: <message>`
#   (and ` (detail: <detail>)` when the server sent one), a transport failure
#   `PgError[transport]: <message>`, and any other failure is free text. So
#   `server_error` reads those texts, and a text that is not the server's is
#   told verbatim by `describe` (Rust's `{err}: {source}` has no counterpart).
# - Rust asks the error for `is_closed()` and an I/O cause; here the caller
#   passes whether the client's connection is now closed, and a text that is
#   not a server's counts as a lost connection (a transport failure, a closed
#   connection, a socket failure).
# - `Fail.Tls` carries the text of a TLS failure of komira's client in place of
#   the typed `TlsError`.
# =============================================================================

from ..types import StoreError

# The kinds of a `Fail`.
comptime _PG: UInt8 = 0
comptime _REFUSED: UInt8 = 1
comptime _TLS: UInt8 = 2
comptime _BUSY: UInt8 = 3

comptime _PREFIX = "PgError["


struct ServerError(Copyable, Movable, Equatable, Writable):
    """What a server's ErrorResponse said: the severity (`ERROR`, `FATAL`),
    the SQLSTATE and the message. The detail is dropped."""

    var severity: String
    var code: String
    var message: String

    def __init__(
        out self,
        var severity: String,
        var code: String,
        var message: String,
    ):
        self.severity = severity^
        self.code = code^
        self.message = message^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.severity == other.severity
            and self.code == other.code
            and self.message == other.message
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `SEVERITY: message (SQLSTATE code)`."""
        writer.write(
            self.severity, ": ", self.message, " (SQLSTATE ", self.code, ")"
        )


def _sub(text: String, start: Int, stop: Int) -> String:
    """The bytes of `text` from `start` to `stop`, both at a character
    boundary."""
    return String(text[byte=start:stop])


def _find_byte(text: String, byte: UInt8, start: Int) -> Int:
    """The index of the first `byte` of `text` at or after `start`, -1 when
    there is none."""
    var b = text.as_bytes()
    for i in range(start, len(b)):
        if b[i] == byte:
            return i
    return -1


def _rfind(text: String, pattern: String) -> Int:
    """The index of the last place `pattern` occurs in `text`, -1 when it does
    not."""
    var b = text.as_bytes()
    var p = pattern.as_bytes()
    var i = len(b) - len(p)
    while i >= 0:
        var same = True
        for k in range(len(p)):
            if b[i + k] != p[k]:
                same = False
                break
        if same:
            return i
        i -= 1
    return -1


def server_error(text: String) -> Optional[ServerError]:
    """Reads the text of a server's ErrorResponse as komira raises it
    (`PgError[<SEVERITY> <SQLSTATE>]: <message>`, with ` (detail: ...)` after
    the message when there is a detail) into its three parts. `None` for a
    transport failure, a free text and an empty text."""
    if not text.startswith(_PREFIX):
        return None
    var n = len(text.as_bytes())
    var start = len(_PREFIX.as_bytes())
    var close = _find_byte(text, UInt8(ord("]")), start)
    if close < 0:
        return None
    var b = text.as_bytes()
    if close + 1 >= n or b[close + 1] != UInt8(ord(":")):
        return None
    if close + 2 < n and b[close + 2] != UInt8(ord(" ")):
        return None
    var inner = _sub(text, start, close)
    if inner == "transport":
        return None
    var space = _find_byte(inner, UInt8(ord(" ")), 0)
    var inner_len = len(inner.as_bytes())
    if space <= 0 or space >= inner_len - 1:
        return None
    var message = String()
    if close + 3 <= n:
        message = _sub(text, close + 3, n)
    var detail = _rfind(message, " (detail: ")
    if detail >= 0 and message.endswith(")"):
        message = _sub(message, 0, detail)
    return Optional[ServerError](
        ServerError(
            _sub(inner, 0, space), _sub(inner, space + 1, inner_len), message^
        )
    )


def describe(text: String) -> String:
    """What the server said, as `SEVERITY: message (SQLSTATE code)`, which
    komira's text leaves less plain; any other error's text as it is."""
    var parsed = server_error(text)
    if parsed:
        return String(parsed.value())
    return text.copy()


def _ended(code: String) -> Bool:
    """Whether `code` is one of the codes outside class 08 for a session the
    server ended: admin shutdown, crash shutdown, cannot connect now, idle in
    transaction timeout, idle session timeout."""
    return (
        code == "57P01"
        or code == "57P02"
        or code == "57P03"
        or code == "25P03"
        or code == "57P05"
    )


def _is_lost(text: String, closed: Bool) -> Bool:
    """The test of `connection_lost`."""
    var parsed = server_error(text)
    if not parsed:
        return True
    var code = parsed.value().code.copy()
    return closed or code.startswith("08") or _ended(code)


def _is_retryable(text: String) -> Bool:
    """The test of `retryable`."""
    var parsed = server_error(text)
    if not parsed:
        return False
    var code = parsed.value().code.copy()
    return code == "40001" or code == "40P01"


def connection_lost(text: String, closed: Bool) -> Bool:
    """Whether the error `text` means the connection is gone, so the call can
    be run again on a new one: the client found it closed (`closed`), the
    network failed under it (a text that is not a server's), or the server
    ended the session (class 08, an administrator's or a crash's shutdown, an
    idle timeout). A statement the server refused (a syntax error, a lock wait
    or a statement timed out, a serialization failure) leaves the connection
    as it was and is not one."""
    return _is_lost(text, closed)


def retryable(text: String) -> Bool:
    """Whether the error `text` is a transaction the server rolled back for a
    reason that running it again cures: SQLSTATE 40001 (serialization failure)
    or 40P01 (deadlock detected), and no other."""
    return _is_retryable(text)


def duration_text(ns: UInt64) -> String:
    """`ns` nanoseconds as Rust's `{:?}` writes a `Duration`: the shortest
    exact decimal in `s`, `ms`, `µs` or `ns` (`0ns`, `999ns`, `1.5µs`,
    `200ms`, `10s`, `1.000000001s`)."""
    var unit = UInt64(1)
    var width = 0
    var name = String("ns")
    if ns >= 1_000_000_000:
        unit = 1_000_000_000
        width = 9
        name = String("s")
    elif ns >= 1_000_000:
        unit = 1_000_000
        width = 6
        name = String("ms")
    elif ns >= 1_000:
        unit = 1_000
        width = 3
        name = String("µs")
    var whole = ns // unit
    var fraction = ns % unit
    var out = String(whole)
    if fraction > 0:
        var digits = String(fraction)
        var pad = width - len(digits.as_bytes())
        var text = String("0") * pad + digits
        var keep = len(text.as_bytes())
        var tb = text.as_bytes()
        while keep > 0 and tb[keep - 1] == UInt8(ord("0")):
            keep -= 1
        out += "." + _sub(text, 0, keep)
    return out + name


struct Fail(Copyable, Movable, Writable):
    """A failure inside the store, before it is reported as a `StoreError`:
    an error of the client (`Fail.pg`), a refusal the store made itself
    (`Fail.refused`), a TLS failure (`Fail.tls`), or a pool that gave no
    connection in time (`Fail.busy`)."""

    var kind: UInt8
    var text: String
    var closed: Bool

    def __init__(out self, kind: UInt8, var text: String, closed: Bool):
        self.kind = kind
        self.text = text^
        self.closed = closed

    @staticmethod
    def pg(text: String, closed: Bool) -> Fail:
        """An error of the client with its text; `closed` says whether the
        client's connection is now closed."""
        return Fail(_PG, text.copy(), closed)

    @staticmethod
    def refused(why: String) -> Fail:
        """The store refused something itself, in these words."""
        return Fail(_REFUSED, why.copy(), False)

    @staticmethod
    def tls(why: String) -> Fail:
        """The TLS the configuration asks for could not be had."""
        return Fail(_TLS, why.copy(), False)

    @staticmethod
    def busy(why: String) -> Fail:
        """No connection of the pool came free in time; `why` says so."""
        return Fail(_BUSY, why.copy(), False)

    def retryable(self) -> Bool:
        """Whether this is a transaction the server rolled back for a reason
        that running it again cures (SQLSTATE 40001 or 40P01)."""
        return self.kind == _PG and _is_retryable(self.text)

    def lost(self) -> Bool:
        """Whether the connection was gone: the call can be run again on a
        new one."""
        return self.kind == _PG and _is_lost(self.text, self.closed)

    def _into(self, call: Bool) -> StoreError:
        """The failure as a `StoreError`; a lost connection is `disconnected`
        when `call` (a call on an open store), `failed` otherwise."""
        if self.kind == _PG:
            var said = describe(self.text)
            if call and self.lost():
                return StoreError.disconnected(said)
            var parsed = server_error(self.text)
            if parsed:
                var code = parsed.value().code.copy()
                # A statement the server ended at its time limit, or that gave
                # up waiting for a lock: the store is busy, the transaction
                # rolled back.
                if code == "57014" or code == "55P03":
                    return StoreError.unavailable(said)
            return StoreError.failed(said)
        if self.kind == _BUSY:
            return StoreError.unavailable(self.text)
        return StoreError.failed(self.text)

    def into_store(self) -> StoreError:
        """The failure of a call on an open store: a connection that was gone
        is `disconnected`."""
        return self._into(True)

    def into_failed(self) -> StoreError:
        """The failure to open a store, or of a call outside one: every
        failure but a busy pool and a statement past its time limit is
        `failed`."""
        return self._into(False)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the description of the failure."""
        if self.kind == _PG:
            writer.write(describe(self.text))
        else:
            writer.write(self.text)
