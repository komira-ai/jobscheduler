# =============================================================================
# error.mojo: why a call of the job service failed, said so that the caller
# knows whether the call may have taken effect.
#
# The port of `jobs/error.rs` of the Rust crate js-client. `JobError` is the
# Rust `JobError` and its `NotSent` in one struct with a kind: a flag that is
# unusable, a server that could not be reached, a token the server refused, a
# definite refusal, and a call that may have acted. The text never holds the
# token: `clean` drops control characters and writes `<token>` for the secret.
#
# komira's gRPC client reports a failure as text, so `classify_failure` reads
# that text: `[grpc:N] message` is a status the server (or the gRPC layer)
# answered after the request was written; a dial, TLS or setup failure was
# raised before the first byte of the request; any other `HttpError[...]` text
# comes after the write. The status table of `classify` is the Rust one.
# =============================================================================

comptime CODE_OK: Int = 0
"""The status OK."""
comptime CODE_CANCELLED: Int = 1
"""The status CANCELLED."""
comptime CODE_UNKNOWN: Int = 2
"""The status UNKNOWN."""
comptime CODE_INVALID_ARGUMENT: Int = 3
"""The status INVALID_ARGUMENT."""
comptime CODE_DEADLINE_EXCEEDED: Int = 4
"""The status DEADLINE_EXCEEDED."""
comptime CODE_NOT_FOUND: Int = 5
"""The status NOT_FOUND."""
comptime CODE_ALREADY_EXISTS: Int = 6
"""The status ALREADY_EXISTS."""
comptime CODE_PERMISSION_DENIED: Int = 7
"""The status PERMISSION_DENIED."""
comptime CODE_RESOURCE_EXHAUSTED: Int = 8
"""The status RESOURCE_EXHAUSTED."""
comptime CODE_FAILED_PRECONDITION: Int = 9
"""The status FAILED_PRECONDITION."""
comptime CODE_ABORTED: Int = 10
"""The status ABORTED."""
comptime CODE_OUT_OF_RANGE: Int = 11
"""The status OUT_OF_RANGE."""
comptime CODE_UNIMPLEMENTED: Int = 12
"""The status UNIMPLEMENTED."""
comptime CODE_INTERNAL: Int = 13
"""The status INTERNAL."""
comptime CODE_UNAVAILABLE: Int = 14
"""The status UNAVAILABLE."""
comptime CODE_DATA_LOSS: Int = 15
"""The status DATA_LOSS."""
comptime CODE_UNAUTHENTICATED: Int = 16
"""The status UNAUTHENTICATED."""


def code_name(code: Int) -> String:
    """The name of gRPC status `code` in kebab case, as the Rust client
    writes tonic's `Code`: `failed-precondition`, `not-found`. A number that
    is no status reads as `unknown`."""
    if code == CODE_OK:
        return String("ok")
    if code == CODE_CANCELLED:
        return String("cancelled")
    if code == CODE_INVALID_ARGUMENT:
        return String("invalid-argument")
    if code == CODE_DEADLINE_EXCEEDED:
        return String("deadline-exceeded")
    if code == CODE_NOT_FOUND:
        return String("not-found")
    if code == CODE_ALREADY_EXISTS:
        return String("already-exists")
    if code == CODE_PERMISSION_DENIED:
        return String("permission-denied")
    if code == CODE_RESOURCE_EXHAUSTED:
        return String("resource-exhausted")
    if code == CODE_FAILED_PRECONDITION:
        return String("failed-precondition")
    if code == CODE_ABORTED:
        return String("aborted")
    if code == CODE_OUT_OF_RANGE:
        return String("out-of-range")
    if code == CODE_UNIMPLEMENTED:
        return String("unimplemented")
    if code == CODE_INTERNAL:
        return String("internal")
    if code == CODE_UNAVAILABLE:
        return String("unavailable")
    if code == CODE_DATA_LOSS:
        return String("data-loss")
    if code == CODE_UNAUTHENTICATED:
        return String("unauthenticated")
    return String("unknown")


