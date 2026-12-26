# =============================================================================
# url.mojo: the pieces of a `postgres://` URL, as text.
#
# The port of the splitting half of crates/js-state/src/postgres/url.rs (the
# `?` query cut into `key=value` pairs, percent-decoding) and of the part of
# the `postgres` crate's URL parser that `PostgresConfig::parse` relies on (the
# authority `[user[:password]@]host[:port][,host[:port]...]`, the path and the
# query). The rules about what a piece may hold (which keys, which port, which
# `sslmode`) are `config.mojo`'s: nothing here raises.
#
# Differences from the Rust code:
# - A key is not percent-decoded and a value is, as `url.rs` does; the `postgres`
#   crate's other checks (the host list, the port count) are done in
#   `config.mojo` on the pieces.
# - A percent-decoded value whose bytes are not UTF-8 gets U+FFFD for each lead
#   byte that does not start a well-formed sequence (Rust's
#   `decode_utf8_lossy` replaces each maximal invalid subpart).
# =============================================================================


def _sub(text: String, start: Int, stop: Int) -> String:
    """The bytes of `text` from `start` to `stop`; both are at a character
    boundary (they follow or are an ASCII byte)."""
    return String(text[byte=start:stop])


def find_byte(text: String, byte: UInt8, start: Int = 0) -> Int:
    """The index of the first `byte` of `text` at or after `start`, -1 when
    there is none."""
    var b = text.as_bytes()
    for i in range(start, len(b)):
        if b[i] == byte:
            return i
    return -1


def _hex_value(c: UInt8) -> Int:
    """The value of the hex digit `c`, -1 when it is none."""
    if c >= UInt8(ord("0")) and c <= UInt8(ord("9")):
        return Int(c) - ord("0")
    if c >= UInt8(ord("a")) and c <= UInt8(ord("f")):
        return Int(c) - ord("a") + 10
    if c >= UInt8(ord("A")) and c <= UInt8(ord("F")):
        return Int(c) - ord("A") + 10
    return -1


def _is_cont(c: UInt8) -> Bool:
    """Whether `c` is a UTF-8 continuation byte."""
    return c >= UInt8(0x80) and c <= UInt8(0xBF)


def _sequence_length(raw: List[UInt8], i: Int) -> Int:
    """The length of the well-formed UTF-8 sequence that starts at `i`
    (1 for ASCII), 0 when what starts there is not one."""
    var n = len(raw)
    var c = raw[i]
    if c < UInt8(0x80):
        return 1
    var need = 0
    var low = UInt8(0x80)
    var high = UInt8(0xBF)
    if c >= UInt8(0xC2) and c <= UInt8(0xDF):
        need = 1
    elif c >= UInt8(0xE0) and c <= UInt8(0xEF):
        need = 2
        if c == UInt8(0xE0):
            low = UInt8(0xA0)
        if c == UInt8(0xED):
            high = UInt8(0x9F)
    elif c >= UInt8(0xF0) and c <= UInt8(0xF4):
        need = 3
        if c == UInt8(0xF0):
            low = UInt8(0x90)
        if c == UInt8(0xF4):
            high = UInt8(0x8F)
    else:
        return 0
    if i + need > n - 1:
        return 0
    if raw[i + 1] < low or raw[i + 1] > high:
        return 0
    for k in range(2, need + 1):
        if not _is_cont(raw[i + k]):
            return 0
    return need + 1


def _lossy(raw: List[UInt8]) -> String:
    """`raw` as text, U+FFFD in place of each byte that does not start a
    well-formed UTF-8 sequence."""
    var out = List[UInt8]()
    var i = 0
    while i < len(raw):
        var n = _sequence_length(raw, i)
        if n == 0:
            out.append(UInt8(0xEF))
            out.append(UInt8(0xBF))
            out.append(UInt8(0xBD))
            i += 1
        else:
            for k in range(n):
                out.append(raw[i + k])
            i += n
    # Only whole well-formed sequences and U+FFFD were copied.
    return String(unsafe_from_utf8=Span(out))


def percent_decode(value: String) -> String:
    """`value` with each `%XX` replaced by its byte; a `%` not followed by two
    hex digits is kept as it is. Bytes that are not UTF-8 are replaced
    (see the banner)."""
    var b = value.as_bytes()
    var raw = List[UInt8]()
    var i = 0
    while i < len(b):
        if b[i] == UInt8(ord("%")) and i + 2 < len(b):
            var hi = _hex_value(b[i + 1])
            var lo = _hex_value(b[i + 2])
            if hi >= 0 and lo >= 0:
                raw.append(UInt8(hi * 16 + lo))
                i += 3
                continue
        raw.append(b[i])
        i += 1
    return _lossy(raw)


