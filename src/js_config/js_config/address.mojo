# =============================================================================
# address.mojo: a socket address as Rust's `SocketAddr` reads and writes it.
#
# The reader is the port of std's `SocketAddr::from_str` (library/core/src/net/
# parser.rs): an IPv4 address is four decimal parts of 0 to 255, at most three
# digits each, and no leading zero (`01` is refused), then `:` and a decimal
# port of 0 to 65535 (leading zeros allowed); an IPv6 address is written in
# brackets, groups of up to four hex digits, one `::` that stands for one or
# more groups of zeros, an IPv4 address as its last two groups, and an optional
# `%` and a decimal `u32` scope before the `]`, then `:` and the port. The
# writer is std's `Display`: IPv6 in lower case hex, the longest run of two or
# more zero groups (the first of equals) written `::`, an IPv4-mapped address as
# `::ffff:a.b.c.d`, and a scope written `%<n>` when it is not zero.
#
# `is_private_address` is `is_private_address` of config.rs.
# =============================================================================

from js_config.refusal import BadValue


struct _Cursor(Copyable, Movable):
    """The bytes of an address text and the place the reader is at, as std's
    `Parser`. Every reader that fails leaves the place where it found it."""

    var b: List[UInt8]
    var pos: Int
    var ipv4_tail: Bool

    def __init__(out self, text: String):
        self.b = List[UInt8]()
        var span = text.as_bytes()
        for i in range(len(span)):
            self.b.append(span[i])
        self.pos = 0
        self.ipv4_tail = False

    def peek(self) -> Int:
        """The byte at the place, or -1 at the end."""
        if self.pos < len(self.b):
            return Int(self.b[self.pos])
        return -1

    def eat(mut self, c: Int) -> Bool:
        """Moves past the byte `c` and says so when it is next."""
        if self.peek() == c:
            self.pos += 1
            return True
        return False

    def at_end(self) -> Bool:
        return self.pos >= len(self.b)

    def number(
        mut self, radix: Int, max_digits: Int, zero_prefix: Bool, limit: UInt64
    ) -> Optional[UInt64]:
        """A number of `radix` of at most `max_digits` digits (-1: any), no
        more than `limit`, with a leading zero only when `zero_prefix`."""
        var start = self.pos
        var result = UInt64(0)
        var count = 0
        var leading_zero = self.peek() == ord("0")
        while True:
            var d = _digit(self.peek(), radix)
            if d < 0:
                break
            self.pos += 1
            result = result * UInt64(radix) + UInt64(d)
            if result > limit:
                self.pos = start
                return None
            count += 1
            if max_digits >= 0 and count > max_digits:
                self.pos = start
                return None
        if count == 0:
            self.pos = start
            return None
        if not zero_prefix and leading_zero and count > 1:
            self.pos = start
            return None
        return result

    def ipv4(mut self) -> Optional[List[UInt8]]:
        """Four decimal parts of 0 to 255 split by points."""
        var start = self.pos
        var octets = List[UInt8]()
        for i in range(4):
            if i > 0 and not self.eat(ord(".")):
                self.pos = start
                return None
            var part = self.number(10, 3, False, 255)
            if not part:
                self.pos = start
                return None
            octets.append(UInt8(part.value()))
        return octets^

    def groups(mut self, limit: Int, mut slots: List[UInt16]) -> Int:
        """Reads up to `limit` groups of an IPv6 address into `slots`, an
        IPv4 address standing for the last two; says how many were read and
        sets `ipv4_tail` when the last two were an IPv4 address."""
        for i in range(limit):
            if i < limit - 1:
                var mark = self.pos
                var sep = True
                if i > 0:
                    sep = self.eat(ord(":"))
                if sep:
                    var v4 = self.ipv4()
                    if v4:
                        var four = v4.value().copy()
                        slots[i] = (UInt16(four[0]) << 8) | UInt16(four[1])
                        slots[i + 1] = (UInt16(four[2]) << 8) | UInt16(four[3])
                        self.ipv4_tail = True
                        return i + 2
                self.pos = mark
            var begin = self.pos
            if i > 0 and not self.eat(ord(":")):
                self.pos = begin
                return i
            var group = self.number(16, 4, True, 65535)
            if not group:
                self.pos = begin
                return i
            slots[i] = UInt16(group.value())
        return limit

    def ipv6(mut self) -> Optional[List[UInt16]]:
        """Eight groups of an IPv6 address, as std's `read_ipv6_addr`."""
        var start = self.pos
        var head = List[UInt16]()
        for _ in range(8):
            head.append(0)
        self.ipv4_tail = False
        var head_size = self.groups(8, head)
        if head_size == 8:
            return head^
        if self.ipv4_tail:
            self.pos = start
            return None
        if not self.eat(ord(":")) or not self.eat(ord(":")):
            self.pos = start
            return None
        var tail = List[UInt16]()
        for _ in range(7):
            tail.append(0)
        var limit = 8 - (head_size + 1)
        var tail_size = self.groups(limit, tail)
        for i in range(tail_size):
            head[8 - tail_size + i] = tail[i]
        return head^