struct JobError(Copyable, Movable, Writable):
    """A failed call, in one of five kinds. `may_have_acted` is the one
    question a caller asks before it tries a call again; `again` says whether
    a loop may send the same request once more. `message` is the text the
    Rust client prints; it never holds the token. It writes `message`.

    `FLAG`: a flag, or a file it names, is unusable (`flag` names it, `text`
    says why). `UNREACHED`: the connection or the TLS handshake failed before
    the request was written (`text`). `TOKEN`: the server answered
    UNAUTHENTICATED or PERMISSION_DENIED (`code`). `REJECTED`: the server
    answered a definite status (`code`, and the `text` that is its reason).
    `MAY_HAVE_ACTED`: the request was written and no definite answer was read
    (`text`)."""

    comptime FLAG: Int = 1
    comptime UNREACHED: Int = 2
    comptime TOKEN: Int = 3
    comptime REJECTED: Int = 4
    comptime MAY_HAVE_ACTED: Int = 5

    var kind: Int
    var flag: String
    var text: String
    var code: Int

    def __init__(out self, kind: Int, flag: String, text: String, code: Int):
        self.kind = kind
        self.flag = flag.copy()
        self.text = text.copy()
        self.code = code

    @staticmethod
    def flag_error(flag: String, why: String) -> Self:
        """A flag, or a file it names, is unusable: `<flag>: <why>`."""
        return Self(Self.FLAG, flag, why, -1)

    @staticmethod
    def unreached(text: String) -> Self:
        """Nothing was written: the connection or handshake failed."""
        return Self(Self.UNREACHED, String(""), text, -1)

    @staticmethod
    def token(code: Int) -> Self:
        """The server refused the token with status `code`."""
        return Self(Self.TOKEN, String(""), String(""), code)

    @staticmethod
    def rejected(code: Int, reason: String) -> Self:
        """The server answered status `code` for `reason`."""
        return Self(Self.REJECTED, String(""), reason, code)

    @staticmethod
    def may_have_acted_error(text: String) -> Self:
        """The request was written and no definite answer was read."""
        return Self(Self.MAY_HAVE_ACTED, String(""), text, -1)

    def message(self) -> String:
        """The text of the error, as the Rust `Display` writes it:
        `<flag>: <why>`, the unreached text, `the server refused the token
        (<code>)`, `<reason> (<code>)` or the lost-answer text."""
        if self.kind == Self.FLAG:
            return self.flag + ": " + self.text
        if self.kind == Self.TOKEN:
            return "the server refused the token (" + code_name(self.code) + ")"
        if self.kind == Self.REJECTED:
            return self.text + " (" + code_name(self.code) + ")"
        return self.text.copy()

    def may_have_acted(self) -> Bool:
        """Whether the call may have taken effect: the request was written
        and no definite answer was read."""
        return self.kind == Self.MAY_HAVE_ACTED

    def again(self) -> Bool:
        """Whether a call that failed so is worth another try of the same
        request: its answer was lost, or its connection failed before it was
        written."""
        return self.kind == Self.MAY_HAVE_ACTED or self.kind == Self.UNREACHED

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message())


def clean(text: String, secret: String) -> String:
    """What a server sent, fit to keep in an error: without its control
    characters (Unicode category Cc: U+0000 to U+001F and U+007F to U+009F)
    and with every occurrence of `secret` written `<token>`. An empty
    `secret` replaces nothing."""
    var bytes = text.as_bytes()
    var kept = List[UInt8]()
    var i = 0
    while i < len(bytes):
        var c = bytes[i]
        if c < UInt8(0x20) or c == UInt8(0x7F):
            i += 1
        elif c == UInt8(0xC2) and i + 1 < len(bytes) and bytes[i + 1] >= UInt8(0x80) and bytes[i + 1] <= UInt8(0x9F):
            i += 2
        else:
            kept.append(c)
            i += 1
    var printable = String(unsafe_from_utf8=Span(kept))
    if secret.byte_length() == 0:
        return printable^
    return printable.replace(secret, "<token>")


