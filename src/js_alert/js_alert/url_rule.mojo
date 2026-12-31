# =============================================================================
# url_rule.mojo: which URLs the webhook and the watcher may dial.
#
# The port of `check` and `loopback` of crates/js-alert/src/http.rs. What
# differs from the Rust crate: `UrlError` and `Plain` are structs of constants
# (as `NameDefect` of js_bundle), and the address literals are read by the
# parsers below, which follow what Rust's `SocketAddr` and `IpAddr` accept: a
# dotted quad without a leading zero, groups of one to four hex digits with one
# `::`, a bracketed IPv6 address with a port and an optional `%<digits>` scope id, a port of 0 to 65535. There is no
# `localhost` arm: a name is not a literal.
# =============================================================================


struct Plain(ImplicitlyCopyable, Copyable, Equatable, Movable):
    """Whether plain `http://` may name any address."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Only a loopback address literal: what is sent may hold a secret.
    comptime LoopbackOnly = Plain(_v=0)
    # Any address: what is sent holds no secret.
    comptime Any = Plain(_v=1)

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same rule."""
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different rules."""
        return self._v != other._v


struct UrlError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a URL was refused. None of them repeats the URL: it may hold a
    secret path. It writes the message of the Rust error."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # The URL does not start with `https://` or `http://`.
    comptime Scheme = UrlError(_v=0)
    # The URL has no host, a space or control character, a user, or a fragment.
    comptime Shape = UrlError(_v=1)
    # A plain `http://` URL names an address that is not on the loopback interface.
    comptime PlainHttp = UrlError(_v=2)

    def message(self) -> StaticString:
        """The message of the refusal."""
        if self == Self.Scheme:
            return "the URL must start with https:// or http://"
        elif self == Self.Shape:
            return "the URL needs a host and no space, control character, user or fragment"
        return "plain http is accepted for a loopback address only"

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same refusal."""
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different refusals."""
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message())


def _starts_with(bytes: Span[UInt8, _], prefix: StringLiteral) -> Bool:
    var want = prefix.as_bytes()
    if len(bytes) < len(want):
        return False
    for i in range(len(want)):
        if bytes[i] != want[i]:
            return False
    return True


def check(url: String, plain: Plain) raises UrlError -> Bool:
    """Checks `url` and says whether it is `https`. The URL starts with
    `https://` or `http://`, has an authority (up to the first `/` or `?`)
    that is not empty and holds no `@`, and holds no ASCII control character,
    space or `#` anywhere. With `Plain.LoopbackOnly` a plain `http://` URL
    must name an address literal on the loopback interface.

    Raises the `UrlError` naming the rule broken."""
    var bytes = url.as_bytes()
    var https = False
    var start = 0
    if _starts_with(bytes, "https://"):
        https = True
        start = 8
    elif _starts_with(bytes, "http://"):
        start = 7
    else:
        raise UrlError.Scheme
    var end = start
    while end < len(bytes) and bytes[end] != UInt8(ord("/")) and bytes[end] != UInt8(ord("?")):
        end += 1
    var has_user = False
    for i in range(start, end):
        if bytes[i] == UInt8(ord("@")):
            has_user = True
    var odd = False
    for i in range(len(bytes)):
        var b = bytes[i]
        if b < UInt8(32) or b == UInt8(127) or b == UInt8(ord(" ")) or b == UInt8(ord("#")):
            odd = True
    if end == start or has_user or odd:
        raise UrlError.Shape
    if not https and plain == Plain.LoopbackOnly:
        if not is_loopback_authority(String(url[byte=start:end])):
            raise UrlError.PlainHttp
    return https


def is_loopback_authority(authority: String) -> Bool:
    """Whether `authority` is an IP address literal on the loopback interface:
    a socket address (`127.0.0.1:7300`, `[::1]:8080`) or a bare address
    (`127.0.0.1`, `::1`) that is in 127.0.0.0/8 or is `::1`. A name is not a
    literal, and a bracketed address needs its port."""
    var bytes = authority.as_bytes()
    if len(bytes) > 0 and bytes[0] == UInt8(ord("[")):
        var close = authority.find("]").or_else(-1)
        if close > 0:
            var rest = String(authority[byte = close + 1 : authority.byte_length()])
            var inside = String(authority[byte=1:close])
            if _port_after_colon(rest):
                return _v6_loopback(_ipv6(_without_scope_id(inside)))
        return False
    var colon = authority.find(":").or_else(-1)
    if colon >= 0 and authority.find(":", colon + 1).or_else(-1) < 0:
        var host = String(authority[byte=0:colon])
        var port = String(authority[byte=colon:authority.byte_length()])
        var v4 = _ipv4(host)
        if len(v4) == 4 and _port_after_colon(port):
            return v4[0] == 127
    var v4 = _ipv4(authority)
    if len(v4) == 4:
        return v4[0] == 127
    return _v6_loopback(_ipv6(authority))


def _without_scope_id(inside: String) -> String:
    """`inside` (the text in brackets) without a `%<digits>` scope id, which
    Rust's `SocketAddr` reads after the address (one or more decimal digits
    that fit a `u32`). Text with any other `%` suffix comes back unchanged, and
    is then no address."""
    var at = inside.find("%").or_else(-1)
    if at < 0:
        return inside
    var bytes = inside.as_bytes()
    var value = 0
    for i in range(at + 1, len(bytes)):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return inside
        value = value * 10 + Int(b) - ord("0")
        if value > 4294967295:
            return inside
    if at + 1 == len(bytes):
        return inside
    return String(inside[byte=0:at])


def _v6_loopback(groups: List[Int]) -> Bool:
    if len(groups) != 8:
        return False
    for i in range(7):
        if groups[i] != 0:
            return False
    return groups[7] == 1


def _port_after_colon(text: String) -> Bool:
    """Whether `text` is `:` and a port of 0 to 65535 in decimal digits."""
    var bytes = text.as_bytes()
    if len(bytes) < 2 or bytes[0] != UInt8(ord(":")):
        return False
    var port = 0
    for i in range(1, len(bytes)):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return False
        port = port * 10 + Int(b) - ord("0")
        if port > 65535:
            return False
    return True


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
        var rest = String(text[byte = gap + 2 : text.byte_length()])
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
