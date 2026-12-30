# =============================================================================
# js_callback/address.mojo -- the addresses a callback may go to
# =============================================================================
#
# The port of crates/js-callback/src/address.rs (docs/design/job-retry-and-
# completion-callback.md, section 5.3): with no allow-list, the server must
# never be turned against itself or its cluster, so every address a try would
# connect to is judged here first.
#
# - Admitted: global unicast addresses, and the private ranges 10.0.0.0/8,
#   172.16.0.0/12, 192.168.0.0/16 and fc00::/7.
# - Denied within them: 168.63.129.16 and fd00:ec2::254, where providers serve
#   metadata outside the link-local range, and the cluster's own addresses.
# - Denied by default: everything else (loopback, unspecified, 0.0.0.0/8,
#   link-local, carrier-grade NAT, multicast, broadcast, the deprecated
#   site-local fec0::/10, and the rest of the IANA special-purpose ranges).
# - An IPv6 address that embeds an IPv4 one is judged by that IPv4 address
#   alone: IPv4-mapped, IPv4-compatible, NAT64 (64:ff9b::/96, and 64:ff9b:1::/48
#   read at each prefix length a translator may use within it), 6to4 and
#   Teredo (its server and its client). Where it embeds more than one, each
#   must be admitted.
# - A numeric host (2130706433, 0x7f.1, 017700000001) is read as the address it
#   names (`literal`), as the C library's address parser reads it.
#
# Differences from Rust: the cluster's addresses are a list behind a
# `SpinMutex` (an address is added once; no ordering is needed), shared by
# every copy of a rule through an `ArcPointer`, as Rust shares an
# `Arc<RwLock<BTreeSet>>`; the ranges are built where they are used.
#
#   AddressRule(cluster)  /  AddressRule.default()
#   .admit_loopback()  .add_cluster_address(address)  .admits(address)
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from .ip import IpAddr


struct _Range4(Copyable, Movable):
    """A range of IPv4 addresses: its first address and its prefix length (1 to
    32)."""

    var first: UInt32
    var length: Int

    def __init__(out self, first: UInt32, length: Int):
        self.first = first
        self.length = length


struct _Range6(Copyable, Movable):
    """A range of IPv6 addresses: its first address (two words) and its prefix
    length (1 to 128)."""

    var hi: UInt64
    var lo: UInt64
    var length: Int

    def __init__(out self, hi: UInt64, lo: UInt64, length: Int):
        self.hi = hi
        self.lo = lo
        self.length = length


def _q(a: UInt32, b: UInt32, c: UInt32, d: UInt32) -> UInt32:
    return (a << 24) | (b << 16) | (c << 8) | d


def _denied_v4() -> List[_Range4]:
    """The IPv4 addresses denied. Every address outside them is global unicast
    or private, and is admitted."""
    var out = List[_Range4]()
    out.append(_Range4(_q(0, 0, 0, 0), 8))  # "this network"
    out.append(_Range4(_q(100, 64, 0, 0), 10))  # carrier-grade NAT
    out.append(_Range4(_q(127, 0, 0, 0), 8))  # loopback
    out.append(_Range4(_q(168, 63, 129, 16), 32))  # a provider's metadata
    out.append(_Range4(_q(169, 254, 0, 0), 16))  # link-local
    out.append(_Range4(_q(192, 0, 0, 0), 24))  # IETF protocol assignments
    out.append(_Range4(_q(192, 0, 2, 0), 24))  # TEST-NET-1
    out.append(_Range4(_q(192, 31, 196, 0), 24))  # AS112
    out.append(_Range4(_q(192, 52, 193, 0), 24))  # AMT
    out.append(_Range4(_q(192, 88, 99, 0), 24))  # 6to4 relay anycast
    out.append(_Range4(_q(192, 175, 48, 0), 24))  # AS112 direct delegation
    out.append(_Range4(_q(198, 18, 0, 0), 15))  # benchmarking
    out.append(_Range4(_q(198, 51, 100, 0), 24))  # TEST-NET-2
    out.append(_Range4(_q(203, 0, 113, 0), 24))  # TEST-NET-3
    out.append(_Range4(_q(224, 0, 0, 0), 4))  # multicast
    out.append(_Range4(_q(240, 0, 0, 0), 4))  # reserved, broadcast among it
    return out^


def _admitted_v6() -> List[_Range6]:
    """The IPv6 addresses that may be admitted: global unicast and unique
    local."""
    var out = List[_Range6]()
    out.append(_Range6(0x2000000000000000, 0, 3))
    out.append(_Range6(0xFC00000000000000, 0, 7))
    return out^