struct Pieces(Copyable, Movable):
    """A URL cut into its parts, each as written (not decoded): what follows
    the scheme is `[userinfo@]hosts[/path][?query]`."""

    # What precedes the last `@` of the authority, `None` with no `@`.
    var userinfo: Optional[String]
    # The authority after the `@`: one or more `host[:port]` joined by `,`.
    var hosts: String
    # What follows the first `/` after the authority, up to the `?`.
    var path: String
    # What follows the first `?`.
    var query: String

    def __init__(
        out self,
        var userinfo: Optional[String],
        var hosts: String,
        var path: String,
        var query: String,
    ):
        self.userinfo = userinfo^
        self.hosts = hosts^
        self.path = path^
        self.query = query^


def split_url(rest: String) -> Pieces:
    """Cuts `rest`, the URL after `postgres://` or `postgresql://`, into
    authority, path and query."""
    var b = rest.as_bytes()
    var n = len(b)
    var end = n
    for i in range(n):
        if b[i] == UInt8(ord("/")) or b[i] == UInt8(ord("?")):
            end = i
            break
    var path = String()
    var query = String()
    if end < n:
        var q_from = end
        if b[end] == UInt8(ord("/")):
            var q = find_byte(rest, UInt8(ord("?")), end + 1)
            if q < 0:
                path = _sub(rest, end + 1, n)
                q_from = n
            else:
                path = _sub(rest, end + 1, q)
                q_from = q
        if q_from < n:
            query = _sub(rest, q_from + 1, n)
    var authority = _sub(rest, 0, end)
    var at = -1
    var ab = authority.as_bytes()
    for i in range(len(ab)):
        if ab[i] == UInt8(ord("@")):
            at = i
    if at < 0:
        return Pieces(None, authority^, path^, query^)
    return Pieces(
        Optional[String](_sub(authority, 0, at)),
        _sub(authority, at + 1, len(ab)),
        path^,
        query^,
    )


struct Pair(Copyable, Movable):
    """A `key=value` of a query (the value is empty when the pair has no
    `=`); neither is decoded."""

    var key: String
    var value: String

    def __init__(out self, var key: String, var value: String):
        self.key = key^
        self.value = value^


def query_pairs(query: String) -> List[Pair]:
    """The pairs of `query`, cut at `&`, empty pairs left out, each cut at
    its first `=`."""
    var out = List[Pair]()
    var b = query.as_bytes()
    var n = len(b)
    var start = 0
    for i in range(n + 1):
        if i == n or b[i] == UInt8(ord("&")):
            if i > start:
                var pair = _sub(query, start, i)
                var eq = find_byte(pair, UInt8(ord("=")))
                if eq < 0:
                    out.append(Pair(pair^, String()))
                else:
                    out.append(
                        Pair(
                            _sub(pair, 0, eq),
                            _sub(pair, eq + 1, len(pair.as_bytes())),
                        )
                    )
            start = i + 1
    return out^


struct HostPort(Copyable, Movable):
    """One `host[:port]` of the authority: the host (without the brackets of
    an IPv6 address) and the port as written, `None` when there is none."""

    var host: String
    var port: Optional[String]

    def __init__(out self, var host: String, var port: Optional[String]):
        self.host = host^
        self.port = port^


def split_hosts(hosts: String) -> List[String]:
    """The entries of the host list `hosts`, cut at `,`."""
    var out = List[String]()
    var b = hosts.as_bytes()
    var start = 0
    for i in range(len(b) + 1):
        if i == len(b) or b[i] == UInt8(ord(",")):
            out.append(_sub(hosts, start, i))
            start = i + 1
    return out^


def host_port(entry: String) -> HostPort:
    """Cuts `entry` (`host`, `host:port`, `[v6]` or `[v6]:port`) into host and
    port."""
    var b = entry.as_bytes()
    var n = len(b)
    if n > 0 and b[0] == UInt8(ord("[")):
        var close = find_byte(entry, UInt8(ord("]")))
        if close > 0:
            var after = close + 1
            if after < n and b[after] == UInt8(ord(":")):
                return HostPort(
                    _sub(entry, 1, close),
                    Optional[String](_sub(entry, after + 1, n)),
                )
            return HostPort(_sub(entry, 1, close), None)
    var colon = -1
    for i in range(n):
        if b[i] == UInt8(ord(":")):
            colon = i
    if colon < 0:
        return HostPort(entry.copy(), None)
    return HostPort(
        _sub(entry, 0, colon), Optional[String](_sub(entry, colon + 1, n))
    )


def parse_port(text: String) -> Optional[UInt16]:
    """`text` as a port from 1 to 65535: only digits, no sign, no blanks.
    `None` otherwise."""
    var b = text.as_bytes()
    if len(b) == 0 or len(b) > 5:
        return None
    var value = 0
    for i in range(len(b)):
        if b[i] < UInt8(ord("0")) or b[i] > UInt8(ord("9")):
            return None
        value = value * 10 + Int(b[i]) - ord("0")
    if value < 1 or value > 65535:
        return None
    return Optional[UInt16](UInt16(value))
