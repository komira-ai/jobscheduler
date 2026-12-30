# =============================================================================
# js_callback/url.mojo -- the form of a callback URL
# =============================================================================
#
# The port of crates/js-callback/src/url.rs (docs/design/job-retry-and-
# completion-callback.md, section 5.2): https, a host, no userinfo, no
# fragment, at most `MAX_URL_LEN` bytes. The URL's address is not judged here:
# the sender resolves the host and checks every address it would connect to.
#
# A refusal never repeats the URL, and a `CallbackUrl` writes its host alone
# (the Rust `Debug`). Differences from Rust: `UrlError` is a struct holding
# one kind (Mojo has no enum with a message), its text is `write_to`; `port`
# is an `Int` (0 to 65535); the checks work on the URL's bytes, which are
# printable ASCII by the time the host is read.
#
#   def check_url(url: String) raises UrlError -> CallbackUrl
#   UrlError.code(self) -> StaticString
#   CallbackUrl.as_str / host / port / literal
# =============================================================================

from .address import literal
from .ip import IpAddr

# The longest a callback URL may be, in bytes.
comptime MAX_URL_LEN = 2048

comptime _SCHEME = "https://"


struct UrlError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a text is not a callback URL. It holds none of the text."""

    var _kind: Int

    def __init__(out self, *, kind: Int):
        """The error of `kind`, one of the numbers `too_long` to `bad_port`
        give."""
        self._kind = kind

    @staticmethod
    def too_long() -> Self:
        """The text is longer than `MAX_URL_LEN` bytes."""
        return Self(kind=0)

    @staticmethod
    def not_printable_ascii() -> Self:
        """The text holds a byte outside printable ASCII, or a space."""
        return Self(kind=1)

    @staticmethod
    def not_https() -> Self:
        """The text does not start with `https://`."""
        return Self(kind=2)

    @staticmethod
    def fragment() -> Self:
        """The text has a fragment (a `#`)."""
        return Self(kind=3)

    @staticmethod
    def userinfo() -> Self:
        """The text names a user before its host (an `@` in its authority)."""
        return Self(kind=4)

    @staticmethod
    def no_host() -> Self:
        """The text names no host, or an IPv6 literal without its closing
        bracket."""
        return Self(kind=5)

    @staticmethod
    def bad_port() -> Self:
        """The text's port is empty, not decimal, or outside 1 to 65535."""
        return Self(kind=6)

    def code(self) -> StaticString:
        """The word a refusal names the fault by."""
        if self._kind == 0:
            return "too-long"
        if self._kind == 1:
            return "not-printable-ascii"
        if self._kind == 2:
            return "not-https"
        if self._kind == 3:
            return "fragment"
        if self._kind == 4:
            return "userinfo"
        if self._kind == 5:
            return "no-host"
        return "bad-port"

    def message(self) -> String:
        """The Rust message of the error."""
        if self._kind == 0:
            return "a callback URL is at most 2048 bytes"
        if self._kind == 1:
            return "a callback URL holds only printable ASCII and no space"
        if self._kind == 2:
            return "a callback URL is https"
        if self._kind == 3:
            return "a callback URL has no fragment"
        if self._kind == 4:
            return "a callback URL has no userinfo"
        if self._kind == 5:
            return "a callback URL names a host"
        return "a callback URL's port is 1 to 65535"

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the error."""
        writer.write(self.message())


struct CallbackUrl(Copyable, Equatable, Movable, Writable):
    """A callback URL of the right form (`check_url`). Writing it shows its
    host and nothing else."""

    var _text: String
    var _host: String
    var _port: Int

    def __init__(out self, *, text: String, host: String, port: Int):
        """The URL `text` whose host and port were read from it."""
        self._text = text
        self._host = host
        self._port = port

    def as_str(self) -> String:
        """The URL as it was given."""
        return self._text

    def host(self) -> String:
        """The host, as the URL writes it: a name, an IPv4 literal, or an IPv6
        literal in its brackets. A log line names this and no other part of
        the URL."""
        return self._host

    def port(self) -> Int:
        """The port the call goes to: the URL's, else 443."""
        return self._port

    def literal(self) -> Optional[IpAddr]:
        """The address the host names when it is a literal rather than a
        name, read as the sender reads it (an IPv6 address in its brackets, or
        an IPv4 address in any form `inet_aton` reads, `2130706433` and
        `0x7f.1` among them); none for a name, which only a lookup turns into
        addresses."""
        return literal(self._host)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._text == other._text
            and self._host == other._host
            and self._port == other._port
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `CallbackUrl { host: "…", .. }`: the path and query, which
        may carry the receiver's reference, are not shown."""
        writer.write('CallbackUrl { host: "', self._host, '", .. }')


def _text(bytes: Span[UInt8, _], start: Int, end: Int) -> String:
    """The text of `bytes[start:end]`, which is ASCII."""
    return String(unsafe_from_utf8=bytes[start:end])


def check_url(url: String) raises UrlError -> CallbackUrl:
    """`url` as a callback URL, when it has the form section 5.2 of the design
    asks for: at most `MAX_URL_LEN` bytes of printable ASCII with no space, the
    scheme `https` (in any case), a host, an optional port of 1 to 65535, no
    userinfo and no fragment. The checks run in that order, so the first fault
    is the one named. Raises the `UrlError` of the first fault."""
    var bytes = url.as_bytes()
    var n = len(bytes)
    if n > MAX_URL_LEN:
        raise UrlError.too_long()
    for i in range(n):
        if bytes[i] < 0x21 or bytes[i] > 0x7E:
            raise UrlError.not_printable_ascii()
    var scheme_text = String(_SCHEME)
    var scheme = scheme_text.as_bytes()
    if n < len(scheme):
        raise UrlError.not_https()
    for i in range(len(scheme)):
        var byte = bytes[i]
        if byte >= 65 and byte <= 90:
            byte += 32
        if byte != scheme[i]:
            raise UrlError.not_https()
    for i in range(n):
        if bytes[i] == 35:
            raise UrlError.fragment()
    var start = len(scheme)
    var end = start
    while end < n and bytes[end] != 47 and bytes[end] != 63:
        end += 1
    for i in range(start, end):
        if bytes[i] == 64:
            raise UrlError.userinfo()
    # The authority is bytes[start:end]: its host, and its port if it names one.
    var host_end = end
    var port_start = -1
    if start < end and bytes[start] == 91:
        var close = -1
        for i in range(start + 1, end):
            if bytes[i] == 93:
                close = i
                break
        if close < 0:
            raise UrlError.no_host()
        host_end = close + 1
        if host_end < end:
            if bytes[host_end] != 58:
                raise UrlError.bad_port()
            port_start = host_end + 1
    else:
        for i in range(start, end):
            if bytes[i] == 58:
                host_end = i
                port_start = i + 1
                break
    var host = _text(bytes, start, host_end)
    if host == "" or host == "[]":
        raise UrlError.no_host()
    var port = 443
    if port_start >= 0:
        port = _port_of(bytes, port_start, end)
    return CallbackUrl(text=url, host=host, port=port)


def _port_of(bytes: Span[UInt8, _], start: Int, end: Int) raises UrlError -> Int:
    """The port `bytes[start:end]` names: 1 to 5 decimal digits whose value is
    1 to 65535."""
    var length = end - start
    if length < 1 or length > 5:
        raise UrlError.bad_port()
    var value = 0
    for i in range(start, end):
        if bytes[i] < 48 or bytes[i] > 57:
            raise UrlError.bad_port()
        value = value * 10 + Int(bytes[i]) - 48
    if value == 0 or value > 65535:
        raise UrlError.bad_port()
    return value