def _digit(c: Int, radix: Int) -> Int:
    """The value of the digit byte `c` in `radix` (10 or 16); -1 for none."""
    var v = -1
    if c >= ord("0") and c <= ord("9"):
        v = c - ord("0")
    elif radix == 16 and c >= ord("a") and c <= ord("f"):
        v = c - ord("a") + 10
    elif radix == 16 and c >= ord("A") and c <= ord("F"):
        v = c - ord("A") + 10
    if v >= radix:
        return -1
    return v


def _hex(v: Int) -> String:
    """`v` (0 to 65535) in lower case hex with no leading zero."""
    if v == 0:
        return String("0")
    var digits = List[Int]()
    var rest = v
    while rest > 0:
        digits.append(rest % 16)
        rest = rest // 16
    var out = String()
    var i = len(digits) - 1
    while i >= 0:
        var d = digits[i]
        if d < 10:
            out += chr(ord("0") + d)
        else:
            out += chr(ord("a") + d - 10)
        i -= 1
    return out^


def _v4_text(ip: List[UInt8], at: Int) -> String:
    """The four bytes of `ip` from `at` written as an IPv4 address."""
    return (
        String(Int(ip[at]))
        + "."
        + String(Int(ip[at + 1]))
        + "."
        + String(Int(ip[at + 2]))
        + "."
        + String(Int(ip[at + 3]))
    )


def _segment(ip: List[UInt8], i: Int) -> Int:
    """Group `i` (0 to 7) of the 16 bytes of an IPv6 address."""
    return (Int(ip[2 * i]) << 8) | Int(ip[2 * i + 1])


def _is_mapped(ip: List[UInt8]) -> Bool:
    """Whether the 16 bytes are `::ffff:a.b.c.d`."""
    for i in range(10):
        if ip[i] != 0:
            return False
    return ip[10] == 0xFF and ip[11] == 0xFF


def _v6_text(ip: List[UInt8]) -> String:
    """The 16 bytes written as std writes an `Ipv6Addr`."""
    if _is_mapped(ip):
        return String("::ffff:") + _v4_text(ip, 12)
    # The first longest run of two or more zero groups.
    var best_start = 0
    var best_len = 0
    var run_start = 0
    var run_len = 0
    for i in range(8):
        if _segment(ip, i) == 0:
            if run_len == 0:
                run_start = i
            run_len += 1
            if run_len > best_len:
                best_start = run_start
                best_len = run_len
        else:
            run_len = 0
    var out = String()
    if best_len > 1:
        for i in range(best_start):
            if i > 0:
                out += ":"
            out += _hex(_segment(ip, i))
        out += "::"
        for i in range(best_start + best_len, 8):
            if i > best_start + best_len:
                out += ":"
            out += _hex(_segment(ip, i))
        return out^
    for i in range(8):
        if i > 0:
            out += ":"
        out += _hex(_segment(ip, i))
    return out^


