# =============================================================================
# policy.mojo: what the anchor is told: the pool's uids, the endpoints they may reach and the anchor's name.
#
# The port of `crates/js-mac-provision/src/policy.rs`. Each type is checked when it is made, so the renderer cannot
# be handed a policy that would write a rule wider than the operator meant.
#
# Differences from the Rust code: `Ipv4` is this package's own address type (Rust has `std::net::Ipv4Addr`);
# `PolicyError` is a struct with a `kind` and the fields of the variants (the way `js_types` writes its enums with
# payloads), and the constructors `UidRange.new`, `Endpoint.new`, `Endpoint.parse` (Rust's `FromStr`) and
# `AnchorName.new` raise it.
# =============================================================================

from ._text import all_digits, debug_str, join, parse_unsigned, find_byte, split_on

# The lowest uid a range may start at: macOS keeps the uids below 500 for system accounts and gives people uids
# from 501.
comptime MIN_UID: UInt32 = 500
# The highest uid a range may end at: `u32::MAX` is `(uid_t)-1` and the one below it is the account `nobody` has on
# macOS.
comptime MAX_UID: UInt32 = 4294967293
# The most uids a range may hold. pf's `user` takes a list and expands every rule over every listed uid, so the
# anchor grows with the pool; a pool is about ten uids and this leaves room for more without letting a typo write
# thousands of rules.
comptime MAX_POOL_UIDS: UInt32 = 128
# The longest anchor name, in bytes.
comptime MAX_ANCHOR_LEN: Int = 128
# The longest component of an anchor name, in bytes (pf's own limit is 63).
comptime MAX_COMPONENT_LEN: Int = 63


