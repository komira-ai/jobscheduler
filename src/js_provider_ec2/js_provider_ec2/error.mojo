# =============================================================================
# error.mojo: what a call or the settings can fail with. A call's error is
# matched on the cloud's error code, never on its message text, which is never
# kept: it may echo the request.
#
# The port of `error.rs` of the Rust crate js-provider-ec2. Mojo has no enum
# with fields, so an `ApiError` is one struct with a kind; the fields of the
# other kinds are empty.
# =============================================================================

from js_types._debug import debug_quoted

from .action import Action

# The longest error code kept, in characters.
comptime KEPT: Int = 80

# The code `DescribeInstances` and `TerminateInstances` answer for an instance
# id the cloud does not know.
comptime NOT_FOUND: StaticString = "InvalidInstanceID.NotFound"


@fieldwise_init
struct ErrorCode(Copyable, Movable, Equatable, Writable):
    """An error code as the cloud's answer gives it (`RequestLimitExceeded`),
    printable ASCII only and at most 80 characters."""

    var _text: String

    @staticmethod
    def new(code: String) -> Self:
        """The code `code`, with every character that is not printable ASCII
        (a graphic character: `!` to `~`) dropped, cut to 80 characters."""
        var kept = List[UInt8]()
        for b in code.as_bytes():
            if len(kept) >= KEPT:
                break
            if b >= 0x21 and b <= 0x7E:
                kept.append(b)
        return Self(String(unsafe_from_utf8=Span(kept)))

    def as_str(self) -> String:
        """The code as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the code."""
        writer.write(self._text)


def _listed(code: ErrorCode, codes: List[String]) -> Bool:
    for listed in codes:
        if listed == code.as_str():
            return True
    return False


