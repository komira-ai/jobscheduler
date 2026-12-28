# =============================================================================
# error.mojo: what a call can fail with. Lambda's own text (`message`,
# `suggestion`) is never kept: it may echo the request, and the documentation
# says to match on `code`.
#
# The port of `error.rs` of the Rust crate js-provider-lambdalabs. An
# `ApiError` is one struct with a `kind` (Mojo has no enum with fields); the
# fields of the other kinds are empty. `retry_after_seconds` is whole seconds,
# not a duration.
# =============================================================================

# The longest code or request id kept, in characters.
comptime KEPT: Int = 80


def plain(text: String, max: Int) -> String:
    """`text` with every character that is not printable ASCII (a graphic
    character: `!` to `~`, so no space) dropped, cut to `max` characters."""
    var kept = List[UInt8]()
    for b in text.as_bytes():
        if len(kept) >= max:
            break
        if b >= 0x21 and b <= 0x7E:
            kept.append(b)
    return String(unsafe_from_utf8=Span(kept))


def cut(text: String, max: Int) -> String:
    """`text` cut to its first `max` characters (code points), for an error
    that quotes a parser."""
    var bytes = text.as_bytes()
    var seen = 0
    var end = len(bytes)
    for i in range(len(bytes)):
        if (bytes[i] & 0xC0) != 0x80:
            if seen == max:
                end = i
                break
            seen += 1
    return String(unsafe_from_utf8=bytes[0:end])