struct Ipv4(Copyable, Movable, Equatable, Writable):
    """An IPv4 address, as its 32-bit value (`192.0.2.10` is `0xC000020A`). It writes the dotted form."""

    var value: UInt32

    def __init__(out self, value: UInt32):
        self.value = value

    @staticmethod
    def new(a: UInt8, b: UInt8, c: UInt8, d: UInt8) -> Self:
        """The address `a.b.c.d`."""
        return Self((UInt32(a) << 24) | (UInt32(b) << 16) | (UInt32(c) << 8) | UInt32(d))

    def octet(self, index: Int) -> UInt8:
        """The `index`th octet, 0 the first (the highest)."""
        return UInt8((self.value >> UInt32(24 - 8 * index)) & 0xFF)

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `a.b.c.d`."""
        writer.write(
            Int(self.octet(0)), ".", Int(self.octet(1)), ".", Int(self.octet(2)), ".", Int(self.octet(3))
        )


struct PolicyError(Copyable, Movable, Equatable, Writable):
    """Why a policy was refused. `kind` names the variant (the constants below); the other fields hold what that
    variant carries and read as empty for the others. It writes the message of the Rust `PolicyError`."""

    # The range holds more uids than `MAX_POOL_UIDS` (`count`).
    comptime TOO_MANY_UIDS: UInt8 = 0
    # The range holds no uid.
    comptime EMPTY_RANGE: UInt8 = 1
    # The range starts among the system accounts (`start`).
    comptime SYSTEM_UIDS: UInt8 = 2
    # The range runs past the last uid a user can have (`start`, `count`).
    comptime UID_OVERFLOW: UInt8 = 3
    # An endpoint is not an IPv4 literal with a port (`text`).
    comptime NOT_IPV4_ENDPOINT: UInt8 = 4
    # An endpoint names port 0 (`addr`).
    comptime ZERO_PORT: UInt8 = 5
    # An endpoint is an address a pool user must not be allowed to reach by name (`addr`, `why`).
    comptime UNREACHABLE: UInt8 = 6
    # An anchor name pf would not take, or one that could name more than one anchor (`text`).
    comptime BAD_ANCHOR: UInt8 = 7

    var kind: UInt8
    var count: UInt32
    var start: UInt32
    var text: String
    var addr: Ipv4
    var why: String

    def __init__(
        out self,
        kind: UInt8,
        count: UInt32,
        start: UInt32,
        var text: String,
        addr: Ipv4,
        var why: String,
    ):
        """Internal: build a value from its raw parts. Use the constructors named for the variants."""
        self.kind = kind
        self.count = count
        self.start = start
        self.text = text^
        self.addr = addr.copy()
        self.why = why^

    @staticmethod
    def too_many_uids(count: UInt32) -> Self:
        """The range holds `count` uids, more than `MAX_POOL_UIDS`."""
        return Self(Self.TOO_MANY_UIDS, count, 0, String(), Ipv4(0), String())

    @staticmethod
    def empty_range() -> Self:
        """The range holds no uid."""
        return Self(Self.EMPTY_RANGE, 0, 0, String(), Ipv4(0), String())

    @staticmethod
    def system_uids(start: UInt32) -> Self:
        """The range starts at `start`, below `MIN_UID`."""
        return Self(Self.SYSTEM_UIDS, 0, start, String(), Ipv4(0), String())

    @staticmethod
    def uid_overflow(start: UInt32, count: UInt32) -> Self:
        """The range of `count` uids from `start` ends past `MAX_UID`."""
        return Self(Self.UID_OVERFLOW, count, start, String(), Ipv4(0), String())

    @staticmethod
    def not_ipv4_endpoint(var text: String) -> Self:
        """`text` is not an IPv4 address and a port."""
        return Self(Self.NOT_IPV4_ENDPOINT, 0, 0, text^, Ipv4(0), String())

    @staticmethod
    def zero_port(addr: Ipv4) -> Self:
        """The endpoint on `addr` names port 0."""
        return Self(Self.ZERO_PORT, 0, 0, String(), addr, String())

    @staticmethod
    def unreachable(addr: Ipv4, var why: String) -> Self:
        """`addr` is an address the anchor must not open, for the reason `why`."""
        return Self(Self.UNREACHABLE, 0, 0, String(), addr, why^)

    @staticmethod
    def bad_anchor(var name: String) -> Self:
        """`name` is not an anchor name."""
        return Self(Self.BAD_ANCHOR, 0, 0, name^, Ipv4(0), String())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.count == other.count
            and self.start == other.start
            and self.text == other.text
            and self.addr == other.addr
            and self.why == other.why
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message of the variant."""
        if self.kind == Self.TOO_MANY_UIDS:
            writer.write("a uid range of ", self.count, " is over the ", MAX_POOL_UIDS, " a pool may hold")
        elif self.kind == Self.EMPTY_RANGE:
            writer.write("the uid range is empty (a count of 0)")
        elif self.kind == Self.SYSTEM_UIDS:
            writer.write(
                "uid ",
                self.start,
                " is below ",
                MIN_UID,
                ": those uids are system accounts and a pool never owns them",
            )
        elif self.kind == Self.UID_OVERFLOW:
            writer.write("uid range of ", self.count, " from ", self.start, " ends past ", MAX_UID)
        elif self.kind == Self.NOT_IPV4_ENDPOINT:
            writer.write(
                "endpoint ",
                debug_str(self.text),
                " is not an IPv4 address and a port, as 192.0.2.10:443",
            )
        elif self.kind == Self.ZERO_PORT:
            writer.write("endpoint ", self.addr, " names port 0")
        elif self.kind == Self.UNREACHABLE:
            writer.write("endpoint address ", self.addr, " is ", self.why)
        else:
            writer.write(
                "anchor name ",
                debug_str(self.text),
                " is not one to ",
                MAX_ANCHOR_LEN,
                " bytes of components [A-Za-z0-9._-] (at most ",
                MAX_COMPONENT_LEN,
                " each) joined by '/'",
            )


