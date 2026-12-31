# =============================================================================
# error.mojo: what a call or the settings can fail with. A call's error is
# matched on the reason the cloud's error answer gives, never on its message
# text, which is never kept: it may echo the request.
#
# The port of `error.rs` of the Rust crate js-provider-gce. An `ApiError` is
# one struct with a `kind` (Mojo has no enum with fields); a field that does
# not belong to the kind is empty. A `SettingsError` is one struct whose
# static constructors carry the Rust variant names.
# =============================================================================

from js_types._debug import debug_quoted

from .method import Method

# The longest reason kept, in characters.
comptime KEPT: Int = 80


struct ErrorReason(Copyable, Movable, Equatable, Writable):
    """An error reason as the cloud's error answer gives it
    (`rateLimitExceeded`): printable ASCII characters only (no space) and at
    most 80 of them. Written as its text."""

    var _text: String

    def __init__(out self, *, _kept: String):
        self._text = _kept

    @staticmethod
    def new(reason: String) -> Self:
        """The reason `reason`, with every character that is not printable
        ASCII (a space, a control character, anything beyond ASCII) dropped,
        and cut to 80 characters."""
        var kept = List[UInt8]()
        for b in reason.as_bytes():
            if len(kept) >= KEPT:
                break
            if b >= 0x21 and b <= 0x7E:
                kept.append(b)
        return Self(_kept=String(unsafe_from_utf8=Span(kept)))

    def as_str(self) -> String:
        """The reason as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason's text."""
        writer.write(self._text)


def _is_throttled(reason: String) -> Bool:
    """The reasons that ask the caller to slow down: `rateLimitExceeded` (the
    Compute Engine API's rate quotas answer 403 with it) and
    `RATE_LIMIT_EXCEEDED` (Cloud Quotas)."""
    return reason == "rateLimitExceeded" or reason == "RATE_LIMIT_EXCEEDED"


def _is_denied(reason: String) -> Bool:
    """The reasons that say the credential may not make the call: `forbidden`,
    `PERMISSION_DENIED` (the canonical code the Cloud Billing API answers
    with), and the two of a credential the cloud does not accept (HTTP 401):
    `authError` and `UNAUTHENTICATED`."""
    return (
        reason == "forbidden"
        or reason == "PERMISSION_DENIED"
        or reason == "authError"
        or reason == "UNAUTHENTICATED"
    )


struct ApiError(Copyable, Movable, Equatable, Writable):
    """Why a call failed; a failure is never an empty answer. `kind` is one of
    the constants below; `reason` is set for `THROTTLED`, `DENIED` and
    `REFUSED`, `text` for `TRANSPORT` and `UNREADABLE`. Written as the sentence
    of the kind."""

    # The kind of failure.
    var kind: Int
    # The cloud's error reason (`THROTTLED`, `DENIED`, `REFUSED`).
    var _reason: Optional[ErrorReason]
    # The client's own words (`TRANSPORT`, `UNREADABLE`).
    var text: String

    # The cloud asked the caller to slow down.
    comptime THROTTLED: Int = 0
    # The credential may not make the call.
    comptime DENIED: Int = 1
    # The cloud answered with another error reason.
    comptime REFUSED: Int = 2
    # The cloud could not be reached, or its answer could not be read to its
    # end. The text is the client's own words, never the cloud's.
    comptime TRANSPORT: Int = 3
    # The answer was not what the documentation says, or a value in it could
    # not be read.
    comptime UNREADABLE: Int = 4
    # A list answer could not be had whole.
    comptime INCOMPLETE: Int = 5
    # No answer came within the client's time limit. The call may have taken
    # effect.
    comptime TIMEOUT: Int = 6
    # The client has no credential to call with. Nothing was sent.
    comptime NO_CREDENTIAL: Int = 7

    def __init__(out self, kind: Int, var reason: Optional[ErrorReason], var text: String):
        self.kind = kind
        self._reason = reason^
        self.text = text^

    @staticmethod
    def Throttled(var reason: ErrorReason) -> Self:
        """The cloud asked the caller to slow down."""
        return Self(Self.THROTTLED, Optional[ErrorReason](reason^), String())

    @staticmethod
    def Denied(var reason: ErrorReason) -> Self:
        """The credential may not make the call."""
        return Self(Self.DENIED, Optional[ErrorReason](reason^), String())

    @staticmethod
    def Refused(var reason: ErrorReason) -> Self:
        """The cloud answered with another error reason."""
        return Self(Self.REFUSED, Optional[ErrorReason](reason^), String())

    @staticmethod
    def Transport(var text: String) -> Self:
        """The cloud could not be reached, or its answer could not be read to
        its end."""
        return Self(Self.TRANSPORT, Optional[ErrorReason](), text^)

    @staticmethod
    def Unreadable(var text: String) -> Self:
        """The answer was not what the documentation says, or a value in it
        could not be read; `text` says what, in this package's words."""
        return Self(Self.UNREADABLE, Optional[ErrorReason](), text^)

    @staticmethod
    def Incomplete() -> Self:
        """A list answer could not be had whole: a page walk that ended early,
        or an aggregated list that named a scope it could not reach."""
        return Self(Self.INCOMPLETE, Optional[ErrorReason](), String())

    @staticmethod
    def Timeout() -> Self:
        """No answer came within the client's time limit."""
        return Self(Self.TIMEOUT, Optional[ErrorReason](), String())

    @staticmethod
    def NoCredential() -> Self:
        """The client has no credential to call with."""
        return Self(Self.NO_CREDENTIAL, Optional[ErrorReason](), String())

    @staticmethod
    def answered(reason: String) -> Self:
        """The error of an answer that carried the error reason `reason`:
        `THROTTLED` or `DENIED` for the reasons documented as such, else
        `REFUSED`. The reason is kept as `ErrorReason.new` keeps it."""
        var kept = ErrorReason.new(reason)
        var text = kept.as_str()
        if _is_throttled(text):
            return Self.Throttled(kept^)
        if _is_denied(text):
            return Self.Denied(kept^)
        return Self.Refused(kept^)

    def reason(self) -> Optional[ErrorReason]:
        """The cloud's error reason, for an error that carries one."""
        return self._reason.copy()

    def _says(self, word: String) -> Bool:
        """Whether this error carries the reason `word`."""
        if not self._reason:
            return False
        return self._reason.value().as_str() == word

    def is_not_found(self) -> Bool:
        """Whether the cloud said the resource asked for does not exist (the
        reason `notFound`). Nothing else is evidence of that: a failed or
        timed-out call is not."""
        return self._says("notFound")

    def is_already_exists(self) -> Bool:
        """Whether the cloud said a resource of that name exists already (the
        reason `alreadyExists`)."""
        return self._says("alreadyExists")

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.TRANSPORT or self.kind == Self.UNREADABLE:
            return self.text == other.text
        if self.kind <= Self.REFUSED:
            return self._reason.value() == other._reason.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the kind, with the reason or the text where
        it carries one."""
        if self.kind == Self.THROTTLED:
            writer.write("throttled (", self._reason.value(), ")")
        elif self.kind == Self.DENIED:
            writer.write("denied (", self._reason.value(), ")")
        elif self.kind == Self.REFUSED:
            writer.write("refused (", self._reason.value(), ")")
        elif self.kind == Self.TRANSPORT:
            writer.write("cannot talk to the cloud: ", self.text)
        elif self.kind == Self.UNREADABLE:
            writer.write("the answer cannot be read: ", self.text)
        elif self.kind == Self.INCOMPLETE:
            writer.write("the answer is not complete")
        elif self.kind == Self.TIMEOUT:
            writer.write("the call timed out")
        else:
            writer.write("no credential is available")


@fieldwise_init
struct CallError(Copyable, Movable, Equatable, Writable):
    """A call of the catalog that failed, named by its API method. Written
    `<method> failed: <error>`."""

    # The call.
    var method: Method
    # How it failed.
    var error: ApiError

    def __eq__(self, other: Self) -> Bool:
        return self.method == other.method and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the method, ` failed: ` and the error."""
        writer.write(self.method, " failed: ", self.error)