def _opt_str_eq(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both absent or both present and equal."""
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


def _opt_int_eq(a: Optional[Int], b: Optional[Int]) -> Bool:
    """Whether two optional numbers are both absent or both present and
    equal."""
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


struct ErrorCode(Copyable, Movable, Equatable, Writable):
    """An error `code` of the API: the documented ones by name, any other as
    text. Written as the code as Lambda spells it (`unparsed` when there was
    none)."""

    var _tag: Int
    var _text: String

    def __init__(out self, tag: Int, var text: String):
        self._tag = tag
        self._text = text^

    @staticmethod
    def InvalidApiKey() -> Self:
        """`global/invalid-api-key`: the key is invalid, expired or deleted
        (401)."""
        return Self(0, String())

    @staticmethod
    def Forbidden() -> Self:
        """`global/forbidden`: the key may not do this (403)."""
        return Self(1, String())

    @staticmethod
    def AccountInactive() -> Self:
        """`global/account-inactive`: the account is not verified or has no
        payment method."""
        return Self(2, String())

    @staticmethod
    def InvalidAddress() -> Self:
        """`global/invalid-address`: the billing address is invalid (403)."""
        return Self(3, String())

    @staticmethod
    def ObjectDoesNotExist() -> Self:
        """`global/object-does-not-exist`: the named instance, type, region
        or key does not exist. On a by-id read this is the one answer that
        means the instance is gone."""
        return Self(4, String())

    @staticmethod
    def NotFound() -> Self:
        """`global/not-found`: does not exist, or the caller may not see it.
        Not evidence of absence."""
        return Self(5, String())

    @staticmethod
    def RateLimited() -> Self:
        """`global/rate-limited` (429)."""
        return Self(6, String())

    @staticmethod
    def InternalError() -> Self:
        """`global/internal-error` (500)."""
        return Self(7, String())

    @staticmethod
    def InvalidParameters() -> Self:
        """`global/invalid-parameters` (400)."""
        return Self(8, String())

    @staticmethod
    def InsufficientCapacity() -> Self:
        """`instance-operations/launch/insufficient-capacity`."""
        return Self(9, String())

    @staticmethod
    def QuotaExceeded() -> Self:
        """`global/quota-exceeded`."""
        return Self(10, String())

    @staticmethod
    def FileSystemInWrongRegion() -> Self:
        """`instance-operations/launch/file-system-in-wrong-region`."""
        return Self(11, String())

    @staticmethod
    def Provider(var text: String) -> Self:
        """A `provider/...` code (an upstream failure, such as
        `provider/internal-unavailable`). It can be a gateway failure after
        the request landed, so it never reads as a definite refusal. `text` is
        kept as it is given: `parse` cuts it."""
        return Self(12, text^)

    @staticmethod
    def Other(var text: String) -> Self:
        """Any other code, kept as it is given: `parse` cuts it to printable
        ASCII and shortens it."""
        return Self(13, text^)

    @staticmethod
    def Unparsed() -> Self:
        """The answer carried no readable `error.code`."""
        return Self(14, String())

    @staticmethod
    def parse(text: String) -> Self:
        """The code a body carried, as one of the above. A code outside the
        table keeps its printable ASCII characters only and at most 80 of
        them."""
        var names = _names()
        for tag in range(12):
            if names[tag] == text:
                return Self(tag, String())
        if text.startswith("provider/"):
            return Self.Provider(plain(text, KEPT))
        return Self.Other(plain(text, KEPT))

    def as_str(self) -> String:
        """The code as Lambda spells it (`unparsed` when there was none)."""
        if self._tag < 12:
            return _names()[self._tag]
        if self._tag == 14:
            return "unparsed"
        return self._text

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        return self._tag < 12 or self._tag == 14 or self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the code as Lambda spells it."""
        writer.write(self.as_str())


def _names() -> List[String]:
    """The documented codes, in the order of the tags 0 to 11."""
    return [
        "global/invalid-api-key",
        "global/forbidden",
        "global/account-inactive",
        "global/invalid-address",
        "global/object-does-not-exist",
        "global/not-found",
        "global/rate-limited",
        "global/internal-error",
        "global/invalid-parameters",
        "instance-operations/launch/insufficient-capacity",
        "global/quota-exceeded",
        "instance-operations/launch/file-system-in-wrong-region",
    ]


struct ApiError(Copyable, Movable, Equatable, Writable):
    """Why a call failed. `kind` is one of `API`, `RATE_LIMITED`,
    `TRANSPORT`, `MALFORMED` and `INCOMPLETE`; a field that does not belong
    to the kind is empty. Written as the sentence of the kind, which holds no
    text of the API's."""

    # The kind of failure.
    var kind: Int
    # The HTTP status (`API`).
    var status: Int
    # The error `code` of the body (`API`).
    var code: ErrorCode
    # The `request_id` of the body, which support can find a call by (`API`,
    # `RATE_LIMITED`).
    var request_id: Optional[String]
    # The wait a `Retry-After` header of whole seconds asked for
    # (`RATE_LIMITED`).
    var retry_after_seconds: Optional[Int]
    # What went wrong (`TRANSPORT`, `MALFORMED`).
    var text: String

    # The API answered with an error status.
    comptime API: Int = 0
    # The API answered 429.
    comptime RATE_LIMITED: Int = 1
    # The API could not be reached, or the answer could not be read to its end
    # in time.
    comptime TRANSPORT: Int = 2
    # The API answered success with a body that is not what the documentation
    # says.
    comptime MALFORMED: Int = 3
    # A list answer said more pages follow, so what it holds is not
    # everything.
    comptime INCOMPLETE: Int = 4

    def __init__(
        out self,
        kind: Int,
        status: Int,
        var code: ErrorCode,
        var request_id: Optional[String],
        var retry_after_seconds: Optional[Int],
        var text: String,
    ):
        self.kind = kind
        self.status = status
        self.code = code^
        self.request_id = request_id^
        self.retry_after_seconds = retry_after_seconds^
        self.text = text^

    @staticmethod
    def Api(status: Int, var code: ErrorCode, var request_id: Optional[String]) -> Self:
        """The API answered `status` with the error `code`."""
        return Self(Self.API, status, code^, request_id^, Optional[Int](), String())

    @staticmethod
    def RateLimited(var retry_after: Optional[Int], var request_id: Optional[String]) -> Self:
        """The API answered 429, asking for `retry_after` whole seconds."""
        return Self(Self.RATE_LIMITED, 429, ErrorCode.RateLimited(), request_id^, retry_after^, String())

    @staticmethod
    def Transport(var text: String) -> Self:
        """The API could not be reached, or the answer could not be read."""
        return Self(Self.TRANSPORT, 0, ErrorCode.Unparsed(), Optional[String](), Optional[Int](), text^)

    @staticmethod
    def Malformed(var text: String) -> Self:
        """The API answered success with a body that cannot be read."""
        return Self(Self.MALFORMED, 0, ErrorCode.Unparsed(), Optional[String](), Optional[Int](), text^)

    @staticmethod
    def Incomplete() -> Self:
        """A list answer that carries a page token."""
        return Self(Self.INCOMPLETE, 0, ErrorCode.Unparsed(), Optional[String](), Optional[Int](), String())

    def is_absent(self) -> Bool:
        """Whether this is the API saying, for a read by id, that the instance
        does not exist: status 404 with `global/object-does-not-exist`.
        `global/not-found` may also mean "not permitted", and every other
        failure says nothing about the instance.

        Meaningful for `LambdaApi.get_instance` only: the same error from a
        list or the instance types would not mean that an instance is gone,
        and must not be read as such."""
        return self.kind == Self.API and self.status == 404 and self.code == ErrorCode.ObjectDoesNotExist()

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.API:
            return (
                self.status == other.status
                and self.code == other.code
                and _opt_str_eq(self.request_id, other.request_id)
            )
        if self.kind == Self.RATE_LIMITED:
            return _opt_int_eq(self.retry_after_seconds, other.retry_after_seconds) and _opt_str_eq(
                self.request_id, other.request_id
            )
        if self.kind == Self.INCOMPLETE:
            return True
        return self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the failure."""
        if self.kind == Self.API:
            writer.write("the API answered ", self.status, " ", self.code)
        elif self.kind == Self.RATE_LIMITED:
            writer.write("the API is rate limiting this client")
        elif self.kind == Self.TRANSPORT:
            writer.write("cannot talk to the API: ", self.text)
        elif self.kind == Self.MALFORMED:
            writer.write("the answer cannot be read: ", self.text)
        else:
            writer.write("the list answer is not complete: it carries a page token")
