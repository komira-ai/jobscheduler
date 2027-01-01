# =============================================================================
# net_labels.mojo: the host ports and the network a run's labels record, read
# back at adoption, and what becomes of the host ports of an adopted run.
#
# The port of `recorded_host_ports`, `recorded_network`, `answered` and
# `Net::offer_again` of `crates/js-agent/src/crun/net.rs`. The writing of the
# labels is the start's (J19): the runtime of this step records the network
# `none` and no ports.
#
# Out of scope here (J19): the egress port that takes a wired run's wiring
# over, and the forwarder that listens at a host port. Adoption takes what the
# Rust has when they are absent: a runtime with no egress adopts a `none` run
# or one with no network label and removes a wired one; a run that records host
# ports is adopted and marked as one that lost them (`lost_ports`), which the
# lifecycle stops.
#
# Differences from Rust: `HostPort` has no protocol (it is always TCP), and the
# `JobNetwork` level is a `NetLevel` of its own with the three names the labels
# hold.
# =============================================================================

from js_supervise import parse_unsigned
from js_types import TextMap

from .labels import LABEL_HOST_PORTS, LABEL_NETWORK, LABEL_NETWORK_PORTS
from .paths import split_on


struct LabelError(Copyable, Movable, Writable):
    """Why a label is not what the agent writes."""

    var message: String
    """The text of the refusal."""

    def __init__(out self, var message: String):
        self.message = message^

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


struct HostPort(Copyable, Equatable, Movable, Writable):
    """One host port a run is offered: the port on the host and the port of
    the job it reaches (TCP)."""

    var host_port: UInt16
    """The port on the host."""
    var job_port: UInt16
    """The port of the job's container."""

    def __init__(out self, host_port: UInt16, job_port: UInt16):
        self.host_port = host_port
        self.job_port = job_port

    def __eq__(self, other: Self) -> Bool:
        return self.host_port == other.host_port and self.job_port == other.job_port

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<host>:<job>`."""
        writer.write(self.host_port, ":", self.job_port)


struct PortMap(Copyable, Equatable, Movable, Writable):
    """One port a wired run declared: a port of the host mapped to one of the
    container."""

    var host: UInt16
    """The port on the host."""
    var container: UInt16
    """The port in the container."""

    def __init__(out self, host: UInt16, container: UInt16):
        self.host = host
        self.container = container

    def __eq__(self, other: Self) -> Bool:
        return self.host == other.host and self.container == other.container

    def write_to(self, mut writer: Some[Writer]):
        """Writes `<host>:<container>`."""
        writer.write(self.host, ":", self.container)


struct NetLevel(Equatable, ImplicitlyCopyable, Movable, Writable):
    """The network a run was admitted at."""

    var _v: Int

    comptime NONE = NetLevel(0)
    """Loopback only."""
    comptime ALLOW_LIST = NetLevel(1)
    """The hosts of an allow list."""
    comptime OPEN = NetLevel(2)
    """Any host."""

    def __init__(out self, v: Int):
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def name(self) -> String:
        """`none`, `allow-list` or `open`."""
        if self._v == 1:
            return "allow-list"
        if self._v == 2:
            return "open"
        return "none"

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self.name())


struct RecordedNetwork(Copyable, Movable):
    """The network the labels of a run record."""

    var level: NetLevel
    """The level the run was admitted at."""
    var ports: List[PortMap]
    """The ports it declared."""

    def __init__(out self, level: NetLevel, var ports: List[PortMap]):
        self.level = level
        self.ports = ports^


def _port(text: String) -> Optional[UInt16]:
    """`text` as a port: decimal digits (a `+` may lead), not 0, at most
    65535, as `u16::from_str` with the zero refused."""
    var found = parse_unsigned(Span(text.as_bytes()), UInt64(UInt16.MAX))
    if not found or found.value() == 0:
        return None
    return Optional[UInt16](UInt16(found.value()))


def _pair(entry: String) -> Optional[List[UInt16]]:
    """The two ports of `host:container`; nothing for another text."""
    var sides = split_on(entry, 58)
    if len(sides) != 2:
        return None
    var host = _port(sides[0])
    var container = _port(sides[1])
    if not host or not container:
        return None
    var both = List[UInt16]()
    both.append(host.value())
    both.append(container.value())
    return Optional[List[UInt16]](both^)


def recorded_host_ports(labels: TextMap) raises LabelError -> List[HostPort]:
    """The host ports the label `LABEL_HOST_PORTS` of `labels` records: none
    without it.

    Raises:
        `LabelError`: the label is there and is not a list of host ports
        as a start writes them.
    """
    var ports = List[HostPort]()
    var text = labels.get(String(LABEL_HOST_PORTS))
    if not text:
        return ports^
    var entries = split_on(text.value(), 44)
    for i in range(len(entries)):
        var sides = split_on(entries[i], 58)
        var host = Optional[UInt16]()
        var job = Optional[UInt16]()
        if len(sides) == 1:
            host = _port(sides[0])
            job = host
        elif len(sides) == 2:
            host = _port(sides[0])
            job = _port(sides[1])
        if not host or not job:
            raise LabelError(
                "the label " + String(LABEL_HOST_PORTS) + " is not a list of host ports"
            )
        ports.append(HostPort(host.value(), job.value()))
    return ports^


def recorded_network(labels: TextMap) raises LabelError -> Optional[RecordedNetwork]:
    """The network the labels `LABEL_NETWORK` and `LABEL_NETWORK_PORTS` of
    `labels` record: none without the first (a run an agent that did not
    record it started).

    Raises:
        `LabelError`: a label is there and is not what the agent writes.
    """
    var named = labels.get(String(LABEL_NETWORK))
    if not named:
        return None
    var level = NetLevel.NONE
    if named.value() == "allow-list":
        level = NetLevel.ALLOW_LIST
    elif named.value() == "open":
        level = NetLevel.OPEN
    elif named.value() != "none":
        raise LabelError("the label " + String(LABEL_NETWORK) + " is not what the agent writes")
    var text = labels.get(String(LABEL_NETWORK_PORTS))
    var ports = List[PortMap]()
    if not text:
        return Optional[RecordedNetwork](RecordedNetwork(level, ports^))
    var entries = split_on(text.value(), 44)
    for i in range(len(entries)):
        var both = _pair(entries[i])
        if not both:
            raise LabelError(
                "the label " + String(LABEL_NETWORK_PORTS) + " is not what the agent writes"
            )
        ports.append(PortMap(both.value()[0], both.value()[1]))
    return Optional[RecordedNetwork](RecordedNetwork(level, ports^))


def answered(why: String) -> Bool:
    """Whether `why`, what asking for a container's pid failed with, is the
    answer of `crun state` that names no usable pid: a container that is
    ending."""
    return why.startswith("crun state: no pid in") or why.endswith("is not a pid")


def lost_ports(ports: List[HostPort], pid: Optional[UInt32], why: String) -> Optional[String]:
    """Why the host ports of an adopted run are lost, as the Rust has it with
    no forwarder to offer them again: none when it records none, or its
    container names no usable pid because it is ending (`pid` is what `crun
    state` named; `why` is what the ask failed with when it named none);
    `find the container's pid: <why>` when the ask failed; else that this agent
    offers no host port."""
    if len(ports) == 0:
        return None
    if not pid:
        if answered(why):
            return None
        return Optional[String]("find the container's pid: " + why)
    return Optional[String]("this agent offers no host port")
