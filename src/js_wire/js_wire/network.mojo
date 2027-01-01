# =============================================================================
# network.mojo: the network of a container job on the wire (design 5.8): the
# ports a start declares, and the ceiling an agent reports in its hello
# (`NetworkCeiling`, under the capabilities `EGRESS_CAPABILITY` and
# `EGRESS_PORTS_CAPABILITY`). The agent writes the ceiling with `insert_into`
# and a server reads it with `from_capabilities`, so both sides read the one
# text.
#
# The port of crates/js-agent-wire/src/network.rs. The level itself is
# `js_types.JobNetwork` and a declared port `js_types.PortMap`; their JSON is
# read and written here (`read_job_network`, `read_port_map`, ...) because the
# wire carries them.
#
# Differs from Rust: `PortFields` holds the list's name and whether the list
# is a native body's, and gives the name of port `n` through `host(n)` and
# `container(n)`, as Rust's arrays of `&'static str` did; `JOB_PORTS` and
# `NATIVE_PORTS` are the two values.
# =============================================================================

from js_types import JobNetwork, PortMap, TextMap
from json import JsonValue

from .check import At, count, split_parts
from .codec import (
    DecodeError,
    begin_array,
    begin_object,
    end_array,
    end_object,
    expect_array,
    expect_object,
    item,
    put_u64,
    read_string,
    req_u16,
    unknown_variant,
    write_string,
)
from .error import Rule, ValidationError
from .limits import MAX_CAPABILITY_VALUE_LEN, MAX_PORTS
from .refusal import INVALID_HELLO, INVALID_JOB

# The capability an agent reports its network ceiling under: `none`,
# `allow-list` or `open`, the most a job it runs may ask for (`--egress`).
# Absent reads as `none`.
comptime EGRESS_CAPABILITY: StaticString = "egress"

# The capability an agent reports the host ports a job may declare under: a
# comma-joined list of `N` and `LO-HI` items, at most `MAX_PORTS` of them
# (`--egress-forward-port`). Absent reads as no port.
comptime EGRESS_PORTS_CAPABILITY: StaticString = "egress-ports"


@fieldwise_init
struct PortFields(ImplicitlyCopyable, Copyable, Movable):
    """The fields a list of declared ports is refused under: the list's own,
    then each host and container port by its place in the list."""

    var native: Bool

    def list(self) -> StaticString:
        """The list's own field: `ports`, or `native.ports`."""
        if self.native:
            return "native.ports"
        return "ports"

    def host(self, n: Int) -> StaticString:
        """The field of the host port at place `n` (0 to 15)."""
        if self.native:
            return _native_host(n)
        return _job_host(n)

    def container(self, n: Int) -> StaticString:
        """The field of the container port at place `n` (0 to 15)."""
        if self.native:
            return _native_container(n)
        return _job_container(n)


# The fields of a container job's `ports` (`JobSpec.ports`).
comptime JOB_PORTS = PortFields(native=False)
# The fields of a native body's `ports` (`NativeSpec.ports`).
comptime NATIVE_PORTS = PortFields(native=True)


def check_ports(fields: PortFields, ports: List[PortMap]) raises ValidationError:
    """The declared ports of a start: at most `MAX_PORTS` (the list's field),
    each host and container port above zero (`ports[n].host`,
    `ports[n].container`, below the list's field), and no host port twice
    (`ports[n].host`, the later one), so no container port is named twice for
    one host port either. A host port below 1024 is allowed here; the agent's
    ceiling decides. Refused under `invalid-job`. The one check of a container
    job's ports and a native body's."""
    var at = At(fields.list(), INVALID_JOB)
    count(at, len(ports), MAX_PORTS)
    for n in range(len(ports)):
        var host = at.at(fields.host(n))
        if ports[n].host == 0:
            raise host.fail(Rule.OutOfRange)
        if ports[n].container == 0:
            raise at.at(fields.container(n)).fail(Rule.OutOfRange)
        for earlier in range(n):
            if ports[earlier].host == ports[n].host:
                raise host.fail(Rule.Duplicate)