struct ApiError(Copyable, Movable, Equatable, Writable):
    """Why a call failed. A failure is never an empty answer. `kind` is one
    of `THROTTLED`, `DENIED`, `REFUSED`, `TRANSPORT`, `UNREADABLE`,
    `INCOMPLETE`, `TIMEOUT` and `NO_CREDENTIAL`; a field that does not belong
    to the kind is empty. Written as the sentence of the kind, which holds
    none of the cloud's message text."""

    # The kind of failure.
    var kind: Int
    # The cloud's error code (`THROTTLED`, `DENIED`, `REFUSED`).
    var _code: ErrorCode
    # The crate's own words (`TRANSPORT`, `UNREADABLE`).
    var text: String

    # The cloud asked the caller to slow down.
    comptime THROTTLED: Int = 0
    # The credential may not make the call.
    comptime DENIED: Int = 1
    # The cloud answered with another error code.
    comptime REFUSED: Int = 2
    # The cloud could not be reached, or its answer could not be read to its
    # end.
    comptime TRANSPORT: Int = 3
    # The answer was not what the documentation says, or a value in it could
    # not be read.
    comptime UNREADABLE: Int = 4
    # A list answer could not be had whole.
    comptime INCOMPLETE: Int = 5
    # The call did not finish within the client's bound.
    comptime TIMEOUT: Int = 6
    # The client has no credential to sign with.
    comptime NO_CREDENTIAL: Int = 7

    def __init__(out self, kind: Int, var code: ErrorCode, var text: String):
        self.kind = kind
        self._code = code^
        self.text = text^

    @staticmethod
    def Throttled(var code: ErrorCode) -> Self:
        """The cloud asked the caller to slow down."""
        return Self(Self.THROTTLED, code^, String())

    @staticmethod
    def Denied(var code: ErrorCode) -> Self:
        """The credential may not make the call."""
        return Self(Self.DENIED, code^, String())

    @staticmethod
    def Refused(var code: ErrorCode) -> Self:
        """The cloud answered with another error code."""
        return Self(Self.REFUSED, code^, String())

    @staticmethod
    def Transport(text: String) -> Self:
        """The cloud could not be reached, or its answer could not be read to
        its end. `text` is the client's own words, never the cloud's."""
        return Self(Self.TRANSPORT, ErrorCode(String()), text)

    @staticmethod
    def Unreadable(text: String) -> Self:
        """The answer was not what the documentation says, or a value in it
        could not be read (a price that is not a decimal). `text` says what,
        in the crate's own words."""
        return Self(Self.UNREADABLE, ErrorCode(String()), text)

    @staticmethod
    def Incomplete() -> Self:
        """A list answer could not be had whole (a page walk that ended
        early)."""
        return Self(Self.INCOMPLETE, ErrorCode(String()), String())

    @staticmethod
    def Timeout() -> Self:
        """The call did not finish within the client's bound. A launch that
        times out may have landed."""
        return Self(Self.TIMEOUT, ErrorCode(String()), String())

    @staticmethod
    def NoCredential() -> Self:
        """The client has no credential to sign with."""
        return Self(Self.NO_CREDENTIAL, ErrorCode(String()), String())

    @staticmethod
    def answered(code: String) -> Self:
        """The error of an answer that carried the error code `code`:
        `Throttled` or `Denied` for the codes documented as such (the class is
        chosen on the code as kept), else `Refused`. The throttle codes are
        `RequestLimitExceeded` (EC2), `ThrottlingException` (Pricing) and
        `TooManyRequestsException` (Service Quotas); the denial codes are
        `AuthFailure`, `UnauthorizedOperation`, `OptInRequired`, `Blocked` and
        `AccessDeniedException`."""
        var kept = ErrorCode.new(code)
        var throttled: List[String] = [
            "RequestLimitExceeded",
            "ThrottlingException",
            "TooManyRequestsException",
        ]
        var denied: List[String] = [
            "AuthFailure",
            "UnauthorizedOperation",
            "OptInRequired",
            "Blocked",
            "AccessDeniedException",
        ]
        if _listed(kept, throttled):
            return Self.Throttled(kept^)
        if _listed(kept, denied):
            return Self.Denied(kept^)
        return Self.Refused(kept^)

    def code(self) -> Optional[ErrorCode]:
        """The cloud's error code, for an error that carries one."""
        if self.kind <= Self.REFUSED:
            return Optional[ErrorCode](self._code.copy())
        return Optional[ErrorCode]()

    def is_throttled(self) -> Bool:
        """Whether this is `Throttled`."""
        return self.kind == Self.THROTTLED

    def is_denied(self) -> Bool:
        """Whether this is `Denied`."""
        return self.kind == Self.DENIED

    def is_refused(self) -> Bool:
        """Whether this is `Refused`."""
        return self.kind == Self.REFUSED

    def is_transport(self) -> Bool:
        """Whether this is `Transport`."""
        return self.kind == Self.TRANSPORT

    def is_unreadable(self) -> Bool:
        """Whether this is `Unreadable`."""
        return self.kind == Self.UNREADABLE

    def is_incomplete(self) -> Bool:
        """Whether this is `Incomplete`."""
        return self.kind == Self.INCOMPLETE

    def is_timeout(self) -> Bool:
        """Whether this is `Timeout`."""
        return self.kind == Self.TIMEOUT

    def is_no_credential(self) -> Bool:
        """Whether this is `NoCredential`."""
        return self.kind == Self.NO_CREDENTIAL

    def is_not_found(self) -> Bool:
        """Whether the cloud answered that an instance id is not known
        (`InvalidInstanceID.NotFound`). It is the only answer that says an
        instance does not exist."""
        return self.kind <= Self.REFUSED and self._code.as_str() == NOT_FOUND

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind <= Self.REFUSED:
            return self._code == other._code
        if self.kind == Self.TRANSPORT or self.kind == Self.UNREADABLE:
            return self.text == other.text
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the sentence of the failure."""
        if self.kind == Self.THROTTLED:
            writer.write("throttled (", self._code, ")")
        elif self.kind == Self.DENIED:
            writer.write("denied (", self._code, ")")
        elif self.kind == Self.REFUSED:
            writer.write("refused (", self._code, ")")
        elif self.kind == Self.TRANSPORT:
            writer.write("cannot talk to the cloud: ", self.text)
        elif self.kind == Self.UNREADABLE:
            writer.write("the answer cannot be read: ", self.text)
        elif self.kind == Self.INCOMPLETE:
            writer.write("the answer is not complete")
        elif self.kind == Self.TIMEOUT:
            writer.write("the call timed out")
        else:
            writer.write(
                "no credential: set the provider-standard variables or give the machine an instance role"
            )


@fieldwise_init
struct CallError(Copyable, Movable, Equatable, Writable):
    """A call of the catalog that failed, named by its action."""

    # The call.
    var action: Action
    # How it failed.
    var error: ApiError

    def __eq__(self, other: Self) -> Bool:
        return self.action == other.action and self.error == other.error

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<action> failed: <error>`."""
        writer.write(self.action, " failed: ", self.error)