struct UidRange(Copyable, Movable, Equatable, Writable):
    """A range of uids, `start` and the `count - 1` after it. It writes `first-last`."""

    var _start: UInt32
    var _last: UInt32

    def __init__(out self, start: UInt32, last: UInt32):
        """Internal: the range from `start` to `last`, unchecked. Use `new`."""
        self._start = start
        self._last = last

    @staticmethod
    def new(start: UInt32, count: UInt32) raises PolicyError -> Self:
        """A range of `count` uids from `start`. Raises `PolicyError` for an empty range, one that starts below
        `MIN_UID`, one that ends past `MAX_UID`, or one of more than `MAX_POOL_UIDS` uids (checked in this
        order)."""
        if count == 0:
            raise PolicyError.empty_range()
        if start < MIN_UID:
            raise PolicyError.system_uids(start)
        var last = UInt64(start) + UInt64(count - 1)
        if last > UInt64(MAX_UID):
            raise PolicyError.uid_overflow(start, count)
        if count > MAX_POOL_UIDS:
            raise PolicyError.too_many_uids(count)
        return Self(start, UInt32(last))

    def first(self) -> UInt32:
        """The first uid."""
        return self._start

    def last(self) -> UInt32:
        """The last uid."""
        return self._last

    def contains(self, uid: UInt32) -> Bool:
        """Whether `uid` is in the range."""
        return uid >= self._start and uid <= self._last

    def pf_user(self) -> String:
        """The range as macOS pf's `user` takes it: `600` for one uid, `{ 600, 601, 602 }` (every uid, both ends
        included) for more.

        pf.conf(5) says the `:` range "does not work for user and group match", so macOS reads `600:602` as a user
        name and refuses it ("unknown user"). The `uid_item` rule in pfctl's `parse.y` (OpenBSD, which Apple's pfctl
        derives from) takes a uid, a unary operator and a uid, or `uid PORTBINARY uid`, and `uids` takes a braced
        list of those. The binary operators are `><` (excludes both ends: `2000 >< 2004` is 2001 to 2003), `<>`
        (the "except" range: below 2000 or above 2004) and `:` (inclusive, unusable here). A list needs no
        operator whose edges could be misread, so the list is used; `UidRange` bounds it at `MAX_POOL_UIDS`."""
        if self._start == self._last:
            return String(self._start)
        var uids = List[String]()
        var uid = UInt64(self._start)
        while uid <= UInt64(self._last):
            uids.append(String(uid))
            uid += 1
        return "{ " + join(uids, ", ") + " }"

    def __eq__(self, other: Self) -> Bool:
        return self._start == other._start and self._last == other._last

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `first-last`."""
        writer.write(self._start, "-", self._last)


def _octet(text: String) -> Optional[UInt8]:
    """One octet of a dotted address: one to three digits, no leading zero, at most 255."""
    if not all_digits(text) or text.byte_length() > 3:
        return None
    if text.byte_length() > 1 and text.as_bytes()[0] == 48:
        return None
    var value = parse_unsigned(text, 255)
    if not value:
        return None
    return Optional[UInt8](UInt8(value.value()))


def _ipv4_of(text: String) -> Optional[Ipv4]:
    """The address in `text` (`a.b.c.d`), or none."""
    var parts = split_on(text, 46)
    if len(parts) != 4:
        return None
    var octets = List[UInt8]()
    for i in range(4):
        var octet = _octet(parts[i])
        if not octet:
            return None
        octets.append(octet.value())
    return Optional[Ipv4](Ipv4.new(octets[0], octets[1], octets[2], octets[3]))


struct Endpoint(Copyable, Movable, Equatable, Writable):
    """An IPv4 address and a TCP port a pool user may connect to. It writes `addr:port`."""

    var _addr: Ipv4
    var _port: UInt16

    def __init__(out self, addr: Ipv4, port: UInt16):
        """Internal: an unchecked endpoint. Use `new` or `parse`."""
        self._addr = addr.copy()
        self._port = port

    @staticmethod
    def new(addr: Ipv4, port: UInt16) raises PolicyError -> Self:
        """An endpoint. Raises `PolicyError` for an address that is unspecified, loopback, link-local (the whole of
        169.254.0.0/16, which holds the cloud metadata address), multicast or broadcast, and for port 0 (checked
        in this order)."""
        var why = String()
        var a = addr.octet(0)
        var b = addr.octet(1)
        if addr.value == 0:
            why = "the unspecified address"
        elif a == 127:
            why = "loopback, which the anchor handles on its own"
        elif a == 169 and b == 254:
            why = "link-local (169.254.0.0/16), where the cloud metadata address is"
        elif a >= 224 and a <= 239:
            why = "multicast"
        elif addr.value == 0xFFFFFFFF:
            why = "the broadcast address"
        if why.byte_length() > 0:
            raise PolicyError.unreachable(addr, why^)
        if port == 0:
            raise PolicyError.zero_port(addr)
        return Self(addr, port)

    @staticmethod
    def parse(text: String) raises PolicyError -> Self:
        """`192.0.2.10:443`: an IPv4 literal. A host name or an IPv6 address is refused: a name would need DNS,
        which the anchor does not let a pool user do."""
        var colon = find_byte(text, 58)
        if colon < 0:
            raise PolicyError.not_ipv4_endpoint(text)
        var addr = _ipv4_of(String(text[byte=0:colon]))
        var digits = String(text[byte=colon + 1 :])
        var port = parse_unsigned(digits, 65535) if all_digits(digits) else Optional[UInt64]()
        if not addr or not port:
            raise PolicyError.not_ipv4_endpoint(text)
        return Self.new(addr.value(), UInt16(port.value()))

    def addr(self) -> Ipv4:
        """The address."""
        return self._addr.copy()

    def port(self) -> UInt16:
        """The port."""
        return self._port

    def less_than(self, other: Self) -> Bool:
        """Whether this endpoint orders before `other`: by address, then by port."""
        if self._addr.value != other._addr.value:
            return self._addr.value < other._addr.value
        return self._port < other._port

    def __eq__(self, other: Self) -> Bool:
        return self._addr == other._addr and self._port == other._port

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `addr:port`."""
        writer.write(self._addr, ":", self._port)


