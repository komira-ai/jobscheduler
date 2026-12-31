# =============================================================================
# ceiling.mojo: the network a host's agent advertises, and whether a job's
# network and host ports are within it (design 5.8: the agent advertises its
# ceiling, and a job that needs more than a host's ceiling finds that host not
# capable; design 5.6, step 2).
#
# The port of crates/js-sched/src/ceiling.rs: `ceiling_of`, `BeyondCeiling`
# and `within_ceiling`.
#
# A host's ceiling is read from the capabilities its hello reported
# (`js_wire.NetworkCeiling`). An agent that predates the keys reports neither,
# and reads as level `none` with no port, so a job that asks for a network or
# declares a port is never placed on it. This module reads no clock and keeps
# no state.
#
# Differences from the Rust code:
# - `Capabilities` is `js_types.TextMap`.
# - `ceiling_of` catches the `ValidationError` that `from_capabilities`
#   raises and returns the default ceiling, as Rust's `unwrap_or_default`
#   does with the `Err`.
# - `within_ceiling` returns the refusal as an `Optional[BeyondCeiling]`
#   (empty when the job is within the ceiling) where Rust returns
#   `Result<(), BeyondCeiling>`, and takes the ports as a `List[UInt16]`.
# - `BeyondCeiling` is a struct with a tag and the fields of its variants,
#   with `Network(asked, ceiling)` and `Port(port)` named as the Rust variants.
#   Its `Writable` writes the Rust `Display` (the `thiserror` message).
# =============================================================================

from js_types import JobNetwork, TextMap
from js_wire import NetworkCeiling

comptime _NETWORK: UInt8 = 0
comptime _PORT: UInt8 = 1


def ceiling_of(capabilities: TextMap) -> NetworkCeiling:
    """The ceiling `capabilities` advertise. Absent keys read as level `none`
    and no port, and so do capabilities that cannot be read as a ceiling (the
    heartbeat path reads them the same way)."""
    try:
        return NetworkCeiling.from_capabilities(capabilities)
    except:
        return NetworkCeiling()


@fieldwise_init
struct BeyondCeiling(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a job is above a host's ceiling."""

    var _tag: UInt8
    # The level the job asks for: `Network`.
    var _asked: JobNetwork
    # The level the host allows: `Network`.
    var _ceiling: JobNetwork
    # The host port the host does not forward: `Port`.
    var _port: UInt16

    @staticmethod
    def Network(asked: JobNetwork, ceiling: JobNetwork) -> Self:
        """The job asks for more network than the host allows: it asks for
        `asked`, the host allows `ceiling`."""
        return Self(_tag=_NETWORK, _asked=asked, _ceiling=ceiling, _port=UInt16(0))

    @staticmethod
    def Port(port: UInt16) -> Self:
        """The job declares a host port the host does not forward."""
        return Self(
            _tag=_PORT, _asked=JobNetwork.None_, _ceiling=JobNetwork.None_, _port=port
        )

    def is_network(self) -> Bool:
        """Whether this is `Network`."""
        return self._tag == _NETWORK

    def is_port(self) -> Bool:
        """Whether this is `Port`."""
        return self._tag == _PORT

    def asked(self) -> JobNetwork:
        """The level the job asks for (`Network`; `none` for `Port`)."""
        return self._asked

    def ceiling(self) -> JobNetwork:
        """The level the host allows (`Network`; `none` for `Port`)."""
        return self._ceiling

    def port(self) -> UInt16:
        """The host port the host does not forward (`Port`; 0 for `Network`)."""
        return self._port

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self._asked == other._asked
            and self._ceiling == other._ceiling
            and self._port == other._port
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text: `network open is above the host's
        ceiling none`, or `host port 8080 is not one the host forwards`."""
        if self._tag == _NETWORK:
            writer.write(
                "network ", self._asked, " is above the host's ceiling ", self._ceiling
            )
        else:
            writer.write("host port ", self._port, " is not one the host forwards")


def within_ceiling(
    ceiling: NetworkCeiling, network: JobNetwork, host_ports: List[UInt16]
) -> Optional[BeyondCeiling]:
    """Whether a job asking for `network` and declaring `host_ports` is within
    `ceiling`: its level is not above the ceiling's and the host forwards every
    port.

    Returns `BeyondCeiling.Network` when the level is above the ceiling's,
    checked first; otherwise `BeyondCeiling.Port` for the first of
    `host_ports`, in the order given, that the host does not forward; empty
    when the job is within the ceiling."""
    if not ceiling.allows(network):
        return Optional[BeyondCeiling](BeyondCeiling.Network(network, ceiling.level))
    for port in host_ports:
        if not ceiling.forwards(port):
            return Optional[BeyondCeiling](BeyondCeiling.Port(port))
    return Optional[BeyondCeiling]()
