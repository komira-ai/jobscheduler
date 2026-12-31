# =============================================================================
# server_url.mojo: the `--server` URL and the rule that a token crosses a
# network only inside TLS.
#
# The port of `server_url.rs` of the Rust crate js-client. `ServerUrl.parse`
# reads the text as the Rust `http` crate's `Uri` reads it (a scheme, an
# authority with an optional user and port, an optional path and query; a
# fragment is dropped) and then applies the rule: an `https://` URL, or an
# `http://` one for a loopback host (`localhost`, `127.0.0.0/8`, `::1`) only,
# naming a host and optionally a port, with no user, path or query. Every
# refusal is a `JobError` of the `FLAG` kind naming `--server`, with the
# Rust text.
#
# The text after `is not a URL: ` is this reader's own word for what the
# `http` crate calls the same fault (`empty string`, `invalid uri character`,
# `invalid authority`, `invalid format`, `authority missing`, `uri too long`);
# the start of every refusal is the Rust one.
# =============================================================================

from js_types import debug_quoted

from .error import JobError

comptime _FLAG: StaticString = "--server"
comptime _MAX_URI: Int = 65534


@fieldwise_init
struct ServerUrl(Copyable, Movable):
    """A checked server address: the scheme and authority to put in front of
    a route. `base` is `http://host:port` or `https://host:port` exactly as
    written (the scheme in lower case, no trailing slash); `https` says the
    scheme is `https`; `host` is the host without the brackets of an IPv6
    literal; `port` is the one named or the scheme's (443 or 80)."""

    var base: String
    var https: Bool
    var host: String
    var port: Int

    @staticmethod
    def parse(text: String) raises JobError -> ServerUrl:
        """Checks `text` as the module header says.

        Raises a `FLAG` `JobError` naming `--server`: `<text> is not a URL:
        <why>`, `... is plain http to a host off the loopback: a bearer token
        never crosses a network in clear, use https://`, `... must not carry
        a user`, `... must be scheme://host:port with no path or query` or
        `... must start with https:// (or http:// for a loopback host)`;
        `<text>` is quoted as Rust's `{:?}` quotes it."""
        var parts = _Parts()
        try:
            parts = _read_uri(text)
        except why:
            raise _refuse(text, "is not a URL: " + String(why))
        var host = _trim_brackets(_host_of(parts.authority))
        var https = parts.scheme == "https"
        var web = https or parts.scheme == "http"
        var secure = https or _is_loopback(host)
        var user = parts.authority.find("@").or_else(-1) >= 0
        var bare = (parts.path == "" or parts.path == "/") and not parts.has_query
        if web and secure and not user and bare:
            var port = _port_of(parts.authority)
            if port < 0:
                port = 443 if https else 80
            return ServerUrl(
                parts.scheme + "://" + parts.authority, https, host^, port
            )
        if web and not secure:
            raise _refuse(
                text,
                "is plain http to a host off the loopback: a bearer token"
                " never crosses a network in clear, use https://",
            )
        if web and secure and user:
            raise _refuse(text, "must not carry a user")
        if web:
            raise _refuse(text, "must be scheme://host:port with no path or query")
        raise _refuse(
            text, "must start with https:// (or http:// for a loopback host)"
        )


def _refuse(text: String, why: String) -> JobError:
    return JobError.flag_error(String(_FLAG), debug_quoted(text) + " " + why)


struct _Parts(Copyable, Movable):
    """What a read URI holds: the scheme in lower case (empty when there is
    none), the authority as written, the path, and whether a `?` query
    follows."""

    var scheme: String
    var authority: String
    var path: String
    var has_query: Bool

    def __init__(out self):
        self.scheme = String("")
        self.authority = String("")
        self.path = String("")
        self.has_query = False


def _lower(byte: UInt8) -> UInt8:
    if byte >= UInt8(ord("A")) and byte <= UInt8(ord("Z")):
        return byte + UInt8(32)
    return byte


def _is_alnum(b: UInt8) -> Bool:
    return (
        (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("A")) and b <= UInt8(ord("Z")))
    )


def _is_authority_char(b: UInt8) -> Bool:
    """The bytes an authority may hold besides `/`, `?` and `#` (which end
    it): letters, digits and `- . _ ~ ! $ & ' ( ) * + , ; = : @ [ ] %`."""
    if _is_alnum(b):
        return True
    var punct = String("-._~!$&'()*+,;=:@[]%").as_bytes()
    for i in range(len(punct)):
        if punct[i] == b:
            return True
    return False


def _is_path_char(b: UInt8) -> Bool:
    """The bytes a path or query may hold: every printable ASCII byte but
    space, `#`, `<`, `>` and the backtick."""
    if b <= UInt8(0x20) or b >= UInt8(0x7F):
        return False
    return b != UInt8(ord("#")) and b != UInt8(ord("<")) and b != UInt8(ord(">")) and b != UInt8(ord("`"))


