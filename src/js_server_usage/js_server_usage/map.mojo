# =============================================================================
# map.mojo: the wire form of a node's load, as the plain values the usage seam
# takes.
#
# The port of crates/js-lease-server/src/usage_map.rs: `Mapped`, `lease_of`,
# `load_in`, `limits_of` and `host_of`. A lease id on the wire is the text
# `<term>-<seq>` (`js_wire.lease_parts` is its one parser); a record whose id
# does not parse is left out and counted, never an error.
#
# `js_registry.node_load` is the other converter of the wire load (for the hosts
# view and admission): the two agree except that the active file pages, the
# host's CPU pressure and the host's swap in use are 0 on the usage path
# (`js_usage.node_load_of` sets them so on purpose), and the registry keeps them;
# a test pins that.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - `lease_of` and `host_of` answer an `Optional`; `LeaseParts` is the struct
#   `js_wire.lease_parts` answers where Rust's is a tuple.
# =============================================================================

from js_types import HostId, LeaseId
from js_usage import ClockIn, LoadIn, Limits, MinuteIn
from js_wire import NodeLoad, lease_parts


@fieldwise_init
struct Mapped(Copyable, Movable, Equatable):
    """A load as plain values, and how many of its records were left out because
    their lease id is not `<term>-<seq>`."""

    # The load as the usage seam takes it.
    var load: LoadIn
    # How many records of the load's three lists were left out.
    var unparsable: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.load == other.load and self.unparsable == other.unparsable

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def lease_of(text: String) -> Optional[LeaseId]:
    """The lease a wire id names, if it is of the form `<term>-<seq>`."""
    var parts = lease_parts(text)
    if not parts:
        return None
    return Optional[LeaseId](LeaseId.new(parts.value().term, parts.value().seq))


def load_in(load: NodeLoad) -> Mapped:
    """`load` as plain values. Records with an id that does not parse are
    dropped and counted in `Mapped.unparsable`."""
    var covered = List[LeaseId]()
    for i in range(len(load.covered)):
        var lease = lease_of(load.covered[i])
        if lease:
            covered.append(lease.value())
    var minutes = List[MinuteIn]()
    for i in range(len(load.minutes)):
        var lease = lease_of(load.minutes[i].lease_id)
        if lease:
            minutes.append(
                MinuteIn(
                    lease=lease.value(),
                    minute=load.minutes[i].minute,
                    mean_cores_milli=load.minutes[i].cpu_mean_millis,
                    peak_window_milli=load.minutes[i].cpu_peak_window_millis,
                    working_set_max_bytes=load.minutes[i].ws_max_bytes,
                )
            )
    var clocks = List[ClockIn]()
    for i in range(len(load.clocks)):
        var lease = lease_of(load.clocks[i].lease_id)
        if lease:
            clocks.append(
                ClockIn(
                    lease=lease.value(),
                    started_mono_usec=load.clocks[i].started_mono_usec,
                )
            )
    var kept = len(covered) + len(minutes) + len(clocks)
    var sent = len(load.covered) + len(load.minutes) + len(load.clocks)
    var memory = load.node_memory_bytes()
    return Mapped(
        load=LoadIn(
            seq=load.seq,
            mono_usec=load.mono_usec,
            cpu_usage_usec=load.node_cpu_usec(),
            working_set_bytes=memory[0],
            actions_cpu_limited=load.actions_cpu_limited,
            covered=covered^,
            minutes=minutes^,
            clocks=clocks^,
        ),
        unparsable=UInt64(sent - kept),
    )


def limits_of(cpu_millis: UInt64, memory_bytes: UInt64) -> Limits:
    """What the pool books for a host, as the limits the sink checks a reading
    against: one thread for each started thousandth-block of a core (rounded up,
    at least one, at most `UInt32.MAX`) and the memory in bytes."""
    var threads = cpu_millis // 1000
    if cpu_millis % 1000 != 0:
        threads += 1
    if threads < 1:
        threads = 1
    if threads > UInt64(UInt32.MAX):
        threads = UInt64(UInt32.MAX)
    return Limits(threads=UInt32(threads), memory_bytes=memory_bytes)


def host_of(text: String) -> Optional[HostId]:
    """The host a heartbeat names, if its id is one."""
    try:
        return Optional[HostId](HostId.new(text))
    except:
        return None
