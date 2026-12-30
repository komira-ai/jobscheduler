# =============================================================================
# https.mojo: an `https://` URL, parsed for its parts and nothing else (no network here).
#
# The port of crates/js-mdm-core/src/https.rs.
# =============================================================================

from ._text import debug_quote, find_byte, parse_u16, rfind_byte, slice_of

comptime _SCHEME: UInt8 = 0
comptime _HOST: UInt8 = 1
comptime _PORT: UInt8 = 2


struct HttpsUrlError(Copyable, Equatable, Movable, Writable):
    """Why a string is not an `HttpsUrl`. It writes the message of the Rust crate's `HttpsUrlError`."""

    var _kind: UInt8
    var _text: String

    def __init__(out self, *, _kind: UInt8, _text: String):
        self._kind = _kind
        self._text = _text

    @staticmethod
    def scheme(text: String) -> Self:
        """Another scheme, or none."""
        return Self(_kind=_SCHEME, _text=text)

    @staticmethod
    def host(text: String) -> Self:
        """No host, or a user part."""
        return Self(_kind=_HOST, _text=text)

    @staticmethod
    def port(text: String) -> Self:
        """A port that is not a number from 1 to 65535."""
        return Self(_kind=_PORT, _text=text)

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._text == other._text


    def write_to(self, mut writer: Some[Writer]):
        var quoted = debug_quote(self._text)
        if self._kind == _SCHEME:
            writer.write(quoted, " is not an https:// URL")
        elif self._kind == _HOST:
            writer.write(quoted, " names no host, or names a user")
        else:
            writer.write(quoted, " has a port that is not a number from 1 to 65535")


struct HttpsUrl(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """An `https://` URL."""

    var _url: String
    var _host: String
    var _port: UInt16
    var _path: String

    def __init__(out self, *, _url: String, _host: String, _port: UInt16, _path: String):
        self._url = _url
        self._host = _host
        self._port = _port
        self._path = _path

    @staticmethod
    def parse(url: String) raises HttpsUrlError -> Self:
        """`url` as an `HttpsUrl`, or why it is not one."""
        if not url.startswith("https://"):
            raise HttpsUrlError.scheme(url)
        var rest = slice_of(url, 8, url.byte_length())
        var slash = find_byte(rest, 47)
        var authority = rest
        var path = String("/")
        if slash >= 0:
            authority = slice_of(rest, 0, slash)
            path = slice_of(rest, slash, rest.byte_length())
        # No user part (`https://user:key@host/`): it would be printed with the URL.
        var bytes = authority.as_bytes()
        for i in range(len(bytes)):
            if bytes[i] == 64 or bytes[i] == 91 or bytes[i] == 93:
                raise HttpsUrlError.host(url)
        var host = authority
        var port = UInt16(443)
        var colon = rfind_byte(authority, 58)
        if colon >= 0:
            host = slice_of(authority, 0, colon)
            var parsed = parse_u16(slice_of(authority, colon + 1, authority.byte_length()))
            if not parsed or parsed.value() == 0:
                raise HttpsUrlError.port(url)
            port = parsed.value()
        if host.byte_length() == 0:
            raise HttpsUrlError.host(url)
        return Self(_url=url, _host=host, _port=port, _path=path)

    def host(self) -> String:
        """The host."""
        return self._host

    def port(self) -> UInt16:
        """The port, 443 when the URL names none."""
        return self._port

    def path(self) -> String:
        """The path and query, `/` when the URL has none."""
        return self._path

    def file_name(self) -> String:
        """The last part of the path, without the query."""
        var path = self._path
        var q = find_byte(path, 63)
        if q >= 0:
            path = slice_of(path, 0, q)
        var slash = rfind_byte(path, 47)
        return slice_of(path, slash + 1, path.byte_length())

    def __eq__(self, other: Self) -> Bool:
        return self._url == other._url


    def write_to(self, mut writer: Some[Writer]):
        writer.write(self._url)
