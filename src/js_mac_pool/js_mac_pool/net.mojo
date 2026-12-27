# =============================================================================
# net.mojo: the network levels of a profile and the ports a level names.
#
# The port of crates/js-mac-pool/src/seatbelt/net.rs.
#
# What differs from the Rust crate:
#   - `Ports` is a sorted list of distinct ports (Rust's `BTreeSet<u16>`); `Ports.new` raises `PortsError`.
#   - `Net` is one struct with a level and the ports of the two levels that name ports; each level has a constructor.
#     `Net` writes as Rust's `{:?}` writes the enum (`Off`, `Ports([80, 8080])`).
#   - `Net.narrow` borrows both levels and answers a new one.
# =============================================================================

comptime MAX_PORTS = 64
"""The most ports a list names."""


struct PortsError(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a port list is refused. It writes the message of the Rust crate's `PortsError`."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    comptime Empty = PortsError(_v=0)
    """No port is listed."""
    comptime Zero = PortsError(_v=1)
    """Port 0 is listed."""
    comptime TooMany = PortsError(_v=2)
    """More than `MAX_PORTS` ports are listed."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("no ports listed")
        elif self._v == 1:
            writer.write("port 0 listed")
        else:
            writer.write("too many ports listed")


struct Ports(Copyable, Equatable, Movable, Writable):
    """A non-empty list of distinct non-zero ports, lowest first, at most `MAX_PORTS`."""

    var _list: List[UInt16]

    def __init__(out self, *, _checked: List[UInt16]):
        self._list = _checked.copy()

    @staticmethod
    def new(ports: List[UInt16]) raises PortsError -> Self:
        """The ports of `ports`, each once, lowest first; refused when none, a zero, or more than `MAX_PORTS`."""
        var set = List[UInt16]()
        for i in range(len(ports)):
            var port = ports[i]
            var at = len(set)
            var dup = False
            for k in range(len(set)):
                if set[k] == port:
                    dup = True
                    break
                if port < set[k]:
                    at = k
                    break
            if not dup:
                set.insert(at, port)
        if len(set) == 0:
            raise PortsError.Empty
        if set[0] == 0:
            raise PortsError.Zero
        if len(set) > MAX_PORTS:
            raise PortsError.TooMany
        return Self(_checked=set)

    def list(self) -> List[UInt16]:
        """The ports, lowest first."""
        return self._list.copy()

    def shared(self, other: Self) -> List[UInt16]:
        """The ports both lists name, lowest first."""
        var out = List[UInt16]()
        for i in range(len(self._list)):
            for k in range(len(other._list)):
                if self._list[i] == other._list[k]:
                    out.append(self._list[i])
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self._list == other._list

    def __ne__(self, other: Self) -> Bool:
        return self._list != other._list

    def write_to(self, mut writer: Some[Writer]):
        writer.write("[")
        for i in range(len(self._list)):
            if i > 0:
                writer.write(", ")
            writer.write(self._list[i])
        writer.write("]")


comptime _OFF: UInt8 = 0
comptime _PORTS: UInt8 = 1
comptime _LOOPBACK: UInt8 = 2
comptime _LOOPBACK_UNIX: UInt8 = 3
comptime _REMOTE: UInt8 = 4
comptime _ON: UInt8 = 5


struct Net(Copyable, Equatable, Movable, Writable):
    """How much network a run may use, from none to all; the levels are ordered, and a narrowing takes the lower."""

    var _level: UInt8
    var _ports: Optional[Ports]

    def __init__(out self, *, _level: UInt8, _ports: Optional[Ports] = None):
        self._level = _level
        self._ports = _ports.copy()

    @staticmethod
    def off() -> Self:
        """No network."""
        return Self(_level=_OFF)

    @staticmethod
    def with_ports(ports: Ports) -> Self:
        """Loopback connections to the listed ports only (Rust's `Net::Ports`)."""
        return Self(_level=_PORTS, _ports=Optional[Ports](ports.copy()))

    @staticmethod
    def loopback() -> Self:
        """Loopback connections."""
        return Self(_level=_LOOPBACK)

    @staticmethod
    def loopback_unix() -> Self:
        """Loopback connections and local sockets."""
        return Self(_level=_LOOPBACK_UNIX)

    @staticmethod
    def remote(ports: Ports) -> Self:
        """Loopback, local sockets and outbound connections to the listed ports."""
        return Self(_level=_REMOTE, _ports=Optional[Ports](ports.copy()))

    @staticmethod
    def on() -> Self:
        """All network."""
        return Self(_level=_ON)

    def is_remote(self) -> Bool:
        """Whether this is the `remote` level."""
        return self._level == _REMOTE

    def is_off(self) -> Bool:
        """Whether this is the `off` level."""
        return self._level == _OFF

    def ports(self) -> Optional[Ports]:
        """The ports of the `with_ports` and `remote` levels."""
        return self._ports.copy()

    def level(self) -> UInt8:
        """The rank of the level: off 0, ports 1, loopback 2, loopback_unix 3, remote 4, on 5."""
        return self._level

    def narrow(self, other: Self) -> Self:
        """The more closed of the two levels; two port lists of one kind meet at the ports they share."""
        if self._level == _PORTS and other._level == _PORTS:
            var shared = self._ports.value().shared(other._ports.value())
            try:
                return Self.with_ports(Ports.new(shared))
            except:
                return Self.off()
        if self._level == _REMOTE and other._level == _REMOTE:
            var shared = self._ports.value().shared(other._ports.value())
            try:
                return Self.remote(Ports.new(shared))
            except:
                return Self.loopback_unix()
        if self._level <= other._level:
            return self.copy()
        return other.copy()

    def __eq__(self, other: Self) -> Bool:
        if self._level != other._level:
            return False
        if Bool(self._ports) and Bool(other._ports):
            return self._ports.value() == other._ports.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self._level == _OFF:
            writer.write("Off")
        elif self._level == _PORTS:
            writer.write("Ports(", self._ports.value(), ")")
        elif self._level == _LOOPBACK:
            writer.write("Loopback")
        elif self._level == _LOOPBACK_UNIX:
            writer.write("LoopbackUnix")
        elif self._level == _REMOTE:
            writer.write("Remote(", self._ports.value(), ")")
        else:
            writer.write("On")
