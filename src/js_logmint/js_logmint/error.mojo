# =============================================================================
# error.mojo: why a name, an endpoint, a transport call, a grant or a mint is refused.
#
# The port of `LayoutError` (the two refusals of a log prefix), `NameError`, `EndpointError`, `TransportError`,
# `GrantError`, `Unavailable`, `Refusal` and `MintError` of crates/js-logmint and crates/js-logstore. What differs from
# the Rust crates: an enum is a struct, with its payload-free variants as comptime constants and the variants with a
# payload as static constructors (as `UrlError` of js_alert); `String(error)` is the Rust `Display`, and the text of no
# error repeats a name, a URL, a header, a secret or a token.
# =============================================================================


struct LayoutError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a log prefix was refused."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # The log prefix is longer than 512 bytes.
    comptime PrefixTooLong = LayoutError(_v=0)
    # The log prefix has an empty, `.` or `..` segment, or a byte outside `[A-Za-z0-9._-]`.
    comptime Prefix = LayoutError(_v=1)

    def message(self) -> StaticString:
        """The message of the refusal."""
        if self == Self.PrefixTooLong:
            return "the log prefix is longer than 512 bytes"
        return "the log prefix must be `/`-separated segments of [A-Za-z0-9._-], none empty, `.` or `..`"

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal."""
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different refusals."""
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message())


struct NameError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a bucket, a log prefix or a role was refused. It never repeats the name."""

    var _v: UInt8
    var _layout: LayoutError

    def __init__(out self, *, _v: UInt8, _layout: LayoutError):
        self._v = _v
        self._layout = _layout

    # The bucket is not 3 to 63 bytes of `[a-z0-9.-]`.
    comptime Bucket = NameError(_v=0, _layout=LayoutError.Prefix)
    # The role does not begin with `arn:`, is longer than 2048 bytes, or holds a byte that is not printable ASCII.
    comptime RoleArn = NameError(_v=2, _layout=LayoutError.Prefix)

    @staticmethod
    def prefix(layout: LayoutError) -> NameError:
        """The refusal of a log prefix that breaks the layout's rule `layout`; it reads as the layout's text."""
        return NameError(_v=1, _layout=layout)

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal."""
        return self._v == other._v and self._layout == other._layout

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different refusals."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        if self._v == 0:
            writer.write("the bucket must be 3 to 63 bytes of [a-z0-9.-]")
        elif self._v == 1:
            writer.write(self._layout)
        else:
            writer.write("the role must be an arn: value of printable ASCII, at most 2048 bytes")


struct EndpointError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why an endpoint URL or region was refused. None of them repeats the URL."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # The URL is longer than 512 bytes.
    comptime TooLong = EndpointError(_v=0)
    # The scheme is neither `https://` nor `http://`.
    comptime Scheme = EndpointError(_v=1)
    # The URL names a user.
    comptime Userinfo = EndpointError(_v=2)
    # The URL has a query.
    comptime Query = EndpointError(_v=3)
    # The URL has a fragment.
    comptime Fragment = EndpointError(_v=4)
    # The URL has a path other than `/`.
    comptime Path = EndpointError(_v=5)
    # The host is empty or holds a space, a control character or a `\`.
    comptime Host = EndpointError(_v=6)
    # A plain `http://` URL names a host that is not a loopback address literal.
    comptime PlainHttpNotLoopback = EndpointError(_v=7)
    # The region is not 1 to 64 bytes of `[a-z0-9-]`.
    comptime Region = EndpointError(_v=8)

    def message(self) -> StaticString:
        """The message of the refusal."""
        if self == Self.TooLong:
            return "the endpoint URL is longer than 512 bytes"
        elif self == Self.Scheme:
            return "the endpoint URL must begin with https:// or http://"
        elif self == Self.Userinfo:
            return "the endpoint URL must not name a user"
        elif self == Self.Query:
            return "the endpoint URL must not have a query"
        elif self == Self.Fragment:
            return "the endpoint URL must not have a fragment"
        elif self == Self.Path:
            return "the endpoint URL must not have a path"
        elif self == Self.Host:
            return "the endpoint URL's host is empty or holds a character a host cannot"
        elif self == Self.PlainHttpNotLoopback:
            return "plain http is accepted for a loopback address only"
        return "the region must be 1 to 64 bytes of [a-z0-9-]"

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal."""
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different refusals."""
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message())


struct TransportError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why an exchange did not produce an answer. It names the kind of failure only: no URL, header or body is in it."""

    var _v: UInt8
    var _io: String

    def __init__(out self, *, _v: UInt8, var _io: String):
        self._v = _v
        self._io = _io^

    # No answer came within the time limit.
    comptime Timeout = TransportError(_v=0, _io="")
    # The answer's body is longer than the transport reads.
    comptime TooLarge = TransportError(_v=2, _io="")
    # The request could not be built: a method, URL or header the transport refuses.
    comptime Request = TransportError(_v=3, _io="")
    # The exchange failed in another way.
    comptime Exchange = TransportError(_v=4, _io="")

    @staticmethod
    def io(kind: String) -> TransportError:
        """The connection could not be made or broke; `kind` names the kind of the failure."""
        return TransportError(_v=1, _io=kind.copy())

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same failure of the same kind."""
        return self._v == other._v and self._io == other._io

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        if self._v == 0:
            writer.write("the store did not answer in time")
        elif self._v == 1:
            writer.write("the connection failed (", self._io, ")")
        elif self._v == 2:
            writer.write("the answer is longer than the transport reads")
        elif self._v == 3:
            writer.write("the request cannot be sent as given")
        else:
            writer.write("the exchange failed")


