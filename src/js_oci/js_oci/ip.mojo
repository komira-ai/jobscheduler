# =============================================================================
# ip.mojo: an IP address as Rust's `IpAddr` reads and prints it, and the class
# of an address a registry request may not reach.
#
# The port of `classify` of crates/js-oci/src/policy.rs. komira's own
# classifier has no IPv6, so the one here is written out. An IPv6 address that
# embeds an IPv4 one is judged by the IPv4 address in it: IPv4-mapped
# (`::ffff:a.b.c.d`), IPv4-compatible, NAT64 (`64:ff9b::/96`), 6to4
# (`2002::/16`, the address after the prefix) and Teredo (`2001::/32`, the
# client address, which is stored inverted).
# =============================================================================


def _hex_value(b: UInt8) -> Int:
    if b >= UInt8(ord("0")) and b <= UInt8(ord("9")):
        return Int(b) - ord("0")
    if b >= UInt8(ord("a")) and b <= UInt8(ord("f")):
        return Int(b) - ord("a") + 10
    if b >= UInt8(ord("A")) and b <= UInt8(ord("F")):
        return Int(b) - ord("A") + 10
    return -1


def _split(text: String, sep: UInt8) -> List[String]:
    """The parts of `text` between the bytes `sep` (an empty text is one empty
    part)."""
    var out = List[String]()
    var bytes = text.as_bytes()
    var start = 0
    for i in range(len(bytes)):
        if bytes[i] == sep:
            out.append(String(text[byte=start:i]))
            start = i + 1
    out.append(String(text[byte = start : len(bytes)]))
    return out^


def _parse_v4(text: String) -> Optional[List[UInt8]]:
    """The four octets of dotted decimal `text`: four parts of one to three
    digits, none above 255 and none with a leading zero."""
    var parts = _split(text, UInt8(ord(".")))
    if len(parts) != 4:
        return None
    var out = List[UInt8]()
    for part in parts:
        var bytes = part.as_bytes()
        if len(bytes) == 0 or len(bytes) > 3:
            return None
        if len(bytes) > 1 and bytes[0] == UInt8(ord("0")):
            return None
        var value = 0
        for i in range(len(bytes)):
            if bytes[i] < UInt8(ord("0")) or bytes[i] > UInt8(ord("9")):
                return None
            value = value * 10 + Int(bytes[i]) - ord("0")
        if value > 255:
            return None
        out.append(UInt8(value))
    return out^


def _groups(text: String, last_may_be_v4: Bool) -> Optional[List[UInt16]]:
    """The 16-bit groups of the colon-separated `text` (none for an empty
    one); its last part may be a dotted IPv4 address, which is two groups."""
    var out = List[UInt16]()
    if text.byte_length() == 0:
        return out^
    var items = _split(text, UInt8(ord(":")))
    for i in range(len(items)):
        var item = items[i]
        if item.find(".").or_else(-1) >= 0:
            if not (last_may_be_v4 and i == len(items) - 1):
                return None
            var v4 = _parse_v4(item)
            if not v4:
                return None
            var octets = v4.take()
            out.append((UInt16(octets[0]) << 8) | UInt16(octets[1]))
            out.append((UInt16(octets[2]) << 8) | UInt16(octets[3]))
        else:
            var bytes = item.as_bytes()
            if len(bytes) == 0 or len(bytes) > 4:
                return None
            var value = 0
            for k in range(len(bytes)):
                var d = _hex_value(bytes[k])
                if d < 0:
                    return None
                value = value * 16 + d
            out.append(UInt16(value))
    return out^


def _parse_v6(text: String) -> Optional[List[UInt16]]:
    """The eight groups of the IPv6 address `text`, `::` compression and an
    embedded IPv4 tail included."""
    var gap = text.find("::").or_else(-1)
    if gap < 0:
        var whole = _groups(text, True)
        if not whole or len(whole.value()) != 8:
            return None
        return whole^
    var left = _groups(String(text[byte=0:gap]), False)
    var right = _groups(String(text[byte = gap + 2 : text.byte_length()]), True)
    if not left or not right:
        return None
    var head = left.take()
    var tail = right.take()
    if len(head) + len(tail) > 7:
        return None
    var out = List[UInt16]()
    for g in head:
        out.append(g)
    for _ in range(8 - len(head) - len(tail)):
        out.append(UInt16(0))
    for g in tail:
        out.append(g)
    return out^