def _is_scheme_char(b: UInt8) -> Bool:
    return _is_alnum(b) or b == UInt8(ord("+")) or b == UInt8(ord("-")) or b == UInt8(ord("."))


def _slice(bytes: Span[Byte, _], lo: Int, hi: Int) -> String:
    """The bytes `lo` up to `hi` as text; both ends are ASCII delimiters, so
    the slice is whole UTF-8."""
    return String(unsafe_from_utf8=bytes[lo:hi])


def _scheme_end(bytes: Span[Byte, _]) -> Int:
    """The offset of the `:` of a leading `scheme://`, or -1 when the text
    has no scheme (the first byte that is no scheme character, or a `:` not
    followed by `//`, ends the search)."""
    for i in range(len(bytes)):
        var b = bytes[i]
        if b == UInt8(ord(":")):
            if len(bytes) >= i + 3 and bytes[i + 1] == UInt8(ord("/")) and bytes[i + 2] == UInt8(ord("/")):
                return i
            return -1
        if not _is_scheme_char(b):
            return -1
    return -1


def _check_path(bytes: Span[Byte, _], lo: Int) raises:
    """The path and query from `lo` up to a `#` (which starts a dropped
    fragment) hold only the bytes a path may hold."""
    var i = lo
    while i < len(bytes) and bytes[i] != UInt8(ord("#")):
        if not _is_path_char(bytes[i]):
            raise Error("invalid uri character")
        i += 1


def _authority_end(bytes: Span[Byte, _], lo: Int) raises -> Int:
    """The end of the authority that starts at `lo` (the first `/`, `?` or
    `#`, or the end of the text), after the checks of the `http` crate: only
    authority characters, brackets in a pair, at most one `:` after the host,
    no `%`, and a host after the last `@`."""
    var colons = 0
    var open_bracket = False
    var close_bracket = False
    var percent = False
    var at = -1
    var end = len(bytes)
    var i = lo
    while i < len(bytes):
        var b = bytes[i]
        if b == UInt8(ord("/")) or b == UInt8(ord("?")) or b == UInt8(ord("#")):
            end = i
            break
        if not _is_authority_char(b):
            raise Error("invalid uri character")
        if b == UInt8(ord(":")):
            if colons >= 8:
                raise Error("invalid authority")
            colons += 1
        elif b == UInt8(ord("[")):
            if percent or open_bracket:
                raise Error("invalid authority")
            open_bracket = True
        elif b == UInt8(ord("]")):
            if (not open_bracket) or close_bracket:
                raise Error("invalid authority")
            close_bracket = True
            colons = 0
            percent = False
        elif b == UInt8(ord("@")):
            at = i
            colons = 0
            percent = False
            open_bracket = False
            close_bracket = False
        elif b == UInt8(ord("%")):
            percent = True
        i += 1
    if open_bracket != close_bracket:
        raise Error("invalid authority")
    if colons > 1:
        raise Error("invalid authority")
    if end > lo and at == end - 1:
        raise Error("invalid authority")
    if percent:
        raise Error("invalid authority")
    return end


