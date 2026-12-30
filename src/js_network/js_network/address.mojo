# =============================================================================
# address.mojo: the rules for the texts the Tailscale client puts in a request:
# the base URL of the API, a loopback host, a path segment and a cut error
# text; and the rule the default mode applies to the URL it advertises.
#
# The port of the helpers of `tailscale_api.rs` of `crates/js-lease-server/src/
# network` (`path_segment`, `loopback`, `cut` and the URL part of `new`) and of
# the URL check of `default.rs`. The IPv4 and IPv6 readers follow what Rust's
# `IpAddr` accepts.
# =============================================================================

from .error import NetworkError

# The longest error text kept, in characters.
comptime QUOTED: Int = 200

comptime _BAD_URL: StaticString = (
    "api_url must be https://host[:port], or http:// with a loopback host, with no path or credentials"
)


def path_segment(text: String) -> Bool:
    """Whether `text` can stand as one segment of a path: letters, digits,
    `.`, `_` and `-`, and not empty."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    for b in bytes:
        var letter = (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)
        var digit = b >= 0x30 and b <= 0x39
        if not (letter or digit or b == 0x2E or b == 0x5F or b == 0x2D):
            return False
    return True


def cut(text: String, max: Int = QUOTED) -> String:
    """`text` cut to its first `max` characters (code points), for an error
    that quotes an answer."""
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


def _port(text: String) -> Bool:
    """Whether `text` is a port: one to five digits, at most 65535."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 5:
        return False
    var n = 0
    for b in bytes:
        if b < 0x30 or b > 0x39:
            return False
        n = n * 10 + Int(b - 0x30)
    return n <= 65535


def _v4(text: String) -> Optional[List[Int]]:
    """The four numbers of an IPv4 address in dotted form, as Rust reads one:
    each of one to three digits, no leading zero, at most 255."""
    var parts = text.split(".")
    if len(parts) != 4:
        return None
    var found = List[Int]()
    for part in parts:
        var bytes = part.as_bytes()
        if len(bytes) < 1 or len(bytes) > 3 or (len(bytes) > 1 and bytes[0] == 0x30):
            return None
        var n = 0
        for b in bytes:
            if b < 0x30 or b > 0x39:
                return None
            n = n * 10 + Int(b - 0x30)
        if n > 255:
            return None
        found.append(n)
    return found^


