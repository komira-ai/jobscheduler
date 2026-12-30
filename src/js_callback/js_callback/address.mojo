# =============================================================================
# address.mojo: an IP address of either family, and the reading of a callback
# host as an address literal.
#
# The port of what the Rust crate gets from std (`IpAddr`, `str::parse`,
# `Display`, `is_loopback`, `to_canonical`) and of `literal` and `numeric_v4`
# in crates/js-callback/src/address.rs. komira's `net.dns.IpAddr` holds an IPv4
# address only, so the callback has an `Address` of its own that covers IPv6.
#
# An IPv4 address is kept in the low 32 bits of `_lo` (first octet highest),
# `_hi` zero; an IPv6 address is its high 64 bits in `_hi` and its low 64 bits
# in `_lo`. `Address.parse` reads text as Rust's `str::parse::<IpAddr>` does:
# one to four hex digits a group, one `::`, an IPv4 tail only where it fills
# the last two groups, no zone id, no brackets, no leading zero in an IPv4
# part.
# =============================================================================


struct Address(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """An IPv4 or IPv6 address. It writes as Rust's `IpAddr` does: IPv4
    dotted, IPv6 in lower-case hex with the first longest run of two or more
    zero groups written `::`, and an IPv4-mapped address with a dotted tail."""

    var _hi: UInt64
    var _lo: UInt64
    var _is_v4: Bool

    def __init__(out self, *, _is_v4: Bool, _hi: UInt64, _lo: UInt64):
        self._is_v4 = _is_v4
        self._hi = _hi
        self._lo = _lo

    @staticmethod
    def v4(a: UInt8, b: UInt8, c: UInt8, d: UInt8) -> Self:
        """The IPv4 address `a.b.c.d`."""
        var value = (UInt64(a) << 24) | (UInt64(b) << 16) | (UInt64(c) << 8) | UInt64(d)
        return Self(_is_v4=True, _hi=0, _lo=value)

    @staticmethod
    def v6(high: UInt64, low: UInt64) -> Self:
        """The IPv6 address whose first 64 bits are `high` and last 64 bits
        are `low`."""
        return Self(_is_v4=False, _hi=high, _lo=low)

    @staticmethod
    def from_v4_be(v4_be: UInt32) -> Self:
        """The IPv4 address komira's `net.dns.IpAddr` holds as `v4_be` (its
        first octet in the lowest byte)."""
        var value = (
            ((UInt64(v4_be) & 0xFF) << 24)
            | ((UInt64(v4_be) & 0xFF00) << 8)
            | ((UInt64(v4_be) >> 8) & 0xFF00)
            | (UInt64(v4_be) >> 24)
        )
        return Self(_is_v4=True, _hi=0, _lo=value)

    @staticmethod
    def parse(text: String) -> Optional[Address]:
        """The address `text` writes, as Rust's `str::parse::<IpAddr>` reads
        it, or none when it is not one."""
        var bytes = text.as_bytes()
        var pos = 0
        var four = _read_v4(bytes, pos)
        if four >= 0:
            if pos == len(bytes):
                return Optional[Address](Self._from_v4_value(four))
            return Optional[Address]()
        return _parse_v6(bytes)

    @staticmethod
    def _from_v4_value(value: Int) -> Self:
        return Self(_is_v4=True, _hi=0, _lo=UInt64(value))

    def is_v4(self) -> Bool:
        """Whether this is an IPv4 address."""
        return self._is_v4

    def ipv4_be(self) -> UInt32:
        """The low 32 bits of the address as komira's `net.dns.IpAddr` holds
        an IPv4 address (its first octet in the lowest byte): the address
        itself when it is IPv4."""
        var value = self._lo
        return UInt32(
            ((value & 0xFF) << 24)
            | ((value & 0xFF00) << 8)
            | ((value >> 8) & 0xFF00)
            | ((value >> 24) & 0xFF)
        )

    def is_loopback(self) -> Bool:
        """Whether this is in `127.0.0.0/8` or is `::1`. An IPv4-mapped
        loopback address is not."""
        if self._is_v4:
            return (self._lo >> 24) == 127
        return self._hi == 0 and self._lo == 1

    def to_canonical(self) -> Self:
        """This address, or the IPv4 address it maps when it is IPv4-mapped
        (`::ffff:a.b.c.d`). An IPv4-compatible or translated address stays as
        it is."""
        if not self._is_v4 and self._hi == 0 and (self._lo >> 32) == 0xFFFF:
            return Self(_is_v4=True, _hi=0, _lo=self._lo & 0xFFFFFFFF)
        return self

    def _group(self, index: Int) -> Int:
        """The 16-bit group `index` (0 to 7) of an IPv6 address."""
        if index < 4:
            return Int((self._hi >> UInt64(48 - 16 * index)) & 0xFFFF)
        return Int((self._lo >> UInt64(48 - 16 * (index - 4))) & 0xFFFF)

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same address of the same family."""
        return (
            self._is_v4 == other._is_v4
            and self._hi == other._hi
            and self._lo == other._lo
        )

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different addresses."""
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the address as Rust's `Display` of `IpAddr` does."""
        if self._is_v4:
            _write_dotted(writer, UInt32(self._lo))
            return
        if self._hi == 0 and (self._lo >> 32) == 0xFFFF:
            writer.write("::ffff:")
            _write_dotted(writer, UInt32(self._lo & 0xFFFFFFFF))
            return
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
        var i = 0
        var after_group = False
        while i < 8:
            if i == best_at:
                writer.write("::")
                i += best_len
                after_group = False
                continue
            if after_group:
                writer.write(":")
            _write_hex(writer, self._group(i))
            after_group = True
            i += 1


def _write_dotted(mut writer: Some[Writer], value: UInt32):
    """Writes the IPv4 address `value` (first octet highest) dotted."""
    writer.write(
        Int((value >> 24) & 0xFF),
        ".",
        Int((value >> 16) & 0xFF),
        ".",
        Int((value >> 8) & 0xFF),
        ".",
        Int(value & 0xFF),
    )


def _write_hex(mut writer: Some[Writer], value: Int):
    """Writes `value` (0 to 65535) in lower-case hex with no leading zero."""
    var digits = "0123456789abcdef".as_bytes()
    var started = False
    for shift in range(3, -1, -1):
        var nibble = (value >> (4 * shift)) & 0xF
        if nibble != 0 or started or shift == 0:
            started = True
            writer.write(chr(Int(digits[nibble])))


# ------------------------------------------------------------------ parsing


def _digit(c: UInt8, radix: Int) -> Int:
    """The value of the digit `c` in `radix` (10 or 16, or 8), or -1."""
    var value = -1
    if c >= 0x30 and c <= 0x39:
        value = Int(c) - 0x30
    elif c >= 0x61 and c <= 0x66:
        value = Int(c) - 0x61 + 10
    elif c >= 0x41 and c <= 0x46:
        value = Int(c) - 0x41 + 10
    if value >= radix:
        return -1
    return value


def _read_char(bytes: Span[UInt8, _], mut pos: Int, want: UInt8) -> Bool:
    """Reads `want` at `pos` and moves past it, or says no and stays."""
    if pos < len(bytes) and bytes[pos] == want:
        pos += 1
        return True
    return False


def _read_number(
    bytes: Span[UInt8, _],
    mut pos: Int,
    radix: Int,
    max_digits: Int,
    allow_zero_prefix: Bool,
    limit: Int,
) -> Int:
    """The number of at most `max_digits` digits in `radix` at `pos` that is at
    most `limit` (and, unless `allow_zero_prefix`, has no leading zero before
    another digit), moving `pos` past it; -1, `pos` unmoved, otherwise."""
    var at = pos
    var value = 0
    var count = 0
    var leading_zero = at < len(bytes) and bytes[at] == 0x30
    while at < len(bytes):
        var digit = _digit(bytes[at], radix)
        if digit < 0:
            break
        value = value * radix + digit
        if value > limit:
            return -1
        count += 1
        if count > max_digits:
            return -1
        at += 1
    if count == 0:
        return -1
    if not allow_zero_prefix and leading_zero and count > 1:
        return -1
    pos = at
    return value


def _read_v4(bytes: Span[UInt8, _], mut pos: Int) -> Int:
    """The IPv4 dotted quad at `pos` as a number (first octet highest), moving
    `pos` past it; -1, `pos` unmoved, when there is none."""
    var at = pos
    var value = 0
    for i in range(4):
        if i > 0 and not _read_char(bytes, at, 0x2E):
            return -1
        var octet = _read_number(bytes, at, 10, 3, False, 255)
        if octet < 0:
            return -1
        value = value * 256 + octet
    pos = at
    return value


def _read_groups(
    bytes: Span[UInt8, _], mut pos: Int, mut groups: List[Int], limit: Int
) -> Int:
    """Reads up to `limit` colon-separated groups into `groups`, a dotted IPv4
    tail counting as two when at least two places are left. The answer is the
    number of groups read times two, plus one when the last of them was an
    IPv4 tail."""
    var i = 0
    while i < limit:
        if i < limit - 1:
            var probe = pos
            var separated = True
            if i > 0:
                separated = _read_char(bytes, probe, 0x3A)
            if separated:
                var four = _read_v4(bytes, probe)
                if four >= 0:
                    groups[i] = four >> 16
                    groups[i + 1] = four & 0xFFFF
                    pos = probe
                    return (i + 2) * 2 + 1
        var at = pos
        if i > 0 and not _read_char(bytes, at, 0x3A):
            return i * 2
        var group = _read_number(bytes, at, 16, 4, True, 0xFFFF)
        if group < 0:
            return i * 2
        groups[i] = group
        pos = at
        i += 1
    return limit * 2


def _zeros(count: Int) -> List[Int]:
    var out = List[Int]()
    for _ in range(count):
        out.append(0)
    return out^


def _parse_v6(bytes: Span[UInt8, _]) -> Optional[Address]:
    """The IPv6 address `bytes` is all of, as Rust's `Ipv6Addr::from_str`
    reads one, or none."""
    var pos = 0
    var groups = _zeros(8)
    var head = _read_groups(bytes, pos, groups, 8)
    var head_size = head // 2
    if head_size != 8:
        if head % 2 == 1:
            return Optional[Address]()
        if not _read_char(bytes, pos, 0x3A) or not _read_char(bytes, pos, 0x3A):
            return Optional[Address]()
        var tail = _zeros(7)
        var tail_size = _read_groups(bytes, pos, tail, 8 - (head_size + 1)) // 2
        for i in range(tail_size):
            groups[8 - tail_size + i] = tail[i]
    if pos != len(bytes):
        return Optional[Address]()
    var high = UInt64(0)
    var low = UInt64(0)
    for i in range(4):
        high = (high << 16) | UInt64(groups[i])
        low = (low << 16) | UInt64(groups[4 + i])
    return Optional[Address](Address.v6(high, low))


def _part_number(bytes: Span[UInt8, _], start: Int, end: Int) -> Int:
    """The value of the part `bytes[start:end]` of a numeric IPv4 host:
    hexadecimal after `0x`, octal after a leading `0`, else decimal; -1 when it
    is not one or is far past 32 bits."""
    var radix = 10
    var first = start
    if end - start >= 2 and bytes[start] == 0x30 and (bytes[start + 1] == 0x78 or bytes[start + 1] == 0x58):
        radix = 16
        first = start + 2
    elif end - start > 1 and bytes[start] == 0x30:
        radix = 8
        first = start + 1
    if first == end:
        return -1
    var value = 0
    for i in range(first, end):
        var digit = _digit(bytes[i], radix)
        if digit < 0:
            return -1
        value = value * radix + digit
        if value > 0xFFFFFFFFFFF:
            return -1
    return value


def _numeric_v4(bytes: Span[UInt8, _]) -> Optional[Address]:
    """The IPv4 address a host names in `inet_aton`'s forms: one to four
    parts, the last filling the bytes left."""
    var parts = List[Int]()
    var start = 0
    for i in range(len(bytes) + 1):
        if i == len(bytes) or bytes[i] == 0x2E:
            var number = _part_number(bytes, start, i)
            if number < 0:
                return Optional[Address]()
            parts.append(number)
            if len(parts) > 4:
                return Optional[Address]()
            start = i + 1
    var leading = len(parts) - 1
    var room = 8 * (4 - leading)
    var high = 0
    for i in range(leading):
        if parts[i] > 0xFF:
            return Optional[Address]()
        high = (high << 8) | parts[i]
    var last = parts[leading]
    if last >= (1 << room):
        return Optional[Address]()
    return Optional[Address](Address._from_v4_value((high << room) | last))


def parse_host_literal(host: String) -> Optional[Address]:
    """The address `host` names when it is a literal rather than a name: an
    IPv6 address, in brackets or not, or an IPv4 address in any form the C
    library's `inet_aton` reads (one to four parts, each decimal, octal after a
    leading `0`, or hexadecimal after `0x`, the last filling the bytes left).
    None for a name, which only a lookup turns into addresses."""
    var bytes = host.as_bytes()
    var first = 0
    var end = len(bytes)
    if end >= 2 and bytes[0] == 0x5B and bytes[end - 1] == 0x5D:
        first = 1
        end -= 1
    var bare = bytes[first:end]
    var v6 = _parse_v6(bare)
    if v6:
        return v6
    return _numeric_v4(bare)
