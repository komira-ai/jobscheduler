# =============================================================================
# ipv4.mojo: the IPv4 address, the network and the socket address the settings read.
#
# The Rust crate reads these from `std::net` (`Ipv4Addr::from_str`, `Ipv4Addr::is_private`, `SocketAddr::from_str` and its
# `Display`). This package depends on no other package of this repository, so it carries its own readers, held to the
# rules of the standard library by tests/test_ipv4.mojo: exactly four decimal parts of one to three digits with no
# leading zero, each at most 255; a socket address as `ip:port` or `[ip6]:port` (an IPv6 address with at most one `::`,
# an IPv4 tail, an optional `%` scope id), written back the way Rust writes it.
# =============================================================================


from ._text import _hex_of


struct Ipv4(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """An IPv4 address."""

    var _v: UInt32

    def __init__(out self, *, _v: UInt32):
        self._v = _v

    @staticmethod
    def new(a: Int, b: Int, c: Int, d: Int) -> Self:
        """The address `a.b.c.d`."""
        return Self(_v=(UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d))

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """`text` as `Ipv4Addr::from_str` reads it: four decimal parts of one to three digits, no leading zero except
        a lone `0`, each at most 255."""
        var bytes = List[UInt8]()
        bytes.extend(text.as_bytes())
        var got = _read_ipv4(bytes, 0)
        if got.end != len(bytes) or got.end < 0:
            return None
        return Optional[Self](Self(_v=UInt32(got.value)))

    def value(self) -> UInt32:
        """The address as a number, the first part the most significant."""
        return self._v

    def is_private(self) -> Bool:
        """Whether the address is in 10/8, 172.16/12 or 192.168/16."""
        var a = Int(self._v >> 24)
        var b = Int((self._v >> 16) & 255)
        return a == 10 or (a == 172 and b >= 16 and b <= 31) or (a == 192 and b == 168)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v


    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            Int(self._v >> 24), ".", Int((self._v >> 16) & 255), ".", Int((self._v >> 8) & 255), ".", Int(self._v & 255)
        )


def lan_address(text: String) -> Optional[Ipv4]:
    """A private LAN address: one of the RFC 1918 ranges."""
    var a = Ipv4.parse(text)
    if a and a.value().is_private():
        return a
    return None


struct Cidr(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """A network, `a.b.c.d/bits`. `MdmConfig.parse` takes 8 to 30 bits; `contains` is defined for 0 to 32."""

    var addr: Ipv4
    """The network address."""
    var bits: UInt8
    """The prefix length."""

    def __init__(out self, addr: Ipv4, bits: UInt8):
        self.addr = addr.copy()
        self.bits = bits

    def contains(self, a: Ipv4) -> Bool:
        """Whether `a` is inside the network."""
        var kept = UInt64(self.bits)
        if kept > 32:
            kept = 32
        var mask = (UInt64(0xFFFFFFFF) << (32 - kept)) & UInt64(0xFFFFFFFF)
        return (UInt64(a.value()) & mask) == (UInt64(self.addr.value()) & mask)

    def __eq__(self, other: Self) -> Bool:
        return self.addr == other.addr and self.bits == other.bits


    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.addr, "/", Int(self.bits))


struct _Num(Copyable, Movable):
    """The number a reader took and where it stopped; `end` is -1 when it took none."""

    var value: UInt64
    var end: Int

    def __init__(out self, value: UInt64, end: Int):
        self.value = value
        self.end = end


def _digit(b: UInt8, radix: Int) -> Int:
    """The value of the digit `b` in `radix` (10 or 16), or -1."""
    if b >= 48 and b <= 57:
        return Int(b) - 48
    if radix == 16 and b >= 97 and b <= 102:
        return Int(b) - 87
    if radix == 16 and b >= 65 and b <= 70:
        return Int(b) - 55
    return -1


