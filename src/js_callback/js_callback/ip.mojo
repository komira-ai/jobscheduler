# =============================================================================
# js_callback/ip.mojo -- an IPv4 or IPv6 address
# =============================================================================
#
# What the Rust crate takes from `std::net`: `IpAddr` with its parse from text,
# `is_loopback` and `to_canonical`. komira's `net.dns.IpAddr` holds IPv4 only,
# and the address rule judges IPv6 ranges, so this package holds its own: a
# family flag and the address as 128 bits in two words (an IPv4 address in the
# low 32 bits of `lo`). Differences from Rust: no `Ord` (the cluster set of
# the address rule is a list, which needs only equality); `write_to` writes an
# IPv6 address as eight groups with no `::` compression, and `display` writes it
# as Rust's `Display` does (the longest run of zero groups as `::`, an
# IPv4-mapped address with a dotted tail).
#
# The parse follows Rust's `FromStr`: an IPv4 address is four decimal parts of
# one to three digits, none with a leading zero but 0 itself, each at most 255;
# an IPv6 address is groups of one to four hex digits, at most one `::`
# standing for at least one group of zeros, and a dotted IPv4 address as its
# last two groups.
# =============================================================================


def _is_digit(byte: UInt8) -> Bool:
    return byte >= 48 and byte <= 57


def _hex_value(byte: UInt8) -> Int:
    """The value of the hex digit `byte`, or -1 for any other byte."""
    if byte >= 48 and byte <= 57:
        return Int(byte) - 48
    if byte >= 97 and byte <= 102:
        return Int(byte) - 87
    if byte >= 65 and byte <= 70:
        return Int(byte) - 55
    return -1


def _hex(value: UInt64) -> String:
    """`value` (0 to 65535) in lowercase hex, with no leading zero."""
    var out = String("")
    var started = False
    for shift in range(3, -1, -1):
        var nibble = Int((value >> UInt64(shift * 4)) & 15)
        if nibble != 0 or started or shift == 0:
            started = True
            out += chr(48 + nibble if nibble < 10 else 87 + nibble)
    return out^