struct IpAddress(Copyable, Equatable, Movable, Writable):
    """An IPv4 or IPv6 address, read and printed as Rust's `IpAddr` does."""

    var _v6: Bool
    var _b: List[UInt8]

    def __init__(out self, v6: Bool, var bytes: List[UInt8]):
        self._v6 = v6
        self._b = bytes^

    @staticmethod
    def parse(text: String) -> Optional[IpAddress]:
        """The address `text` spells: dotted IPv4 with decimal octets, or IPv6
        with `::` compression and an optional IPv4 tail."""
        if text.find(":").or_else(-1) >= 0:
            var groups = _parse_v6(text)
            if not groups:
                return None
            var bytes = List[UInt8]()
            for g in groups.value():
                bytes.append(UInt8(g >> 8))
                bytes.append(UInt8(g & 0xFF))
            return IpAddress(True, bytes^)
        var octets = _parse_v4(text)
        if not octets:
            return None
        return IpAddress(False, octets.take())

    def is_v6(self) -> Bool:
        """Whether this is an IPv6 address."""
        return self._v6

    def octets(self) -> List[UInt8]:
        """The four or sixteen bytes of the address."""
        return self._b.copy()

    def segment(self, index: Int) -> UInt16:
        """The 16-bit group `index` (0 to 7) of an IPv6 address."""
        return (UInt16(self._b[2 * index]) << 8) | UInt16(self._b[2 * index + 1])

    def __eq__(self, other: Self) -> Bool:
        return self._v6 == other._v6 and self._b == other._b

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if not self._v6:
            writer.write(Int(self._b[0]), ".", Int(self._b[1]), ".", Int(self._b[2]), ".", Int(self._b[3]))
            return
        var seg = List[Int]()
        for i in range(8):
            seg.append(Int(self.segment(i)))
        var mapped = True
        for i in range(5):
            if seg[i] != 0:
                mapped = False
        if mapped and seg[5] == 0xFFFF:
            writer.write(
                "::ffff:", seg[6] >> 8, ".", seg[6] & 0xFF, ".", seg[7] >> 8, ".", seg[7] & 0xFF
            )
            return
        # The longest run of two or more zero groups, the first of equals, is `::`.
        var best_at = -1
        var best_len = 0
        var at = 0
        while at < 8:
            if seg[at] == 0:
                var end = at
                while end < 8 and seg[end] == 0:
                    end += 1
                if end - at > best_len and end - at >= 2:
                    best_at = at
                    best_len = end - at
                at = end
            else:
                at += 1
        var out = String()
        var upto = 8
        if best_at >= 0:
            upto = best_at
        for k in range(upto):
            if k > 0:
                out += ":"
            out += _hex(seg[k])
        if best_at >= 0:
            out += "::"
            for k in range(best_at + best_len, 8):
                if k > best_at + best_len:
                    out += ":"
                out += _hex(seg[k])
        writer.write(out)


def _hex(value: Int) -> String:
    var digits = String("0123456789abcdef")
    if value == 0:
        return String("0")
    var out = String()
    var v = value
    while v > 0:
        var joined = String(digits[byte = v % 16 : v % 16 + 1]) + out
        out = joined^
        v = v // 16
    return out^