def _read_number(
    bytes: List[UInt8], pos: Int, radix: Int, max_digits: Int, zero_prefix: Bool, limit: UInt64
) -> _Num:
    """The `read_number` of std's address parser: at least one digit, at most `max_digits` (-1 for any), no leading
    zero before another digit unless `zero_prefix`, and at most `limit`."""
    var value = UInt64(0)
    var count = 0
    var i = pos
    while i < len(bytes):
        var d = _digit(bytes[i], radix)
        if d < 0:
            break
        value = value * UInt64(radix) + UInt64(d)
        if value > limit:
            return _Num(0, -1)
        count += 1
        if max_digits >= 0 and count > max_digits:
            return _Num(0, -1)
        i += 1
    if count == 0:
        return _Num(0, -1)
    if not zero_prefix and count > 1 and bytes[pos] == 48:
        return _Num(0, -1)
    return _Num(value, i)


def _read_ipv4(bytes: List[UInt8], pos: Int) -> _Num:
    """Four octets at `pos`; the value is the address and `end` where it stopped."""
    var value = UInt64(0)
    var p = pos
    for i in range(4):
        if i > 0:
            if p >= len(bytes) or bytes[p] != 46:
                return _Num(0, -1)
            p += 1
        var octet = _read_number(bytes, p, 10, 3, False, 255)
        if octet.end < 0:
            return _Num(0, -1)
        value = (value << 8) | octet.value
        p = octet.end
    return _Num(value, p)


struct _Groups(Copyable, Movable):
    """What `_read_groups` took: how many 16-bit groups, whether it ended in an IPv4 tail, where it stopped."""

    var count: Int
    var ipv4: Bool
    var end: Int

    def __init__(out self, count: Int, ipv4: Bool, end: Int):
        self.count = count
        self.ipv4 = ipv4
        self.end = end


def _read_groups(bytes: List[UInt8], pos: Int, limit: Int, mut groups: List[UInt16], at: Int) -> _Groups:
    """The `read_groups` of std's IPv6 parser: up to `limit` groups from `pos`, stored from `groups[at]`."""
    var p = pos
    var i = 0
    while i < limit:
        var q = p
        var separated = True
        if i > 0:
            if q < len(bytes) and bytes[q] == 58:
                q += 1
            else:
                separated = False
        if not separated:
            return _Groups(i, False, p)
        if i < limit - 1:
            var four = _read_ipv4(bytes, q)
            if four.end >= 0:
                groups[at + i] = UInt16(four.value >> 16)
                groups[at + i + 1] = UInt16(four.value & 0xFFFF)
                return _Groups(i + 2, True, four.end)
        var group = _read_number(bytes, q, 16, 4, True, 0xFFFF)
        if group.end < 0:
            return _Groups(i, False, p)
        groups[at + i] = UInt16(group.value)
        p = group.end
        i += 1
    return _Groups(limit, False, p)


def _read_ipv6(bytes: List[UInt8], pos: Int, mut out: List[UInt16]) -> Int:
    """An IPv6 address at `pos` into the eight groups of `out`; where it stopped, or -1."""
    var head = _read_groups(bytes, pos, 8, out, 0)
    if head.count == 8:
        return head.end
    if head.ipv4:
        return -1
    var p = head.end
    if p + 1 >= len(bytes) or bytes[p] != 58 or bytes[p + 1] != 58:
        return -1
    p += 2
    var limit = 8 - (head.count + 1)
    var tail = List[UInt16]()
    for _ in range(8):
        tail.append(0)
    var got = _read_groups(bytes, p, limit, tail, 0)
    for k in range(got.count):
        out[8 - got.count + k] = tail[k]
    return got.end