def classify(
    base: String, secret: String, written: Bool, code: Int, message: String
) -> JobError:
    """The kind of failure status `code` with `message` is, for a call to
    `base` whose request was `written` (its first byte handed to the
    connection) or not. A token refusal is `TOKEN` either way; before the
    write every other status is `UNREACHED`; after it UNKNOWN, INTERNAL,
    UNAVAILABLE, DEADLINE_EXCEEDED, CANCELLED and DATA_LOSS are
    `MAY_HAVE_ACTED` and every other code is `REJECTED` with the cleaned
    message as its reason."""
    var said = clean(message, secret)
    if code == CODE_UNAUTHENTICATED or code == CODE_PERMISSION_DENIED:
        return JobError.token(code)
    if not written:
        return JobError.unreached("cannot reach " + base + ": " + said)
    if (
        code == CODE_UNKNOWN
        or code == CODE_INTERNAL
        or code == CODE_UNAVAILABLE
        or code == CODE_DEADLINE_EXCEEDED
        or code == CODE_CANCELLED
        or code == CODE_DATA_LOSS
    ):
        return JobError.may_have_acted_error(
            "no answer from " + base + " after the request was sent: " + said
        )
    return JobError.rejected(code, said)


def timed_out(base: String, written: Bool, seconds: Int) -> JobError:
    """The failure of a call that got no complete answer within `seconds`:
    before the request was written nothing reached the server; after it, the
    call may have taken effect."""
    if written:
        return JobError.may_have_acted_error(
            "no answer from " + base + " within " + String(seconds) + "s after the request was sent"
        )
    return JobError.unreached(
        "cannot reach " + base + " within " + String(seconds) + "s"
    )


def _status_prefix_end(text: String) -> Int:
    """The byte offset just past the `] ` of a leading `[grpc:<digits>]`
    anchor, or -1 when `text` does not start with one."""
    var bytes = text.as_bytes()
    var anchor = String("[grpc:").as_bytes()
    if len(bytes) < len(anchor):
        return -1
    for i in range(len(anchor)):
        if bytes[i] != anchor[i]:
            return -1
    var i = len(anchor)
    var digits = 0
    while i < len(bytes) and bytes[i] >= UInt8(ord("0")) and bytes[i] <= UInt8(ord("9")):
        i += 1
        digits += 1
    if digits == 0 or i >= len(bytes) or bytes[i] != UInt8(ord("]")):
        return -1
    i += 1
    if i < len(bytes) and bytes[i] == UInt8(ord(" ")):
        i += 1
    return i


def _status_code(text: String) -> Int:
    """The number of a leading `[grpc:<digits>]` anchor of `text`, or the
    UNKNOWN code for one that does not fit a status."""
    var bytes = text.as_bytes()
    var i = 6  # past `[grpc:`
    var code = 0
    while bytes[i] != UInt8(ord("]")):
        code = code * 10 + Int(bytes[i]) - ord("0")
        if code > CODE_UNAUTHENTICATED:
            return CODE_UNKNOWN
        i += 1
    return code


def _holds(text: String, part: String) -> Bool:
    return text.find(part).or_else(-1) >= 0


def _before_the_write(text: String) -> Bool:
    """Whether komira's text names a failure that happens before any byte of
    the request is written: a name that does not resolve, a TCP connection
    that fails, a TLS handshake or its setup, a trust file, or a URL the
    client refuses."""
    return (
        _holds(text, "TcpStream.connect")
        or _holds(text, "TlsConnector")
        or _holds(text, "ClientTlsConnector")
        or text.startswith("dns:")
        or text.startswith("TlsTrust:")
        or text.startswith("HttpError[URL_INVALID]")
    )


def classify_failure(
    base: String, secret: String, limit_seconds: Int, text: String
) -> JobError:
    """The kind of failure the text `text` of komira's gRPC client is, for a
    call to `base` limited to `limit_seconds`. A `[grpc:N] message` text is a
    status after the write (`classify`); a dial, TLS or setup failure is
    `UNREACHED` as `cannot reach <base>: <text>`; a timeout of the request is
    `no answer from <base> within <N>s after the request was sent`; any other
    text is a lost answer after the write. Control characters and `secret`
    are removed from every text."""
    var at = _status_prefix_end(text)
    if at >= 0:
        var message = String(text[byte=at:])
        return classify(base, secret, True, _status_code(text), message)
    if _before_the_write(text):
        return classify(base, secret, False, CODE_UNAVAILABLE, text)
    if text.startswith("HttpError[TIMEOUT]"):
        return timed_out(base, True, limit_seconds)
    return classify(base, secret, True, CODE_UNKNOWN, text)
