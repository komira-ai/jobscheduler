# =============================================================================
# error.mojo: how a call to a remote API failed and why a network mode could
# not do what the service asked.
#
# The port of the error types of `mod.rs` of `crates/js-lease-server/src/
# network`. Mojo has no enum with fields, so each type is one struct with a
# `kind`; a field that does not belong to the kind is empty. No kind holds the
# body of an answer, which can echo a secret, and no text holds a secret.
# =============================================================================


struct ApiFailure(Copyable, Movable, Equatable, Writable):
    """How a call to a remote API failed. `kind` is one of `TRANSPORT`,
    `REJECTED`, `UNAVAILABLE`, `UNEXPECTED` and `MALFORMED`. Written as the
    sentence of the kind."""

    # The kind of failure.
    var kind: Int
    # What went wrong (`TRANSPORT`).
    var text: String
    # The HTTP status (`REJECTED`, `UNAVAILABLE`, `UNEXPECTED`).
    var status: Int

    # The request did not complete: it could not be made, timed out, or the
    # answer was longer than the limit.
    comptime TRANSPORT: Int = 0
    # The server refused the request (status 400 to 499).
    comptime REJECTED: Int = 1
    # The server failed (status 500 to 599).
    comptime UNAVAILABLE: Int = 2
    # The server answered a status that is neither a success nor an error
    # class.
    comptime UNEXPECTED: Int = 3
    # The answer was a success but did not say what it must.
    comptime MALFORMED: Int = 4

    def __init__(out self, kind: Int, var text: String, status: Int):
        self.kind = kind
        self.text = text^
        self.status = status

    @staticmethod
    def transport(var text: String) -> Self:
        """The request did not complete, for the reason `text`."""
        return Self(Self.TRANSPORT, text^, 0)

    @staticmethod
    def rejected(status: Int) -> Self:
        """The server refused the request with `status`."""
        return Self(Self.REJECTED, String(), status)

    @staticmethod
    def unavailable(status: Int) -> Self:
        """The server failed with `status`."""
        return Self(Self.UNAVAILABLE, String(), status)

    @staticmethod
    def unexpected(status: Int) -> Self:
        """The server answered `status`, which is neither a success nor an
        error class."""
        return Self(Self.UNEXPECTED, String(), status)

    @staticmethod
    def malformed() -> Self:
        """A success answer that did not say what it must."""
        return Self(Self.MALFORMED, String(), 0)

    def transient(self) -> Bool:
        """Whether the same call may succeed if made again: a transport
        failure or a server error."""
        return self.kind == Self.TRANSPORT or self.kind == Self.UNAVAILABLE

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.status == other.status
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the kind."""
        if self.kind == Self.TRANSPORT:
            writer.write("the request failed: ", self.text)
        elif self.kind == Self.REJECTED:
            writer.write("refused with status ", self.status)
        elif self.kind == Self.UNAVAILABLE:
            writer.write("server error, status ", self.status)
        elif self.kind == Self.UNEXPECTED:
            writer.write("unexpected status ", self.status)
        else:
            writer.write("the answer is malformed")


def _fraction(whole: UInt64, rest: UInt64, unit: UInt64, suffix: String) -> String:
    """`whole` and the `rest` of a unit of `unit` parts as a decimal with no
    trailing zero, then `suffix`."""
    var out = String(whole)
    if rest > 0:
        var digits = String()
        var scale = unit // 10
        var left = rest
        while left > 0 and scale > 0:
            digits += String(left // scale)
            left = left % scale
            scale = scale // 10
        out += "." + digits
    return out + suffix


def duration_debug(ns: UInt64) -> String:
    """`ns` nanoseconds as Rust's `Debug` writes a `Duration`: in seconds
    when there is a whole second, else in milliseconds, microseconds or
    nanoseconds, with a fraction only when the value has one."""
    var secs = ns // 1_000_000_000
    var nanos = ns % 1_000_000_000
    if secs > 0:
        return _fraction(secs, nanos, 1_000_000_000, "s")
    if nanos >= 1_000_000:
        return _fraction(nanos // 1_000_000, nanos % 1_000_000, 1_000_000, "ms")
    if nanos >= 1_000:
        return _fraction(nanos // 1_000, nanos % 1_000, 1_000, "µs")
    return String(nanos, "ns")


struct NetworkError(Copyable, Movable, Equatable, Writable):
    """Why a network mode could not do what the service asked. `kind` is one
    of `MISCONFIGURED`, `CLIENT_FILE`, `CREDENTIALS`, `KEY_MINT`,
    `DEVICE_DELETE` and `KEY_LIFETIME`. The text of none holds a secret."""

    # The kind of error.
    var kind: Int
    # What is wrong (`MISCONFIGURED`, `CLIENT_FILE`).
    var text: String
    # The failure of the call (`CREDENTIALS`, `KEY_MINT`, `DEVICE_DELETE`).
    var failure: ApiFailure
    # The key lifetime asked for, in nanoseconds (`KEY_LIFETIME`).
    var asked_ns: UInt64
    # The longest key lifetime allowed, in seconds (`KEY_LIFETIME`).
    var max_secs: UInt64

    # The mode's settings are unusable.
    comptime MISCONFIGURED: Int = 0
    # The OAuth client file is unusable.
    comptime CLIENT_FILE: Int = 1
    # The OAuth client could not be exchanged for an access token.
    comptime CREDENTIALS: Int = 2
    # An auth key could not be minted.
    comptime KEY_MINT: Int = 3
    # A device could not be deleted.
    comptime DEVICE_DELETE: Int = 4
    # The key lifetime asked for is zero or over the limit.
    comptime KEY_LIFETIME: Int = 5

    def __init__(
        out self,
        kind: Int,
        var text: String,
        var failure: ApiFailure,
        asked_ns: UInt64,
        max_secs: UInt64,
    ):
        self.kind = kind
        self.text = text^
        self.failure = failure^
        self.asked_ns = asked_ns
        self.max_secs = max_secs

    @staticmethod
    def misconfigured(var text: String) -> Self:
        """The mode's settings are unusable, for the reason `text`."""
        return Self(Self.MISCONFIGURED, text^, ApiFailure.malformed(), 0, 0)

    @staticmethod
    def client_file(var text: String) -> Self:
        """The OAuth client file is unusable, for the reason `text`."""
        return Self(Self.CLIENT_FILE, text^, ApiFailure.malformed(), 0, 0)

    @staticmethod
    def credentials(var failure: ApiFailure) -> Self:
        """The client could not be exchanged for an access token."""
        return Self(Self.CREDENTIALS, String(), failure^, 0, 0)

    @staticmethod
    def key_mint(var failure: ApiFailure) -> Self:
        """An auth key could not be minted."""
        return Self(Self.KEY_MINT, String(), failure^, 0, 0)

    @staticmethod
    def device_delete(var failure: ApiFailure) -> Self:
        """A device could not be deleted."""
        return Self(Self.DEVICE_DELETE, String(), failure^, 0, 0)

    @staticmethod
    def key_lifetime(asked_ns: UInt64, max_secs: UInt64) -> Self:
        """A key lifetime of `asked_ns` nanoseconds was asked for; the longest
        allowed is `max_secs` seconds."""
        return Self(
            Self.KEY_LIFETIME, String(), ApiFailure.malformed(), asked_ns, max_secs
        )

    def transient(self) -> Bool:
        """Whether making the same call again may succeed: only a failure of
        a call that is itself transient."""
        if (
            self.kind == Self.CREDENTIALS
            or self.kind == Self.KEY_MINT
            or self.kind == Self.DEVICE_DELETE
        ):
            return self.failure.transient()
        return False

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.failure == other.failure
            and self.asked_ns == other.asked_ns
            and self.max_secs == other.max_secs
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `network:` and the step that failed, then what is wrong."""
        if self.kind == Self.MISCONFIGURED:
            writer.write("network: ", self.text)
        elif self.kind == Self.CLIENT_FILE:
            writer.write("network: oauth client file: ", self.text)
        elif self.kind == Self.CREDENTIALS:
            writer.write("network: credentials failed: ", self.failure)
        elif self.kind == Self.KEY_MINT:
            writer.write("network: key mint failed: ", self.failure)
        elif self.kind == Self.DEVICE_DELETE:
            writer.write("network: device delete failed: ", self.failure)
        else:
            writer.write(
                "network: a key may be valid for 1 to ",
                self.max_secs,
                " seconds, not ",
                duration_debug(self.asked_ns),
            )