struct AddressClass(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why an address is refused."""

    var _v: Int

    def __init__(out self, *, _v: Int):
        self._v = _v

    comptime LOOPBACK = AddressClass(_v=0)
    """`127.0.0.0/8` and `::1`."""
    comptime LINK_LOCAL = AddressClass(_v=1)
    """`169.254.0.0/16` (except the metadata address) and `fe80::/10`."""
    comptime METADATA = AddressClass(_v=2)
    """The addresses clouds serve instance metadata and credentials on. Never exempt."""
    comptime PRIVATE = AddressClass(_v=3)
    """The RFC 1918 ranges."""
    comptime SHARED = AddressClass(_v=4)
    """The shared address space, `100.64.0.0/10`."""
    comptime UNIQUE_LOCAL = AddressClass(_v=5)
    """IPv6 unique-local addresses, `fc00::/7`."""
    comptime SITE_LOCAL = AddressClass(_v=6)
    """The deprecated IPv6 site-local range, `fec0::/10`."""
    comptime UNSPECIFIED = AddressClass(_v=7)
    """`0.0.0.0/8` and `::`, which a host connects to itself through."""
    comptime RESERVED = AddressClass(_v=8)
    """Multicast, broadcast and the reserved blocks."""

    def name(self) -> String:
        """How an error names the class."""
        var names: List[StaticString] = [
            "loopback",
            "link-local",
            "cloud-metadata",
            "private",
            "shared-range",
            "unique-local",
            "site-local",
            "unspecified",
            "multicast or reserved",
        ]
        return String(names[self._v])

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


def _classify_v4(o: List[UInt8]) -> Optional[AddressClass]:
    var a = Int(o[0])
    var b = Int(o[1])
    var c = Int(o[2])
    var d = Int(o[3])
    if (a == 168 and b == 63 and c == 129 and d == 16) or (a == 169 and b == 254 and c == 169 and d == 254) or (
        a == 100 and b == 100 and c == 100 and d == 200
    ):
        return AddressClass.METADATA
    if a == 127:
        return AddressClass.LOOPBACK
    if a == 169 and b == 254:
        return AddressClass.LINK_LOCAL
    if a == 10 or (a == 172 and b >= 16 and b <= 31) or (a == 192 and b == 168):
        return AddressClass.PRIVATE
    if a == 100 and (b & 0xC0) == 64:
        return AddressClass.SHARED
    if (a == 198 and (b == 18 or b == 19)) or (a == 192 and b == 0 and c == 0):
        return AddressClass.RESERVED
    if a == 0:
        return AddressClass.UNSPECIFIED
    if a >= 224:
        return AddressClass.RESERVED
    return None


def _v4_of(hi: UInt16, lo: UInt16) -> List[UInt8]:
    var out = List[UInt8]()
    out.append(UInt8(hi >> 8))
    out.append(UInt8(hi & 0xFF))
    out.append(UInt8(lo >> 8))
    out.append(UInt8(lo & 0xFF))
    return out^


def _embedded_v4(ip: IpAddress) -> Optional[List[UInt8]]:
    """The IPv4 address an IPv6 one carries: NAT64, 6to4, Teredo (the client,
    bit-inverted), or IPv4-mapped and IPv4-compatible."""
    var s = List[UInt16]()
    for i in range(8):
        s.append(ip.segment(i))
    var zero_mid = s[2] == 0 and s[3] == 0 and s[4] == 0 and s[5] == 0
    if s[0] == 0x64 and s[1] == 0xFF9B and zero_mid:
        return _v4_of(s[6], s[7])
    if s[0] == 0x2002:
        return _v4_of(s[1], s[2])
    if s[0] == 0x2001 and s[1] == 0:
        return _v4_of(s[6] ^ 0xFFFF, s[7] ^ 0xFFFF)
    var low_zero = s[0] == 0 and s[1] == 0 and s[2] == 0 and s[3] == 0 and s[4] == 0
    if low_zero and (s[5] == 0 or s[5] == 0xFFFF):
        return _v4_of(s[6], s[7])
    return None


def _classify_v6(ip: IpAddress) -> Optional[AddressClass]:
    var s = List[UInt16]()
    for i in range(8):
        s.append(ip.segment(i))
    var rest_zero = True
    for i in range(7):
        if s[i] != 0:
            rest_zero = False
    if rest_zero and s[7] == 1:
        return AddressClass.LOOPBACK
    if rest_zero and s[7] == 0:
        return AddressClass.UNSPECIFIED
    var v4 = _embedded_v4(ip)
    if v4:
        return _classify_v4(v4.value())
    if (
        s[0] == 0xFD00 and s[1] == 0x0EC2 and s[2] == 0 and s[3] == 0 and s[4] == 0 and s[5] == 0 and s[6] == 0
        and s[7] == 0x0254
    ):
        return AddressClass.METADATA
    if s[0] == 0x64 and s[1] == 0xFF9B and s[2] == 1:
        return AddressClass.RESERVED
    var head = s[0]
    if (head & 0xFE00) == 0xFC00:
        return AddressClass.UNIQUE_LOCAL
    if (head & 0xFFC0) == 0xFE80:
        return AddressClass.LINK_LOCAL
    if (head & 0xFFC0) == 0xFEC0:
        return AddressClass.SITE_LOCAL
    if (head & 0xFF00) == 0xFF00:
        return AddressClass.RESERVED
    return None


def classify(ip: IpAddress) -> Optional[AddressClass]:
    """Why `ip` is not an address a registry request may reach, or none for a
    public one."""
    if ip.is_v6():
        return _classify_v6(ip)
    return _classify_v4(ip.octets())