def _denied_v6() -> List[_Range6]:
    """The IPv6 addresses denied within the admitted ones."""
    var out = List[_Range6]()
    # IETF protocol assignments (Teredo among them is judged by its IPv4
    # addresses first).
    out.append(_Range6(0x2001000000000000, 0, 23))
    out.append(_Range6(0x20010DB800000000, 0, 32))  # documentation
    out.append(_Range6(0x2620004F80000000, 0, 48))  # AS112 direct delegation
    out.append(_Range6(0x3FFF000000000000, 0, 20))  # documentation
    # A provider's metadata address, inside fc00::/7.
    out.append(_Range6(0xFD000EC200000000, 0x254, 128))
    return out^


def _within4(address: UInt32, r: _Range4) -> Bool:
    """Whether `address` lies in `range`."""
    return ((address ^ r.first) >> UInt32(32 - r.length)) == 0


def _within6(address: IpAddr, r: _Range6) -> Bool:
    """Whether `address` lies in `range`."""
    if r.length <= 64:
        return ((address.hi() ^ r.hi) >> UInt64(64 - r.length)) == 0
    return address.hi() == r.hi and (
        (address.lo() ^ r.lo) >> UInt64(128 - r.length)
    ) == 0


def _v4_of(value: UInt64) -> IpAddr:
    """The low 32 bits of `value` as an IPv4 address."""
    return IpAddr.from_u32(UInt32(value & 0xFFFFFFFF))


def _judged_by(address: IpAddr) -> List[IpAddr]:
    """The addresses `address` is judged by: each IPv4 address an IPv6 address
    embeds, or else `address` itself."""
    var out = List[IpAddr]()
    if not address.is_v6():
        out.append(address.copy())
        return out^
    var hi = address.hi()
    var lo = address.lo()
    # The 96-bit prefixes whose last 32 bits are an IPv4 address: IPv4-mapped,
    # IPv4-compatible and the NAT64 well-known prefix.
    if (
        _within6(address, _Range6(0, 0xFFFF00000000, 96))
        or _within6(address, _Range6(0, 0, 96))
        or _within6(address, _Range6(0x0064FF9B00000000, 0, 96))
    ):
        out.append(_v4_of(lo))
    elif _within6(address, _Range6(0x2002000000000000, 0, 16)):
        # 6to4: the IPv4 address follows the first 16 bits.
        out.append(_v4_of(hi >> 16))
    elif _within6(address, _Range6(0x2001000000000000, 0, 32)):
        # Teredo: the server's IPv4 address follows the first 32 bits, and the
        # client's, with every bit inverted, is the last 32.
        out.append(_v4_of(hi))
        out.append(_v4_of(~lo))
    elif _within6(address, _Range6(0x0064FF9B00010000, 0, 48)):
        # NAT64 for local use, within which a translator may use a prefix of
        # 48, 56, 64 or 96 bits (RFC 6052, section 2.2). Bits 64 to 71 are
        # empty; without them, a prefix of n bits puts the IPv4 address in
        # the 32 bits after the first n of the 120 left. `squeezed` is those
        # 120 bits as two words.
        var squeezed_hi = hi >> 8
        var squeezed_lo = (hi << 56) | (lo & 0xFFFFFFFFFFFFFF)
        out.append(_v4_of((squeezed_lo >> 40) | (squeezed_hi << 24)))
        out.append(_v4_of(squeezed_lo >> 32))
        out.append(_v4_of(squeezed_lo >> 24))
        out.append(_v4_of(lo))
    else:
        out.append(address.copy())
    return out^


def _in_admitted_range(address: IpAddr) -> Bool:
    """Whether `address`, which embeds no other, is global unicast or private,
    and none of the addresses denied within those."""
    if not address.is_v6():
        for r in _denied_v4():
            if _within4(address.low32(), r):
                return False
        return True
    var admitted = False
    for r in _admitted_v6():
        if _within6(address, r):
            admitted = True
    if not admitted:
        return False
    for r in _denied_v6():
        if _within6(address, r):
            return False
    return True


struct _Cluster(Movable):
    """The cluster's own addresses, which every copy of a rule shares."""

    var lock: SpinMutex
    var members: List[IpAddr]

    def __init__(out self):
        self.lock = SpinMutex()
        self.members = List[IpAddr]()