struct SettingsError(Copyable, Movable, Equatable, Writable):
    """Why the settings of a catalog are refused. Each names the
    configuration key. `kind` is one of `REGION`, `NO_PURCHASE`, `PURCHASE`,
    `PURCHASE_TWICE`, `BLOCK_HOURS` and `ENDPOINT`."""

    # Which refusal.
    var kind: Int
    # The purchase text (`PURCHASE`, `PURCHASE_TWICE`) or the reason (`ENDPOINT`).
    var text: String

    # The region is not a region code.
    comptime REGION: Int = 0
    # The purchase list is empty.
    comptime NO_PURCHASE: Int = 1
    # A purchase option this provider does not sell.
    comptime PURCHASE: Int = 2
    # A purchase option listed twice.
    comptime PURCHASE_TWICE: Int = 3
    # `capacity-block` is listed without a block length, or the length is
    # zero.
    comptime BLOCK_HOURS: Int = 4
    # The address or the transport of the cloud's client cannot be used.
    comptime ENDPOINT: Int = 5

    def __init__(out self, kind: Int, var text: String):
        self.kind = kind
        self.text = text^

    @staticmethod
    def Region() -> Self:
        """The region is not a region code."""
        return Self(Self.REGION, String())

    @staticmethod
    def NoPurchase() -> Self:
        """The purchase list is empty."""
        return Self(Self.NO_PURCHASE, String())

    @staticmethod
    def Purchase(text: String) -> Self:
        """A purchase option this provider does not sell."""
        return Self(Self.PURCHASE, text)

    @staticmethod
    def PurchaseTwice(text: String) -> Self:
        """A purchase option listed twice."""
        return Self(Self.PURCHASE_TWICE, text)

    @staticmethod
    def BlockHours() -> Self:
        """`capacity-block` is listed without a block length, or the length is
        zero."""
        return Self(Self.BLOCK_HOURS, String())

    @staticmethod
    def Endpoint(text: String) -> Self:
        """The address or the transport of the cloud's client cannot be used;
        `text` says why, in the words of this package."""
        return Self(Self.ENDPOINT, text)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.PURCHASE or self.kind == Self.PURCHASE_TWICE or self.kind == Self.ENDPOINT:
            return self.text == other.text
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the refusal, naming the configuration key."""
        if self.kind == Self.REGION:
            writer.write("region: not a region code (lower-case letters, digits and '-', 1 to 32)")
        elif self.kind == Self.NO_PURCHASE:
            writer.write("purchase: lists no purchase option")
        elif self.kind == Self.PURCHASE:
            writer.write("purchase: ", debug_quoted(self.text), " is not one of on-demand, spot, capacity-block")
        elif self.kind == Self.PURCHASE_TWICE:
            writer.write("purchase: ", debug_quoted(self.text), " is listed twice")
        elif self.kind == Self.ENDPOINT:
            writer.write("endpoint: ", self.text)
        else:
            writer.write("capacity_block_hours: capacity-block needs a length of at least one hour")
