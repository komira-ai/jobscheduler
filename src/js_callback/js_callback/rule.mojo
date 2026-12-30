# =============================================================================
# rule.mojo: the address rule of a callback (section 5.3 of
# docs/design/job-retry-and-completion-callback.md).
#
# The port of `AddressRule` and its ranges in crates/js-callback/src/address.rs.
# With no allow-list, the server must never be turned against itself or its
# cluster, so every address a try would connect to is judged here first.
#
#   * Admitted: global unicast addresses, and the private ranges 10.0.0.0/8,
#     172.16.0.0/12, 192.168.0.0/16 and fc00::/7.
#   * Denied within them: 168.63.129.16 and fd00:ec2::254, and the cluster's own
#     addresses.
#   * Denied by default: everything else (loopback, unspecified, link-local,
#     carrier-grade NAT, multicast, broadcast, fec0::/10 and the IANA
#     special-purpose ranges).
#   * An IPv6 address that embeds an IPv4 one is judged by that IPv4 address
#     alone (IPv4-mapped, IPv4-compatible, NAT64, 6to4, Teredo, and
#     64:ff9b:1::/48 read at each prefix length a translator may use); where it
#     embeds more than one, each must be admitted.
#
# A copy of a rule shares the set of cluster addresses (one cell behind an
# `ArcPointer`, guarded by a `SpinMutex`), so an address learned after the
# sender was made is denied from then on.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from .address import Address


def _v4_in(value: UInt32, a: UInt32, b: UInt32, c: UInt32, d: UInt32, length: Int) -> Bool:
    """Whether the IPv4 address `value` (first octet highest) is in the range
    that starts at `a.b.c.d` and has the prefix `length` (1 to 32)."""
    var first = (a << 24) | (b << 16) | (c << 8) | d
    return ((value ^ first) >> UInt32(32 - length)) == 0


def _v6_in(address: Address, high: UInt64, low: UInt64, length: Int) -> Bool:
    """Whether the IPv6 address is in the range that starts at `high:low` and
    has the prefix `length` (1 to 128)."""
    if length <= 64:
        return ((address._hi ^ high) >> UInt64(64 - length)) == 0
    return address._hi == high and ((address._lo ^ low) >> UInt64(128 - length)) == 0


def _denied_v4(value: UInt32) -> Bool:
    """Whether the IPv4 address is in one of the 16 denied ranges."""
    return (
        # "This network", the unspecified address among it.
        _v4_in(value, 0, 0, 0, 0, 8)
        # Carrier-grade NAT, 100.100.100.200 among it.
        or _v4_in(value, 100, 64, 0, 0, 10)
        # Loopback.
        or _v4_in(value, 127, 0, 0, 0, 8)
        # A provider's metadata and DNS address, which looks global.
        or _v4_in(value, 168, 63, 129, 16, 32)
        # Link-local, 169.254.169.254 among it.
        or _v4_in(value, 169, 254, 0, 0, 16)
        # IETF protocol assignments.
        or _v4_in(value, 192, 0, 0, 0, 24)
        # Documentation (TEST-NET-1).
        or _v4_in(value, 192, 0, 2, 0, 24)
        # AS112.
        or _v4_in(value, 192, 31, 196, 0, 24)
        # AMT.
        or _v4_in(value, 192, 52, 193, 0, 24)
        # The deprecated 6to4 relay anycast.
        or _v4_in(value, 192, 88, 99, 0, 24)
        # AS112 direct delegation.
        or _v4_in(value, 192, 175, 48, 0, 24)
        # Benchmarking.
        or _v4_in(value, 198, 18, 0, 0, 15)
        # Documentation (TEST-NET-2).
        or _v4_in(value, 198, 51, 100, 0, 24)
        # Documentation (TEST-NET-3).
        or _v4_in(value, 203, 0, 113, 0, 24)
        # Multicast.
        or _v4_in(value, 224, 0, 0, 0, 4)
        # Reserved, the broadcast address among it.
        or _v4_in(value, 240, 0, 0, 0, 4)
    )


def _admitted_v6_range(address: Address) -> Bool:
    """Whether the IPv6 address is global unicast (2000::/3) or unique local
    (fc00::/7), and in none of the ranges denied within them."""
    var in_range = (
        _v6_in(address, 0x2000_0000_0000_0000, 0, 3)
        or _v6_in(address, 0xFC00_0000_0000_0000, 0, 7)
    )
    if not in_range:
        return False
    return not (
        # IETF protocol assignments (Teredo, among them, is judged by its IPv4
        # addresses first).
        _v6_in(address, 0x2001_0000_0000_0000, 0, 23)
        # Documentation.
        or _v6_in(address, 0x2001_0DB8_0000_0000, 0, 32)
        # AS112 direct delegation.
        or _v6_in(address, 0x2620_004F_8000_0000, 0, 48)
        # Documentation.
        or _v6_in(address, 0x3FFF_0000_0000_0000, 0, 20)
        # A provider's metadata address, inside fc00::/7.
        or _v6_in(address, 0xFD00_0EC2_0000_0000, 0x254, 128)
    )