struct AddressRule(Copyable, Movable):
    """The addresses a callback may be sent to, as section 5.3 of the design
    draws them, and the cluster's own addresses, which it never may.

    A copy shares the set of cluster addresses, so an address the server
    learns after it built the sender (`add_cluster_address`) is denied from
    then on."""

    var _cluster: ArcPointer[_Cluster]
    var _loopback: Bool

    def __init__(out self, cluster: List[IpAddr]):
        """The rule of section 5.3, with `cluster` as the cluster's own
        addresses: this instance's listen addresses, the store host's
        resolved addresses and the peer address each host's heartbeat arrives
        from. An IPv4-mapped address among them is kept as the IPv4 address it
        maps."""
        self._cluster = ArcPointer[_Cluster](_Cluster())
        self._loopback = False
        for one in cluster:
            self.add_cluster_address(one)

    @staticmethod
    def default() -> Self:
        """The rule with no cluster addresses: what the job service's submit
        context holds until it is given another (`AddressRule::new([])`)."""
        return Self(List[IpAddr]())

    def admit_loopback(var self) -> Self:
        """This rule, but admitting the loopback addresses `127.0.0.0/8` and
        `::1` as written, whatever else it says of them: the rule a test's
        sender uses to reach a receiver that listens on loopback. The server
        never uses it."""
        self._loopback = True
        return self^

    def add_cluster_address(self, address: IpAddr):
        """Denies `address` from now on, as one of the cluster's own, in this
        rule and in every copy of it. An IPv4-mapped address (a peer seen on
        a dual-stack listener) is kept as the IPv4 address it maps, so either
        spelling is denied."""
        var canonical = address.to_canonical()
        self._cluster[].lock.lock()
        var known = False
        for one in self._cluster[].members:
            if one == canonical:
                known = True
        if not known:
            self._cluster[].members.append(canonical^)
        self._cluster[].lock.unlock()

    def _in_cluster(self, address: IpAddr) -> Bool:
        self._cluster[].lock.lock()
        var found = False
        for one in self._cluster[].members:
            if one == address:
                found = True
        self._cluster[].lock.unlock()
        return found

    def admits(self, address: IpAddr) -> Bool:
        """Whether a callback may be sent to `address`."""
        if self._loopback and address.is_loopback():
            return True
        if self._in_cluster(address):
            return False
        for one in _judged_by(address):
            if self._in_cluster(one) or not _in_admitted_range(one):
                return False
        return True


def _number(part: List[UInt8]) -> Optional[UInt64]:
    """The value of one part of a numeric IPv4 host: hexadecimal after `0x`,
    octal after a leading `0`, else decimal."""
    var radix = UInt64(10)
    var start = 0
    var n = len(part)
    if n >= 2 and part[0] == 48 and (part[1] == 120 or part[1] == 88):
        radix = 16
        start = 2
    elif n > 1 and part[0] == 48:
        radix = 8
        start = 1
    if start == n:
        return None
    var value = UInt64(0)
    for i in range(start, n):
        var byte = part[i]
        var digit = UInt64(0)
        if byte >= 48 and byte <= 57:
            digit = UInt64(byte - 48)
        elif byte >= 97 and byte <= 102:
            digit = UInt64(byte - 87)
        elif byte >= 65 and byte <= 70:
            digit = UInt64(byte - 55)
        else:
            return None
        if digit >= radix:
            return None
        if value > (UInt64.MAX - digit) // radix:
            return None
        value = value * radix + digit
    return value


def _numeric_v4(host: Span[UInt8, _]) -> Optional[IpAddr]:
    """The IPv4 address `host` names in `inet_aton`'s forms, if it is one."""
    var parts = List[UInt64]()
    var current = List[UInt8]()
    for i in range(len(host) + 1):
        if i < len(host) and host[i] != 46:
            current.append(host[i])
            continue
        var value = _number(current)
        if not value:
            return None
        parts.append(value.value())
        current = List[UInt8]()
    if len(parts) > 4:
        return None
    var last = parts[len(parts) - 1]
    var leading = len(parts) - 1
    var room = UInt64(8 * (4 - leading))
    var high = UInt64(0)
    for i in range(leading):
        if parts[i] > 0xFF:
            return None
        high = (high << 8) | parts[i]
    if (last >> room) != 0:
        return None
    return IpAddr.from_u32(UInt32(((high << room) | last) & 0xFFFFFFFF))


def literal(host: String) -> Optional[IpAddr]:
    """The address `host` names when it is a literal rather than a name: an
    IPv6 address, in brackets or not, or an IPv4 address in any form the C
    library's `inet_aton` reads (one to four parts, each decimal, octal after a
    leading `0`, or hexadecimal after `0x`, the last filling the bytes left)."""
    var bytes = host.as_bytes()
    var n = len(bytes)
    var bare = String(host)
    if n >= 2 and bytes[0] == 91 and bytes[n - 1] == 93:
        bare = String(unsafe_from_utf8=bytes[1 : n - 1])
    var v6 = False
    for byte in bare.as_bytes():
        if byte == 58:
            v6 = True
    if v6:
        return IpAddr.parse(bare)
    return _numeric_v4(bare.as_bytes())