struct IpAddr(Copyable, Equatable, Movable, Writable):
    """An IPv4 or an IPv6 address."""

    var _v6: Bool
    var _hi: UInt64
    var _lo: UInt64

    def __init__(out self, *, v6: Bool, hi: UInt64, lo: UInt64):
        """The address of family `v6`; an IPv4 address keeps `hi` 0 and its
        32 bits in `lo`."""
        self._v6 = v6
        self._hi = hi
        self._lo = lo

    @staticmethod
    def v4(a: UInt8, b: UInt8, c: UInt8, d: UInt8) -> Self:
        """The IPv4 address `a.b.c.d`."""
        return Self.from_u32(
            (UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d)
        )

    @staticmethod
    def from_u32(value: UInt32) -> Self:
        """The IPv4 address whose 32 bits are `value`, the first octet the
        highest."""
        return Self(v6=False, hi=0, lo=UInt64(value))

    @staticmethod
    def from_bits(hi: UInt64, lo: UInt64) -> Self:
        """The IPv6 address of the 128 bits `hi` (the first 64) and `lo`."""
        return Self(v6=True, hi=hi, lo=lo)

    def is_v6(self) -> Bool:
        """True for an IPv6 address."""
        return self._v6

    def hi(self) -> UInt64:
        """The first 64 bits (0 for an IPv4 address)."""
        return self._hi

    def lo(self) -> UInt64:
        """The last 64 bits; an IPv4 address's 32 bits for IPv4."""
        return self._lo

    def low32(self) -> UInt32:
        """The last 32 bits: the IPv4 address itself, or the last 32 bits of
        an IPv6 one."""
        return UInt32(self._lo & 0xFFFFFFFF)

    def is_loopback(self) -> Bool:
        """True for `127.0.0.0/8` and for `::1` alone (an IPv4-mapped
        loopback address is not one)."""
        if self._v6:
            return self._hi == 0 and self._lo == 1
        return (self._lo >> 24) == 127

    def is_ipv4_mapped(self) -> Bool:
        """True for an IPv6 address in `::ffff:0:0/96`."""
        return self._v6 and self._hi == 0 and (self._lo >> 32) == 0xFFFF

    def to_canonical(self) -> Self:
        """The IPv4 address an IPv4-mapped address maps; any other address
        as it is."""
        if self.is_ipv4_mapped():
            return Self.from_u32(self.low32())
        return Self(v6=self._v6, hi=self._hi, lo=self._lo)

    def __eq__(self, other: Self) -> Bool:
        return (
            self._v6 == other._v6
            and self._hi == other._hi
            and self._lo == other._lo
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """The address `text` writes, as Rust's `IpAddr::from_str` reads it,
        or none."""
        var bytes = text.as_bytes()
        var colon = False
        for i in range(len(bytes)):
            if bytes[i] == 58:
                colon = True
        if colon:
            return _parse_v6(bytes)
        var v4 = _parse_v4(bytes, 0, len(bytes))
        if v4:
            return Self.from_u32(v4.value())
        return None

    def write_to(self, mut writer: Some[Writer]):
        """Writes an IPv4 address dotted, and an IPv6 one as eight groups of
        lowercase hex (no `::`)."""
        if not self._v6:
            var v = self.low32()
            writer.write(
                String(Int((v >> 24) & 255)),
                ".",
                String(Int((v >> 16) & 255)),
                ".",
                String(Int((v >> 8) & 255)),
                ".",
                String(Int(v & 255)),
            )
            return
        for i in range(8):
            if i > 0:
                writer.write(":")
            var word = self._hi if i < 4 else self._lo
            var shift = UInt64((3 - (i % 4)) * 16)
            writer.write(_hex((word >> shift) & 0xFFFF))

    def display(self) -> String:
        """The address as Rust's `Display` of `IpAddr` writes it: IPv4 dotted;
        IPv6 in lowercase hex with the longest run of two or more zero groups
        (the first of equal runs) written `::`, and an IPv4-mapped address with
        a dotted tail."""
        if not self._v6:
            return String(self)
        if self.is_ipv4_mapped():
            return "::ffff:" + String(Self.from_u32(self.low32()))
        var best_at = -1
        var best_len = 0
        var run_at = -1
        var run_len = 0
        for i in range(8):
            if self._group(i) == 0:
                if run_at < 0:
                    run_at = i
                    run_len = 0
                run_len += 1
                if run_len > best_len:
                    best_len = run_len
                    best_at = run_at
            else:
                run_at = -1
        if best_len < 2:
            best_at = -1
        var out = String("")
        var i = 0
        var after_group = False
        while i < 8:
            if i == best_at:
                out += "::"
                i += best_len
                after_group = False
                continue
            if after_group:
                out += ":"
            out += _hex(self._group(i))
            after_group = True
            i += 1
        return out^

    def _group(self, index: Int) -> UInt64:
        """The 16-bit group `index` (0 to 7, the first highest) of the 128
        bits."""
        if index < 4:
            return (self._hi >> UInt64(48 - 16 * index)) & 0xFFFF
        return (self._lo >> UInt64(48 - 16 * (index - 4))) & 0xFFFF


def _parse_v4(bytes: Span[UInt8, _], start: Int, end: Int) -> Optional[UInt32]:
    """The IPv4 address of `bytes[start:end]` in four strict decimal parts."""
    var value = UInt32(0)
    var parts = 0
    var part_start = start
    for i in range(start, end + 1):
        if i < end and bytes[i] != 46:
            continue
        var length = i - part_start
        if length < 1 or length > 3:
            return None
        if length > 1 and bytes[part_start] == 48:
            return None
        var number = 0
        for j in range(part_start, i):
            if not _is_digit(bytes[j]):
                return None
            number = number * 10 + Int(bytes[j]) - 48
        if number > 255:
            return None
        parts += 1
        value = (value << 8) | UInt32(number)
        part_start = i + 1
    if parts != 4:
        return None
    return value


def _parse_side(
    bytes: Span[UInt8, _], start: Int, end: Int, v4_last: Bool
) -> Optional[List[UInt16]]:
    """The groups of `bytes[start:end]`, a run of `:`-separated groups, the
    last of which may be a dotted IPv4 address when `v4_last`."""
    var groups = List[UInt16]()
    if start == end:
        return groups^
    var piece = start
    for i in range(start, end + 1):
        if i < end and bytes[i] != 58:
            continue
        var last = i == end
        if i == piece:
            return None
        var dotted = False
        for j in range(piece, i):
            if bytes[j] == 46:
                dotted = True
        if dotted:
            if not (v4_last and last):
                return None
            var v4 = _parse_v4(bytes, piece, i)
            if not v4:
                return None
            groups.append(UInt16(v4.value() >> 16))
            groups.append(UInt16(v4.value() & 0xFFFF))
        else:
            if i - piece > 4:
                return None
            var group = 0
            for j in range(piece, i):
                var digit = _hex_value(bytes[j])
                if digit < 0:
                    return None
                group = group * 16 + digit
            groups.append(UInt16(group))
        piece = i + 1
    return groups^


def _parse_v6(bytes: Span[UInt8, _]) -> Optional[IpAddr]:
    """The IPv6 address `bytes` writes, or none."""
    var n = len(bytes)
    var gap = -1
    for i in range(n - 1):
        if bytes[i] == 58 and bytes[i + 1] == 58:
            gap = i
            break
    var words = List[UInt16]()
    if gap < 0:
        var whole = _parse_side(bytes, 0, n, True)
        if not whole:
            return None
        words = whole.take()
        if len(words) != 8:
            return None
    else:
        var head = _parse_side(bytes, 0, gap, False)
        var tail = _parse_side(bytes, gap + 2, n, True)
        if not head or not tail:
            return None
        var first = head.take()
        var second = tail.take()
        if len(first) + len(second) > 7:
            return None
        for g in first:
            words.append(g)
        for _ in range(8 - len(first) - len(second)):
            words.append(0)
        for g in second:
            words.append(g)
    var hi = UInt64(0)
    var lo = UInt64(0)
    for i in range(4):
        hi = (hi << 16) | UInt64(words[i])
        lo = (lo << 16) | UInt64(words[i + 4])
    return IpAddr.from_bits(hi, lo)