def _in_admitted_range(address: Address) -> Bool:
    """Whether `address`, which embeds no other, is global unicast or private
    and none of the addresses denied within those."""
    if address.is_v4():
        return not _denied_v4(UInt32(address._lo))
    return _admitted_v6_range(address)


def _low32(value: UInt64) -> Address:
    """The IPv4 address that is the low 32 bits of `value`."""
    return Address(_is_v4=True, _hi=0, _lo=value & 0xFFFFFFFF)


def _judged_by(address: Address) -> List[Address]:
    """The addresses `address` is judged by: each IPv4 address an IPv6 address
    embeds, or else `address` itself."""
    var out = List[Address]()
    if address.is_v4():
        out.append(address)
        return out^
    var hi = address._hi
    var lo = address._lo
    # IPv4-mapped, IPv4-compatible and the NAT64 well-known prefix: the last
    # 32 bits.
    if (
        _v6_in(address, 0, 0xFFFF_0000_0000, 96)
        or _v6_in(address, 0, 0, 96)
        or _v6_in(address, 0x0064_FF9B_0000_0000, 0, 96)
    ):
        out.append(_low32(lo))
    # 6to4: the 32 bits after the first 16.
    elif _v6_in(address, 0x2002_0000_0000_0000, 0, 16):
        out.append(_low32(hi >> 16))
    # Teredo: the server's address follows the first 32 bits, and the client's,
    # with every bit inverted, is the last 32.
    elif _v6_in(address, 0x2001_0000_0000_0000, 0, 32):
        out.append(_low32(hi))
        out.append(_low32(~lo))
    # The NAT64 prefix for local use, at each prefix length of RFC 6052: bits 64
    # to 71 are empty, so a prefix of n bits puts the IPv4 address in the 32
    # bits after the first n of the 120 left.
    elif _v6_in(address, 0x0064_FF9B_0001_0000, 0, 48):
        var low56 = lo & 0x00FF_FFFF_FFFF_FFFF
        out.append(_low32((low56 >> 40) | (hi << 16)))
        out.append(_low32((low56 >> 32) | (hi << 24)))
        out.append(_low32(low56 >> 24))
        out.append(_low32(lo))
    else:
        out.append(address)
    return out^


struct _Cluster(Movable):
    """The cluster's own addresses and the lock that guards them."""

    var mutex: SpinMutex
    var addresses: List[Address]

    def __init__(out self, var addresses: List[Address]):
        self.mutex = SpinMutex()
        self.addresses = addresses^

    def contains(mut self, address: Address) -> Bool:
        """Whether `address` is one of them (the caller holds the lock)."""
        for ref one in self.addresses:
            if one == address:
                return True
        return False


struct AddressRule(Copyable, Movable):
    """The addresses a callback may be sent to, as section 5.3 of the design
    draws them, and the cluster's own addresses, which it never may. A copy
    shares the set of cluster addresses."""

    var _cluster: ArcPointer[_Cluster]
    var _loopback: Bool

    def __init__(out self, var cluster: List[Address]):
        """The rule of section 5.3, with `cluster` as the cluster's own
        addresses: this instance's listen addresses, the store host's resolved
        addresses and the peer address each host's heartbeat arrives from. An
        IPv4-mapped address among them is kept as the IPv4 address it maps."""
        var kept = List[Address]()
        for ref one in cluster:
            var canonical = one.to_canonical()
            var present = False
            for ref seen in kept:
                if seen == canonical:
                    present = True
            if not present:
                kept.append(canonical)
        self._cluster = ArcPointer[_Cluster](_Cluster(kept^))
        self._loopback = False

    def __init__(out self, *, copy: Self):
        """A rule that shares this one's cluster addresses."""
        self._cluster = copy._cluster
        self._loopback = copy._loopback

    def admit_loopback(self) -> AddressRule:
        """This rule, but admitting the loopback addresses `127.0.0.0/8` and
        `::1` as written, whatever else it says of them: the rule a test's
        sender uses to reach a receiver that listens on loopback. The server
        never uses it. The result shares this rule's cluster addresses."""
        var out = self.copy()
        out._loopback = True
        return out^

    def add_cluster_address(self, address: Address):
        """Denies `address` from now on, as one of the cluster's own, in this
        rule and in every copy of it. An IPv4-mapped address (a peer seen on a
        dual-stack listener) is kept as the IPv4 address it maps, so either
        spelling is denied."""
        var canonical = address.to_canonical()
        ref cluster = self._cluster[]
        cluster.mutex.lock()
        if not cluster.contains(canonical):
            cluster.addresses.append(canonical)
        cluster.mutex.unlock()

    def admits(self, address: Address) -> Bool:
        """Whether a callback may be sent to `address`."""
        if self._loopback and address.is_loopback():
            return True
        var judged = _judged_by(address)
        ref cluster = self._cluster[]
        cluster.mutex.lock()
        var admitted = not cluster.contains(address)
        if admitted:
            for ref one in judged:
                if cluster.contains(one) or not _in_admitted_range(one):
                    admitted = False
                    break
        cluster.mutex.unlock()
        return admitted