def _component_ok(component: String) -> Bool:
    """Whether `component` is one component of an anchor name: one to 63 bytes of `[A-Za-z0-9._-]`, not `.` or
    `..`."""
    var n = component.byte_length()
    if n == 0 or n > MAX_COMPONENT_LEN:
        return False
    if component == "." or component == "..":
        return False
    var bytes = component.as_bytes()
    for i in range(n):
        var c = bytes[i]
        var alnum = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
        if not (alnum or c == 46 or c == 95 or c == 45):
            return False
    return True


struct AnchorName(Copyable, Movable, Equatable, Writable):
    """A pf anchor path: components of `[A-Za-z0-9._-]` joined by `/`, as `com.apple/com.komira.js`. A wildcard, a
    quote or a space would let the name stand for more than one anchor or end the string the renderer and the plist
    put it in. It writes the name."""

    var _name: String

    def __init__(out self, var name: String):
        """Internal: an unchecked name. Use `new`."""
        self._name = name^

    @staticmethod
    def new(name: String) raises PolicyError -> Self:
        """An anchor name. Raises `PolicyError.bad_anchor` for one that is longer than `MAX_ANCHOR_LEN` bytes or
        has a component `_component_ok` refuses (an empty one included)."""
        if name.byte_length() > MAX_ANCHOR_LEN:
            raise PolicyError.bad_anchor(name)
        var components = split_on(name, 47)
        for i in range(len(components)):
            if not _component_ok(components[i]):
                raise PolicyError.bad_anchor(name)
        return Self(name)

    def as_str(self) -> String:
        """The name."""
        return self._name

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self._name)