@fieldwise_init
struct PortRange(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """A range of host ports, `lo` to `hi`, both included, from 1 to 65535:
    one item of `--egress-forward-port` and of the capability
    `EGRESS_PORTS_CAPABILITY`. Build one with `new` or `parse`."""

    var _lo: UInt16
    var _hi: UInt16

    @staticmethod
    def new(lo: UInt16, hi: UInt16) -> Optional[Self]:
        """The ports `lo` to `hi`; none unless `1 <= lo <= hi`."""
        if lo >= 1 and lo <= hi:
            return Self(lo, hi)
        return None

    @staticmethod
    def parse(text: String) -> Optional[Self]:
        """`N` (one port) or `LO-HI`, each a decimal number from 1 to 65535
        with no sign, space or other character, and `LO` not above `HI`; none
        for anything else."""
        var dash = text.find("-").or_else(-1)
        var lo_text = text.copy()
        var hi_text = text.copy()
        if dash >= 0:
            lo_text = String(text[byte=0:dash])
            hi_text = String(text[byte = dash + 1 :])
        var lo = _port_number(lo_text)
        if not lo:
            return None
        var hi = _port_number(hi_text)
        if not hi:
            return None
        return Self.new(lo.value(), hi.value())

    def lo(self) -> UInt16:
        """The first port."""
        return self._lo

    def hi(self) -> UInt16:
        """The last port."""
        return self._hi

    def contains(self, port: UInt16) -> Bool:
        """Whether `port` is in the range."""
        return port >= self._lo and port <= self._hi

    def __eq__(self, other: Self) -> Bool:
        return self._lo == other._lo and self._hi == other._hi

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `N` for one port, `LO-HI` for more: what `parse` reads."""
        if self._lo == self._hi:
            writer.write(self._lo)
        else:
            writer.write(self._lo, "-", self._hi)


def _port_number(text: String) -> Optional[UInt16]:
    """A decimal port number of one to five digits that fits a `u16`."""
    var n = text.byte_length()
    if n < 1 or n > 5:
        return None
    var acc = 0
    for b in text.as_bytes():
        if b < 0x30 or b > 0x39:
            return None
        acc = acc * 10 + Int(b - 0x30)
    if acc > Int(UInt16.MAX):
        return None
    return UInt16(acc)


struct NetworkCeiling(Copyable, Movable, Equatable):
    """The most network the jobs of a host may ask for: the agent's level and
    the host ports a job may declare (design 5.8). A job above it is refused
    at start (`NETWORK_ABOVE_CEILING`, `PORT_ABOVE_CEILING`); it is never run
    with less than it asked for.

    A hello carries it in its capabilities. An agent that predates the keys
    reports neither, and that reads as level `none` with no port. Such an agent
    also ignores a start's `network` and `ports` and would run the job with
    less than it asked for, so a server must place a job whose `network` is not
    `none`, or that declares a port, only on a host whose ceiling covers it."""

    # The most network a job may ask for.
    var level: JobNetwork
    # The host ports a job may declare; none by default.
    var ports: List[PortRange]

    def __init__(out self):
        """The default ceiling: level `none`, no port."""
        self.level = JobNetwork.None_
        self.ports = List[PortRange]()

    def __init__(out self, level: JobNetwork, var ports: List[PortRange]):
        """The ceiling of `level` and `ports`."""
        self.level = level
        self.ports = ports^

    def insert_into(self, mut capabilities: TextMap):
        """Writes the ceiling into a hello's `capabilities`, replacing what an
        earlier ceiling wrote there: `EGRESS_CAPABILITY` always, and
        `EGRESS_PORTS_CAPABILITY` when it names a port and its list fits
        `MAX_CAPABILITY_VALUE_LEN`, the most any capability value may hold for
        a receiver from before the key. A longer list (up to
        `MAX_EGRESS_PORTS_CAPABILITY_VALUE_LEN`, which this version reads) is
        left out, so an older server never refuses the hello for it; the host
        then reports no port, which a server reads as forwarding none and so
        never places a job that declares one there. The other capabilities
        are left as they are."""
        _ = capabilities.insert(String(EGRESS_CAPABILITY), String(self.level.name()))
        var text = self.ports_text()
        if text.byte_length() > 0 and text.byte_length() <= MAX_CAPABILITY_VALUE_LEN:
            _ = capabilities.insert(String(EGRESS_PORTS_CAPABILITY), text^)
        else:
            _ = capabilities.remove(String(EGRESS_PORTS_CAPABILITY))

    @staticmethod
    def from_capabilities(capabilities: TextMap) raises ValidationError -> Self:
        """The ceiling a hello's `capabilities` report; an absent key reads as
        level `none` and no port, as an agent from before the keys has it.

        Raises `invalid-hello` naming the key: `capabilities.egress` is not a
        level; `capabilities.egress-ports` is not a list of `N` and `LO-HI`
        items, holds more than `MAX_PORTS` of them, or is given with the level
        `none` (no job there has an interface a port could reach)."""
        var named = At("capabilities.egress", INVALID_HELLO)
        var level = JobNetwork.None_
        var level_text = capabilities.get(String(EGRESS_CAPABILITY))
        if level_text:
            try:
                level = JobNetwork.parse(level_text.value())
            except:
                raise named.fail(Rule.BadChars)
        var at = At("capabilities.egress-ports", INVALID_HELLO)
        var text = capabilities.get(String(EGRESS_PORTS_CAPABILITY))
        if not text:
            return Self(level, List[PortRange]())
        var ports = List[PortRange]()
        for part in split_parts(text.value(), 0x2C):
            var range_ = PortRange.parse(part)
            if not range_:
                raise at.fail(Rule.BadChars)
            ports.append(range_.value())
        count(at, len(ports), MAX_PORTS)
        if level.is_none():
            raise at.fail(Rule.Inconsistent)
        return Self(level, ports^)

    def allows(self, level: JobNetwork) -> Bool:
        """Whether a job may ask for `level`: it is not above the ceiling's."""
        return level <= self.level

    def forwards(self, port: UInt16) -> Bool:
        """Whether a job may declare the host port `port`."""
        for range_ in self.ports:
            if range_.contains(port):
                return True
        return False

    def ports_text(self) -> String:
        """The ports as the capability `EGRESS_PORTS_CAPABILITY` says them:
        the items joined with `,`; empty for none."""
        var out = String()
        for i in range(len(self.ports)):
            if i > 0:
                out += ","
            out += String(self.ports[i])
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.level == other.level and self.ports == other.ports

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# ---- the wire form of the js-types the wire carries ------------------------


def read_port_map(v: JsonValue) raises DecodeError -> PortMap:
    """A `PortMap` from its object `{"host": N, "container": N}`; both
    members are required."""
    expect_object(v, "PortMap")
    return PortMap(req_u16(v, "host"), req_u16(v, "container"))


def write_port_map(mut buf: List[UInt8], p: PortMap):
    """Writes `p` as `{"host":N,"container":N}`."""
    var sep = begin_object(buf)
    put_u64(buf, sep, "host", UInt64(p.host))
    put_u64(buf, sep, "container", UInt64(p.container))
    end_object(buf)


def read_port_maps(v: JsonValue) raises DecodeError -> List[PortMap]:
    """A list of `PortMap` from a JSON array."""
    expect_array(v, "ports")
    var out = List[PortMap](capacity=len(v.children))
    for x in v.children:
        out.append(read_port_map(x))
    return out^


def write_port_maps(mut buf: List[UInt8], ports: List[PortMap]):
    """Writes `ports` as a JSON array of port objects."""
    var sep = begin_array(buf)
    for p in ports:
        item(buf, sep)
        write_port_map(buf, p)
    end_array(buf)


def read_job_network(v: JsonValue) raises DecodeError -> JobNetwork:
    """A `JobNetwork` from its text (`none`, `allow-list`, `open`); any other
    text, and any other JSON type, is a `DecodeError`, never a level."""
    var text = read_string(v, "JobNetwork")
    try:
        return JobNetwork.parse(text)
    except:
        raise unknown_variant("JobNetwork", text)


def write_job_network(mut buf: List[UInt8], n: JobNetwork):
    """Writes `n` as its text, a JSON string."""
    write_string(buf, String(n.name()))


# ---- names of the ports' fields --------------------------------------------


def _job_host(n: Int) -> StaticString:
    """The field name of port `n`."""
    if n == 0:
        return "ports[0].host"
    if n == 1:
        return "ports[1].host"
    if n == 2:
        return "ports[2].host"
    if n == 3:
        return "ports[3].host"
    if n == 4:
        return "ports[4].host"
    if n == 5:
        return "ports[5].host"
    if n == 6:
        return "ports[6].host"
    if n == 7:
        return "ports[7].host"
    if n == 8:
        return "ports[8].host"
    if n == 9:
        return "ports[9].host"
    if n == 10:
        return "ports[10].host"
    if n == 11:
        return "ports[11].host"
    if n == 12:
        return "ports[12].host"
    if n == 13:
        return "ports[13].host"
    if n == 14:
        return "ports[14].host"
    return "ports[15].host"


def _job_container(n: Int) -> StaticString:
    """The field name of port `n`."""
    if n == 0:
        return "ports[0].container"
    if n == 1:
        return "ports[1].container"
    if n == 2:
        return "ports[2].container"
    if n == 3:
        return "ports[3].container"
    if n == 4:
        return "ports[4].container"
    if n == 5:
        return "ports[5].container"
    if n == 6:
        return "ports[6].container"
    if n == 7:
        return "ports[7].container"
    if n == 8:
        return "ports[8].container"
    if n == 9:
        return "ports[9].container"
    if n == 10:
        return "ports[10].container"
    if n == 11:
        return "ports[11].container"
    if n == 12:
        return "ports[12].container"
    if n == 13:
        return "ports[13].container"
    if n == 14:
        return "ports[14].container"
    return "ports[15].container"


def _native_host(n: Int) -> StaticString:
    """The field name of port `n`."""
    if n == 0:
        return "native.ports[0].host"
    if n == 1:
        return "native.ports[1].host"
    if n == 2:
        return "native.ports[2].host"
    if n == 3:
        return "native.ports[3].host"
    if n == 4:
        return "native.ports[4].host"
    if n == 5:
        return "native.ports[5].host"
    if n == 6:
        return "native.ports[6].host"
    if n == 7:
        return "native.ports[7].host"
    if n == 8:
        return "native.ports[8].host"
    if n == 9:
        return "native.ports[9].host"
    if n == 10:
        return "native.ports[10].host"
    if n == 11:
        return "native.ports[11].host"
    if n == 12:
        return "native.ports[12].host"
    if n == 13:
        return "native.ports[13].host"
    if n == 14:
        return "native.ports[14].host"
    return "native.ports[15].host"


def _native_container(n: Int) -> StaticString:
    """The field name of port `n`."""
    if n == 0:
        return "native.ports[0].container"
    if n == 1:
        return "native.ports[1].container"
    if n == 2:
        return "native.ports[2].container"
    if n == 3:
        return "native.ports[3].container"
    if n == 4:
        return "native.ports[4].container"
    if n == 5:
        return "native.ports[5].container"
    if n == 6:
        return "native.ports[6].container"
    if n == 7:
        return "native.ports[7].container"
    if n == 8:
        return "native.ports[8].container"
    if n == 9:
        return "native.ports[9].container"
    if n == 10:
        return "native.ports[10].container"
    if n == 11:
        return "native.ports[11].container"
    if n == 12:
        return "native.ports[12].container"
    if n == 13:
        return "native.ports[13].container"
    if n == 14:
        return "native.ports[14].container"
    return "native.ports[15].container"


