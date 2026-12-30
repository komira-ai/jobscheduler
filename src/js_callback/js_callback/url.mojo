# =============================================================================
# url.mojo: the form of a callback URL, as the submit checks it (section 5.2 of
# docs/design/job-retry-and-completion-callback.md).
#
# The port of crates/js-callback/src/url.rs: https, a host, no userinfo, no
# fragment, at most `MAX_URL_LEN` bytes. The URL's address is not judged here:
# the sender resolves the host and checks every address it would connect to at
# each try (section 5.3).
#
# A refusal never repeats the URL, whose path or query may carry the receiver's
# own reference, and a `CallbackUrl` writes its host alone (the port of Rust's
# `Debug`).
# =============================================================================

from .address import Address, parse_host_literal

comptime MAX_URL_LEN: Int = 2048
"""The longest a callback URL may be, in bytes."""


struct UrlError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a text is not a callback URL. None of them holds any of the text."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # The text is longer than `MAX_URL_LEN` bytes.
    comptime TooLong = UrlError(_v=0)
    # The text holds a byte outside printable ASCII, or a space.
    comptime NotPrintableAscii = UrlError(_v=1)
    # The text does not start with `https://`.
    comptime NotHttps = UrlError(_v=2)
    # The text has a fragment (a `#`).
    comptime Fragment = UrlError(_v=3)
    # The text names a user before its host (an `@` in its authority).
    comptime Userinfo = UrlError(_v=4)
    # The text names no host, or an IPv6 literal without its closing bracket.
    comptime NoHost = UrlError(_v=5)
    # The text's port is empty, not decimal, or outside 1 to 65535.
    comptime BadPort = UrlError(_v=6)

    def code(self) -> String:
        """The word a refusal names the fault by."""
        if self == Self.TooLong:
            return "too-long"
        elif self == Self.NotPrintableAscii:
            return "not-printable-ascii"
        elif self == Self.NotHttps:
            return "not-https"
        elif self == Self.Fragment:
            return "fragment"
        elif self == Self.Userinfo:
            return "userinfo"
        elif self == Self.NoHost:
            return "no-host"
        return "bad-port"

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same fault."""
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different faults."""
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the fault."""
        if self == Self.TooLong:
            writer.write("a callback URL is at most ", MAX_URL_LEN, " bytes")
        elif self == Self.NotPrintableAscii:
            writer.write("a callback URL holds only printable ASCII and no space")
        elif self == Self.NotHttps:
            writer.write("a callback URL is https")
        elif self == Self.Fragment:
            writer.write("a callback URL has no fragment")
        elif self == Self.Userinfo:
            writer.write("a callback URL has no userinfo")
        elif self == Self.NoHost:
            writer.write("a callback URL names a host")
        else:
            writer.write("a callback URL's port is 1 to 65535")


struct CallbackUrl(Copyable, Equatable, Movable, Writable):
    """A callback URL of the right form (`check_url`). It writes its host and
    nothing else."""

    var _text: String
    var _host: String
    var _port: UInt16

    def __init__(out self, *, _text: String, _host: String, _port: UInt16):
        self._text = _text.copy()
        self._host = _host.copy()
        self._port = _port

    def as_str(self) -> String:
        """The URL as it was given."""
        return self._text.copy()

    def host(self) -> String:
        """The host, as the URL writes it: a name, an IPv4 literal, or an IPv6
        literal in its brackets. A log line names this and no other part of the
        URL."""
        return self._host.copy()

    def port(self) -> UInt16:
        """The port the call goes to: the URL's, else 443."""
        return self._port

    def literal(self) -> Optional[Address]:
        """The address the host names when it is a literal rather than a name,
        read as the sender reads it (an IPv6 address in its brackets, or an
        IPv4 address in any form `inet_aton` reads, `2130706433` and `0x7f.1`
        among them); none for a name, which only a lookup turns into addresses.
        The submit judges such an address by the `AddressRule` at once, since
        no lookup can change it."""
        return parse_host_literal(self._host)

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same URL."""
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different URLs."""
        return self._text != other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes `CallbackUrl { host: "...", .. }`: the path and query, which
        may carry the receiver's reference, are not shown."""
        writer.write('CallbackUrl { host: "')
        for byte in self._host.as_bytes():
            if byte == 0x22 or byte == 0x5C:
                writer.write("\\")
            writer.write(chr(Int(byte)))
        writer.write('", .. }')


def check_url(url: String) raises UrlError -> CallbackUrl:
    """`url` as a callback URL, when it has the form section 5.2 of the design
    asks for: at most `MAX_URL_LEN` bytes of printable ASCII with no space, the
    scheme `https` (in any case), a host, an optional port of 1 to 65535, no
    userinfo and no fragment. The checks run in that order, so the first fault
    is the one named.

    Raises the `UrlError` of the first fault."""
    var bytes = url.as_bytes()
    if len(bytes) > MAX_URL_LEN:
        raise UrlError.TooLong
    for byte in bytes:
        if byte < 0x21 or byte > 0x7E:
            raise UrlError.NotPrintableAscii
    if not _is_https_prefix(bytes):
        raise UrlError.NotHttps
    var end = len(bytes)
    var authority_end = end
    for i in range(8, end):
        if bytes[i] == 0x23:
            raise UrlError.Fragment
        if authority_end == end and (bytes[i] == 0x2F or bytes[i] == 0x3F):
            authority_end = i
    var authority = String(url[byte=8:authority_end])
    for byte in authority.as_bytes():
        if byte == 0x40:
            raise UrlError.Userinfo
    return _with_host_and_port(url, authority)


def _is_https_prefix(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` start with `https://` in any case."""
    if len(bytes) < 8:
        return False
    var want = "https://".as_bytes()
    for i in range(8):
        var byte = bytes[i]
        if byte >= 0x41 and byte <= 0x5A:
            byte += 0x20
        if byte != want[i]:
            return False
    return True


def _with_host_and_port(url: String, authority: String) raises UrlError -> CallbackUrl:
    """The URL `url` whose authority `authority` holds no `@`."""
    var bytes = authority.as_bytes()
    var host_end = len(bytes)
    var port_text = Optional[String]()
    if len(bytes) > 0 and bytes[0] == 0x5B:
        var close = -1
        for i in range(1, len(bytes)):
            if bytes[i] == 0x5D:
                close = i
                break
        if close < 0:
            raise UrlError.NoHost
        host_end = close + 1
        if host_end < len(bytes):
            if bytes[host_end] != 0x3A:
                raise UrlError.BadPort
            port_text = Optional[String](String(authority[byte = host_end + 1 : len(bytes)]))
    else:
        for i in range(len(bytes)):
            if bytes[i] == 0x3A:
                host_end = i
                port_text = Optional[String](String(authority[byte = i + 1 : len(bytes)]))
                break
    var host = String(authority[byte=0:host_end])
    if host == "" or host == "[]":
        raise UrlError.NoHost
    var port = UInt16(443)
    if port_text:
        port = _port_of(port_text.value())
    return CallbackUrl(_text=url, _host=host, _port=port)


def _port_of(text: String) raises UrlError -> UInt16:
    """The port `text` names: 1 to 5 decimal digits whose value is 1 to
    65535."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 5:
        raise UrlError.BadPort
    var value = 0
    for byte in bytes:
        if byte < 0x30 or byte > 0x39:
            raise UrlError.BadPort
        value = value * 10 + Int(byte) - 0x30
    if value < 1 or value > 65535:
        raise UrlError.BadPort
    return UInt16(value)