struct SocketAddr(Copyable, Movable, Equatable, Writable):
    """An IPv4 or IPv6 address and a port, read and written as Rust's
    `SocketAddr` (`1.2.3.4:80`, `[::1]:80`, `[fe80::1%2]:80`)."""

    var _v6: Bool
    var _ip: List[UInt8]
    var _port: UInt16
    var _scope: UInt32

    def __init__(
        out self, *, v6: Bool, ip: List[UInt8], port: UInt16, scope: UInt32
    ):
        """An address of the 4 (IPv4) or 16 (IPv6) bytes `ip`, a port, and
        the scope of an IPv6 address (0 for none)."""
        self._v6 = v6
        self._ip = ip.copy()
        self._port = port
        self._scope = scope

    @staticmethod
    def parse(text: String) raises BadValue -> SocketAddr:
        """The address `text` writes, as Rust's `SocketAddr::from_str` reads
        it. Any other text is refused with `invalid socket address syntax`."""
        var cur = _Cursor(text)
        var v4 = cur.ipv4()
        if v4:
            if cur.eat(ord(":")):
                var port = cur.number(10, -1, True, 65535)
                if port and cur.at_end():
                    return SocketAddr(
                        v6=False,
                        ip=v4.value(),
                        port=UInt16(port.value()),
                        scope=UInt32(0),
                    )
        cur = _Cursor(text)
        if cur.eat(ord("[")):
            var groups = cur.ipv6()
            if groups:
                var scope = UInt64(0)
                var at_scope = cur.pos
                if cur.eat(ord("%")):
                    var found = cur.number(10, -1, True, 4294967295)
                    if found:
                        scope = found.value()
                    else:
                        cur.pos = at_scope
                if cur.eat(ord("]")) and cur.eat(ord(":")):
                    var port = cur.number(10, -1, True, 65535)
                    if port and cur.at_end():
                        var ip = List[UInt8]()
                        for g in groups.value():
                            ip.append(UInt8(Int(g) >> 8))
                            ip.append(UInt8(Int(g) & 0xFF))
                        return SocketAddr(
                            v6=True,
                            ip=ip^,
                            port=UInt16(port.value()),
                            scope=UInt32(scope),
                        )
        raise BadValue(String("invalid socket address syntax"))

    def port(self) -> UInt16:
        """The port."""
        return self._port

    def is_ipv4(self) -> Bool:
        """Whether the address is an IPv4 one."""
        return not self._v6

    def is_loopback(self) -> Bool:
        """Whether the address is 127.0.0.0/8 or `::1`."""
        if not self._v6:
            return self._ip[0] == 127
        for i in range(15):
            if self._ip[i] != 0:
                return False
        return self._ip[15] == 1

    def is_unspecified(self) -> Bool:
        """Whether the address is `0.0.0.0` or `::`."""
        for i in range(len(self._ip)):
            if self._ip[i] != 0:
                return False
        return True

    def ip_text(self) -> String:
        """The address alone, without the port (and without brackets)."""
        if self._v6:
            return _v6_text(self._ip)
        return _v4_text(self._ip, 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._v6 == other._v6
            and self._ip == other._ip
            and self._port == other._port
            and self._scope == other._scope
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if not self._v6:
            writer.write(self.ip_text(), ":", self._port)
            return
        writer.write("[", self.ip_text())
        if self._scope != 0:
            writer.write("%", self._scope)
        writer.write("]:", self._port)


def _v4_private(ip: List[UInt8], at: Int) -> Bool:
    """Whether the IPv4 address at `at` is loopback, private (10/8, 172.16/12,
    192.168/16), link-local (169.254/16), unspecified or in the shared range
    100.64/10."""
    var a = Int(ip[at])
    var b = Int(ip[at + 1])
    if a == 127 or a == 10:
        return True
    if a == 0 and b == 0 and ip[at + 2] == 0 and ip[at + 3] == 0:
        return True
    if a == 172 and (b & 0xF0) == 16:
        return True
    if a == 192 and b == 168:
        return True
    if a == 169 and b == 254:
        return True
    if a == 100 and (b & 0xC0) == 64:
        return True
    return False


def is_private_address(addr: SocketAddr) -> Bool:
    """Whether the address of `addr` is one only a private network reaches:
    the loopback, the private ranges (10/8, 172.16/12, 192.168/16 and
    fc00::/7), link-local addresses, the shared range of a tailnet
    (100.64/10), the unspecified address, and an IPv4-mapped IPv6 address of
    one of those. Anything else is public."""
    if not addr._v6:
        return _v4_private(addr._ip, 0)
    var first = _segment(addr._ip, 0)
    if (first & 0xFE00) == 0xFC00 or (first & 0xFFC0) == 0xFE80:
        return True
    if addr.is_loopback() or addr.is_unspecified():
        return True
    if _is_mapped(addr._ip):
        return _v4_private(addr._ip, 12)
    return False