struct GrantError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a prefix grant could not be built. It names the field that breaks its rule, never its value."""

    var _what: String

    def __init__(out self, *, var _what: String):
        self._what = _what^

    @staticmethod
    def malformed(what: String) -> GrantError:
        """A field of the grant, named `what` (`the bucket`), breaks its rule."""
        return GrantError(_what=what.copy())

    def __eq__(self, other: Self) -> Bool:
        """Whether both name the same field."""
        return self._what == other._what

    def __ne__(self, other: Self) -> Bool:
        """Whether they name different fields."""
        return self._what != other._what

    def write_to(self, mut writer: Some[Writer]):
        """Writes `not a prefix grant: ` and the field."""
        writer.write("not a prefix grant: ", self._what)


struct Unavailable(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """What made the store unavailable: no answer came, or the answer asked to be called later."""

    var _is_status: Bool
    var _transport: TransportError
    var _status: Int
    var _code: String

    def __init__(out self, *, _is_status: Bool, _transport: TransportError, _status: Int, var _code: String):
        self._is_status = _is_status
        self._transport = _transport
        self._status = _status
        self._code = _code^

    @staticmethod
    def transport(failure: TransportError) -> Unavailable:
        """No answer came: `failure` says why."""
        return Unavailable(_is_status=False, _transport=failure, _status=0, _code="")

    @staticmethod
    def status(status: Int, code: String) -> Unavailable:
        """The store answered that it cannot serve now, with `status` and the error `code` (empty when there is none)."""
        return Unavailable(_is_status=True, _transport=TransportError.Exchange, _status=status, _code=code.copy())

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same failure."""
        if self._is_status != other._is_status:
            return False
        if self._is_status:
            return self._status == other._status and self._code == other._code
        return self._transport == other._transport

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the transport's text, or `status <n>, code `<code>``."""
        if self._is_status:
            writer.write("status ", self._status, ", code `", self._code, "`")
        else:
            writer.write(self._transport)


struct Refusal(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """What made a mint refused."""

    var _is_answer: Bool
    var _status: Int
    var _code: String
    var _text: String

    def __init__(out self, *, _is_answer: Bool, _status: Int, var _code: String, var _text: String):
        self._is_answer = _is_answer
        self._status = _status
        self._code = _code^
        self._text = _text^

    @staticmethod
    def status(status: Int, code: String) -> Refusal:
        """The STS answered an error: its `status` and its error `code` (empty when there is none)."""
        return Refusal(_is_answer=False, _status=status, _code=code.copy(), _text="")

    @staticmethod
    def answer(text: String) -> Refusal:
        """The STS answered success with a credential that cannot be used, or no prefix grant can be built: `text` says
        which."""
        return Refusal(_is_answer=True, _status=0, _code="", _text=text.copy())

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal."""
        if self._is_answer != other._is_answer:
            return False
        if self._is_answer:
            return self._text == other._text
        return self._status == other._status and self._code == other._code

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `status <n>, code `<code>``, or the text."""
        if self._is_answer:
            writer.write(self._text)
        else:
            writer.write("status ", self._status, ", code `", self._code, "`")


struct MintError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a mint failed: the store was unavailable (retrying later may succeed), or it refused (retrying with the same
    configuration will not help). It carries no secret, token or signature."""

    var _is_unavailable: Bool
    var _unavailable: Unavailable
    var _refusal: Refusal

    def __init__(out self, *, _is_unavailable: Bool, _unavailable: Unavailable, _refusal: Refusal):
        self._is_unavailable = _is_unavailable
        self._unavailable = _unavailable
        self._refusal = _refusal

    @staticmethod
    def unavailable(why: Unavailable) -> MintError:
        """The STS could not be reached or asked to be called later."""
        return MintError(_is_unavailable=True, _unavailable=why, _refusal=Refusal.answer(""))

    @staticmethod
    def refused(why: Refusal) -> MintError:
        """The STS refused the call, or answered a credential that cannot be used, or no grant can be built."""
        return MintError(_is_unavailable=False, _unavailable=Unavailable.status(0, ""), _refusal=why)

    def is_unavailable(self) -> Bool:
        """Whether retrying later may succeed (`unavailable`), as against a refusal."""
        return self._is_unavailable

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same class of failure with the same cause."""
        if self._is_unavailable != other._is_unavailable:
            return False
        if self._is_unavailable:
            return self._unavailable == other._unavailable
        return self._refusal == other._refusal

    def __ne__(self, other: Self) -> Bool:
        """Whether they differ."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `the STS is unavailable: ` or `the STS refused the mint: ` and the cause."""
        if self._is_unavailable:
            writer.write("the STS is unavailable: ", self._unavailable)
        else:
            writer.write("the STS refused the mint: ", self._refusal)