def _read_uri(text: String) raises -> _Parts:
    """Reads `text` as a URI: a `scheme://authority` followed by a path and
    query, a path alone, or an authority alone. Raises the reason it is no
    URI."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        raise Error("empty string")
    if len(bytes) > _MAX_URI:
        raise Error("uri too long")
    var parts = _Parts()
    if bytes[0] == UInt8(ord("/")) or (len(bytes) == 1 and bytes[0] == UInt8(ord("*"))):
        _check_path(bytes, 0)
        return parts^
    var colon = _scheme_end(bytes)
    var start = 0
    if colon >= 0:
        var scheme = List[UInt8]()
        for i in range(colon):
            scheme.append(_lower(bytes[i]))
        parts.scheme = String(unsafe_from_utf8=Span(scheme))
        start = colon + 3
    var end = _authority_end(bytes, start)
    if colon < 0:
        if end != len(bytes):
            raise Error("invalid format")
        parts.authority = text.copy()
        return parts^
    if end == start:
        raise Error("authority missing")
    parts.authority = _slice(bytes, start, end)
    if end == len(bytes):
        return parts^
    _check_path(bytes, end)
    var i = end
    while i < len(bytes) and bytes[i] != UInt8(ord("?")) and bytes[i] != UInt8(ord("#")):
        i += 1
    parts.path = _slice(bytes, end, i)
    parts.has_query = i < len(bytes) and bytes[i] == UInt8(ord("?"))
    return parts^


def _host_of(authority: String) -> String:
    """The host of an authority: after its last `@`, up to the `:` of a port,
    or through the `]` of an IPv6 literal."""
    var bytes = authority.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord("@")):
            start = i + 1
    var end = len(bytes)
    if start < len(bytes) and bytes[start] == UInt8(ord("[")):
        for i in range(start, len(bytes)):
            if bytes[i] == UInt8(ord("]")):
                end = i + 1
                break
    else:
        for i in range(start, len(bytes)):
            if bytes[i] == UInt8(ord(":")):
                end = i
                break
    return _slice(bytes, start, end)


def _port_of(authority: String) -> Int:
    """The port the authority names: the digits after its last `:`, when they
    are a number that fits 16 bits; -1 for no port, an empty one, or one that
    is not (the scheme's port then stands, as the `http` crate's `port_u16`
    leaves it)."""
    var bytes = authority.as_bytes()
    var colon = -1
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord(":")):
            colon = i
    if colon < 0 or colon + 1 == len(bytes):
        return -1
    var port = 0
    for i in range(colon + 1, len(bytes)):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return -1
        port = port * 10 + Int(b) - ord("0")
        if port > 65535:
            return -1
    return port


def _trim_brackets(host: String) -> String:
    """`host` without the `[` and `]` at its ends."""
    var bytes = host.as_bytes()
    var lo = 0
    var hi = len(bytes)
    while lo < hi and (bytes[lo] == UInt8(ord("[")) or bytes[lo] == UInt8(ord("]"))):
        lo += 1
    while hi > lo and (bytes[hi - 1] == UInt8(ord("[")) or bytes[hi - 1] == UInt8(ord("]"))):
        hi -= 1
    return _slice(bytes, lo, hi)


def _is_loopback(host: String) -> Bool:
    """Whether `host` names the machine itself: `localhost` in any case, an
    IPv4 address in 127.0.0.0/8, or `::1`."""
    if host.byte_length() == 9 and host.lower() == "localhost":
        return True
    var v4 = _ipv4(host)
    if len(v4) == 4:
        return v4[0] == 127
    var v6 = _ipv6(host)
    if len(v6) == 8:
        for i in range(7):
            if v6[i] != 0:
                return False
        return v6[7] == 1
    return False


def _ipv4(text: String) -> List[Int]:
    """The four octets of a dotted-quad IPv4 address as Rust reads one (no
    leading zero in a number of two digits or more, each at most 255), or an
    empty list when `text` is not one."""
    var out = List[Int]()
    var bytes = text.as_bytes()
    var i = 0
    while True:
        var start = i
        var value = 0
        while i < len(bytes) and bytes[i] >= UInt8(ord("0")) and bytes[i] <= UInt8(ord("9")):
            value = value * 10 + Int(bytes[i]) - ord("0")
            if value > 255:
                return List[Int]()
            i += 1
        var digits = i - start
        if digits == 0 or (digits > 1 and bytes[start] == UInt8(ord("0"))):
            return List[Int]()
        out.append(value)
        if len(out) == 4:
            break
        if i >= len(bytes) or bytes[i] != UInt8(ord(".")):
            return List[Int]()
        i += 1
    if i != len(bytes):
        return List[Int]()
    return out^


def _hex_value(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b) - ord("0")
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return Int(b) - ord("a") + 10
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return Int(b) - ord("A") + 10
    return -1


def _groups(text: String) -> List[Int]:
    """The 16-bit groups of a run of `:`-separated IPv6 groups (the last may
    be an IPv4 address, which gives two); a list holding -1 when the run is
    not one. An empty run holds no group."""
    var out = List[Int]()
    if text.byte_length() == 0:
        return out^
    var pieces = text.split(":")
    for p in range(len(pieces)):
        var piece = String(pieces[p])
        if piece.find(".").or_else(-1) >= 0:
            var v4 = _ipv4(piece)
            if len(v4) != 4 or p != len(pieces) - 1:
                return [-1]
            out.append(v4[0] * 256 + v4[1])
            out.append(v4[2] * 256 + v4[3])
            continue
        var bytes = piece.as_bytes()
        if len(bytes) == 0 or len(bytes) > 4:
            return [-1]
        var value = 0
        for k in range(len(bytes)):
            var d = _hex_value(bytes[k])
            if d < 0:
                return [-1]
            value = value * 16 + d
        out.append(value)
    return out^


def _ipv6(text: String) -> List[Int]:
    """The eight groups of an IPv6 address, or an empty list when `text` is
    not one: groups of one to four hex digits, one `::` standing for a run of
    zero groups, an IPv4 address allowed last."""
    var gap = text.find("::").or_else(-1)
    var head = List[Int]()
    var tail = List[Int]()
    if gap < 0:
        head = _groups(text)
    else:
        var rest = String(text[byte=gap + 2 : text.byte_length()])
        if rest.find("::").or_else(-1) >= 0:
            return List[Int]()
        head = _groups(String(text[byte=0:gap]))
        tail = _groups(rest)
    for i in range(len(head)):
        if head[i] < 0:
            return List[Int]()
    for i in range(len(tail)):
        if tail[i] < 0:
            return List[Int]()
    if gap < 0:
        if len(head) != 8:
            return List[Int]()
        return head^
    if len(head) + len(tail) > 7:
        return List[Int]()
    var out = head.copy()
    for _ in range(8 - len(head) - len(tail)):
        out.append(0)
    for i in range(len(tail)):
        out.append(tail[i])
    return out^