def _hex_group(text: String) -> Int:
    """The value of a group of one to four hex digits, or -1."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 4:
        return -1
    var n = 0
    for b in bytes:
        var digit = -1
        if b >= 0x30 and b <= 0x39:
            digit = Int(b - 0x30)
        elif b >= 0x61 and b <= 0x66:
            digit = Int(b - 0x61) + 10
        elif b >= 0x41 and b <= 0x46:
            digit = Int(b - 0x41) + 10
        if digit < 0:
            return -1
        n = n * 16 + digit
    return n


def _groups(text: String) -> Optional[List[Int]]:
    """The 16-bit groups written by `text`, a run of colon separated hex
    groups that may end in an IPv4 address; none when it is not one."""
    var found = List[Int]()
    if text.byte_length() == 0:
        return found^
    var parts = text.split(":")
    for i in range(len(parts)):
        var part = String(parts[i])
        if i == len(parts) - 1 and part.find(".") >= 0:
            var v4 = _v4(part)
            if not v4:
                return None
            found.append(v4.value()[0] * 256 + v4.value()[1])
            found.append(v4.value()[2] * 256 + v4.value()[3])
            continue
        var group = _hex_group(part)
        if group < 0:
            return None
        found.append(group)
    return found^


def _is_v6_loopback(text: String) -> Bool:
    """Whether `text` is an IPv6 address, as Rust reads one, that is `::1`."""
    var halves = text.split("::")
    if len(halves) > 2:
        return False
    var found = List[Int]()
    if len(halves) == 1:
        var all = _groups(String(halves[0]))
        if not all or len(all.value()) != 8:
            return False
        found = all.take()
    else:
        var head = _groups(String(halves[0]))
        var tail = _groups(String(halves[1]))
        if not head or not tail or len(head.value()) + len(tail.value()) > 7:
            return False
        found = head.take()
        for _ in range(8 - len(found) - len(tail.value())):
            found.append(0)
        found.extend(tail.take())
    for i in range(7):
        if found[i] != 0:
            return False
    return found[7] == 1


def is_loopback(host: String) -> Bool:
    """Whether `host` is `localhost` or an address on the loopback interface:
    one of `127.0.0.0/8` or `::1`, the IPv6 one bracketed or bare."""
    if host == "localhost":
        return True
    var bytes = host.as_bytes()
    var start = 0
    var end = len(bytes)
    while start < end and bytes[start] == 0x5B:
        start += 1
    while end > start and bytes[end - 1] == 0x5D:
        end -= 1
    var bare = String(unsafe_from_utf8=bytes[start:end])
    if bare.find(":") >= 0:
        return _is_v6_loopback(bare)
    var v4 = _v4(bare)
    return Bool(v4) and v4.value()[0] == 127


def _host_of(authority: String) -> Optional[String]:
    """The host of `host[:port]`, an IPv6 host with its brackets; none when
    the host is empty or the port is not a port."""
    var bytes = authority.as_bytes()
    var host = authority
    var port = String()
    if len(bytes) > 0 and bytes[0] == 0x5B:
        var close = authority.find("]")
        if close < 0:
            return None
        host = String(authority[byte=0 : close + 1])
        var after = String(authority[byte = close + 1 : authority.byte_length()])
        if after.byte_length() > 0:
            if not after.startswith(":"):
                return None
            port = String(after[byte = 1 : after.byte_length()])
            if not _port(port):
                return None
    else:
        var colon = authority.rfind(":")
        if colon >= 0:
            host = String(authority[byte=0:colon])
            port = String(authority[byte = colon + 1 : authority.byte_length()])
            if not _port(port):
                return None
    if host.byte_length() == 0:
        return None
    return host^


def _clean(authority: String) -> Bool:
    """Whether `authority` holds no control character, space, `/`, `?`, `#`,
    `@` or `\\`."""
    for b in authority.as_bytes():
        if b <= 0x20 or b == 0x7F or b == 0x2F or b == 0x3F or b == 0x23 or b == 0x40 or b == 0x5C:
            return False
    return True


struct Base(Copyable, Movable):
    """A base URL that was accepted."""

    # Whether the client speaks TLS.
    var https: Bool
    # `scheme://host[:port]`, as given: no path, no query, no credentials.
    var base: String

    def __init__(out self, https: Bool, var base: String):
        self.https = https
        self.base = base^


def _scheme_len(url: String) -> Int:
    """The length of the leading `https://` (8) or `http://` (7), the scheme
    in any letter case, as `hyper::Uri` reads it; 0 when `url` starts with
    neither."""
    var lower = String()
    var bytes = url.as_bytes()
    for i in range(min(len(bytes), 8)):
        var b = bytes[i]
        if b >= 0x41 and b <= 0x5A:
            b += 0x20
        lower += chr(Int(b))
    if lower.startswith("https://"):
        return 8
    if lower.startswith("http://"):
        return 7
    return 0


def parse_base(url: String) raises NetworkError -> Base:
    """The base `url`: `https://host[:port]`, or `http://` with a loopback
    host, with nothing after the authority and no `user:password@` before it.
    The scheme may be in any letter case; the base keeps it in lower case.
    Raises `NetworkError.misconfigured` for any other text; the message does
    not repeat `url`, which may carry a password."""
    var n = _scheme_len(url)
    if n == 0:
        raise NetworkError.misconfigured(String(_BAD_URL))
    var https = n == 8
    var authority = String(url[byte = n : url.byte_length()])
    if not _clean(authority):
        raise NetworkError.misconfigured(String(_BAD_URL))
    var host = _host_of(authority)
    if not host:
        raise NetworkError.misconfigured(String(_BAD_URL))
    if not https and not is_loopback(host.value()):
        raise NetworkError.misconfigured(String(_BAD_URL))
    var scheme = String("https://") if https else String("http://")
    return Base(https, scheme + authority)


def has_http_host(url: String) -> Bool:
    """Whether `url` is an `http` or `https` URL (the scheme in any letter
    case) with a host, and a port that is a port when it has one; what follows
    the authority is not looked at."""
    var n = _scheme_len(url)
    if n == 0:
        return False
    for b in url.as_bytes():
        if b <= 0x20 or b == 0x7F:
            return False
    var rest = String(url[byte = n : url.byte_length()])
    var end = rest.byte_length()
    for i in range(end):
        var b = rest.as_bytes()[i]
        if b == 0x2F or b == 0x3F or b == 0x23:
            end = i
            break
    var authority = String(rest[byte=0:end])
    var at = authority.rfind("@")
    var hostport = String(authority[byte = at + 1 : authority.byte_length()])
    return Bool(_host_of(hostport))