struct SocketAddr(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """An IP address and a port, `ip4:port` or `[ip6]:port`."""

    var _v4: Ipv4
    var _hi: UInt64
    """Groups 0 to 3 of an IPv6 address, the first the most significant."""
    var _lo: UInt64
    """Groups 4 to 7."""
    var _scope: UInt32
    var _is_v4: Bool
    var _port: UInt16

    def __init__(out self, *, _v4: Ipv4, _groups: List[UInt16], _scope: UInt32, _is_v4: Bool, _port: UInt16):
        self._v4 = _v4
        self._hi = 0
        self._lo = 0
        for i in range(4):
            self._hi = (self._hi << 16) | UInt64(_groups[i])
            self._lo = (self._lo << 16) | UInt64(_groups[4 + i])
        self._scope = _scope
        self._is_v4 = _is_v4
        self._port = _port

    def _groups(self) -> List[UInt16]:
        """The eight groups of an IPv6 address."""
        var out = List[UInt16]()
        for i in range(4):
            out.append(UInt16((self._hi >> UInt64(48 - 16 * i)) & 0xFFFF))
        for i in range(4):
            out.append(UInt16((self._lo >> UInt64(48 - 16 * i)) & 0xFFFF))
        return out^

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """`text` as `SocketAddr::from_str` reads it."""
        var bytes = List[UInt8]()
        bytes.extend(text.as_bytes())
        var n = len(bytes)
        var groups = List[UInt16]()
        for _ in range(8):
            groups.append(0)
        var v4 = _read_ipv4(bytes, 0)
        if v4.end >= 0:
            var port = _read_port(bytes, v4.end)
            if port.end == n:
                return Optional[Self](
                    Self(_v4=Ipv4(_v=UInt32(v4.value)), _groups=groups, _scope=0, _is_v4=True, _port=UInt16(port.value))
                )
        if n == 0 or bytes[0] != 91:
            return None
        var p = _read_ipv6(bytes, 1, groups)
        if p < 0:
            return None
        var scope = UInt32(0)
        if p < n and bytes[p] == 37:
            var s = _read_number(bytes, p + 1, 10, -1, True, 0xFFFFFFFF)
            if s.end >= 0:
                scope = UInt32(s.value)
                p = s.end
        if p >= n or bytes[p] != 93:
            return None
        var port = _read_port(bytes, p + 1)
        if port.end != n:
            return None
        return Optional[Self](
            Self(_v4=Ipv4(_v=0), _groups=groups, _scope=scope, _is_v4=False, _port=UInt16(port.value))
        )

    def port(self) -> UInt16:
        """The port."""
        return self._port

    def is_ipv4(self) -> Bool:
        """Whether the address is an IPv4 one."""
        return self._is_v4

    def __eq__(self, other: Self) -> Bool:
        if self._is_v4 != other._is_v4 or self._port != other._port:
            return False
        if self._is_v4:
            return self._v4 == other._v4
        return self._scope == other._scope and self._hi == other._hi and self._lo == other._lo


    def write_to(self, mut writer: Some[Writer]):
        """Writes the address as Rust's `Display` does: an IPv6 address in lower-case hexadecimal with the longest run
        of two or more zero groups (the first on a tie) as `::`, an IPv4-mapped one as `::ffff:a.b.c.d`."""
        if self._is_v4:
            writer.write(self._v4, ":", self._port)
            return
        writer.write("[")
        var g = self._groups()
        var mapped = True
        for i in range(5):
            if g[i] != 0:
                mapped = False
        if mapped and g[5] == 0xFFFF:
            var hi = Int(g[6])
            var lo = Int(g[7])
            writer.write("::ffff:", hi >> 8, ".", hi & 255, ".", lo >> 8, ".", lo & 255)
        else:
            var best_at = 0
            var best_len = 0
            var at = 0
            while at < 8:
                if g[at] == 0:
                    var run = at
                    while run < 8 and g[run] == 0:
                        run += 1
                    if run - at > best_len:
                        best_at = at
                        best_len = run - at
                    at = run
                else:
                    at += 1
            if best_len > 1:
                for i in range(best_at):
                    if i > 0:
                        writer.write(":")
                    writer.write(_hex_of(Int(g[i])))
                writer.write("::")
                for i in range(best_at + best_len, 8):
                    if i > best_at + best_len:
                        writer.write(":")
                    writer.write(_hex_of(Int(g[i])))
            else:
                for i in range(8):
                    if i > 0:
                        writer.write(":")
                    writer.write(_hex_of(Int(g[i])))
        if self._scope != 0:
            writer.write("%", self._scope)
        writer.write("]:", self._port)


def _read_port(bytes: List[UInt8], pos: Int) -> _Num:
    """`:` and a port at `pos`: digits only, at most 65535."""
    if pos >= len(bytes) or bytes[pos] != 58:
        return _Num(0, -1)
    return _read_number(bytes, pos + 1, 10, -1, True, 65535)