struct SettingsError(Copyable, Movable, Equatable, Writable):
    """Why the settings of a catalog are refused; each names the
    configuration key. `kind` is one of the constants below and `text` the
    text the refusal is about, where it has one."""

    # The kind of refusal.
    var kind: Int
    # The text refused (a zone, a purchase option).
    var text: String

    # The project is not a project id.
    comptime PROJECT: Int = 0
    # The zone list is empty.
    comptime NO_ZONE: Int = 1
    # A zone is not a zone name.
    comptime ZONE: Int = 2
    # A zone listed twice.
    comptime ZONE_TWICE: Int = 3
    # The purchase list is empty.
    comptime NO_PURCHASE: Int = 4
    # A purchase option this provider does not sell.
    comptime PURCHASE: Int = 5
    # A purchase option listed twice.
    comptime PURCHASE_TWICE: Int = 6

    def __init__(out self, kind: Int, var text: String):
        self.kind = kind
        self.text = text^

    @staticmethod
    def Project() -> Self:
        """The project is not a project id."""
        return Self(Self.PROJECT, String())

    @staticmethod
    def NoZone() -> Self:
        """The zone list is empty."""
        return Self(Self.NO_ZONE, String())

    @staticmethod
    def Zone(var text: String) -> Self:
        """`text` is not a zone name."""
        return Self(Self.ZONE, text^)

    @staticmethod
    def ZoneTwice(var text: String) -> Self:
        """The zone `text` is listed twice."""
        return Self(Self.ZONE_TWICE, text^)

    @staticmethod
    def NoPurchase() -> Self:
        """The purchase list is empty."""
        return Self(Self.NO_PURCHASE, String())

    @staticmethod
    def Purchase(var text: String) -> Self:
        """`text` is a purchase option this provider does not sell."""
        return Self(Self.PURCHASE, text^)

    @staticmethod
    def PurchaseTwice(var text: String) -> Self:
        """The purchase option `text` is listed twice."""
        return Self(Self.PURCHASE_TWICE, text^)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal in the words the configuration's reader sees."""
        if self.kind == Self.PROJECT:
            writer.write(
                "project: not a project id (6 to 30 lower-case letters, digits and '-', starting "
                "with a letter and not ending with '-')"
            )
        elif self.kind == Self.NO_ZONE:
            writer.write("zones: lists no zone")
        elif self.kind == Self.ZONE:
            writer.write("zones: ", debug_quoted(self.text), " is not a zone name (a region name, '-' and a zone letter)")
        elif self.kind == Self.ZONE_TWICE:
            writer.write("zones: ", debug_quoted(self.text), " is listed twice")
        elif self.kind == Self.NO_PURCHASE:
            writer.write("purchase: lists no purchase option")
        elif self.kind == Self.PURCHASE:
            writer.write("purchase: ", debug_quoted(self.text), " is not one of on-demand, spot")
        else:
            writer.write("purchase: ", debug_quoted(self.text), " is listed twice")
