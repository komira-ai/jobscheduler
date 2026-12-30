# =============================================================================
# events.mojo: what a provider's reclaim notice names, as the scaler's records
# tell.
#
# The classification half of crates/js-lease-server/src/scaler/events.rs; the rest
# of that file (opening the stream, acting on a notice) is the shell's core
# (`tick.mojo`). A notice names a machine of this pool by the provider's id the
# records hold in `cloud_id`, the mapping the step uses for a list.
# =============================================================================

from js_elastic import HostRef
from js_scaler import Phase, Records


struct Named(Movable):
    """What a reclaim notice names."""

    comptime HELD: UInt8 = 0
    comptime ENDING: UInt8 = 1
    comptime UNKNOWN: UInt8 = 2

    # Which of the three.
    var kind: UInt8
    # For a machine held now, the name of its host.
    var host: String
    # For a machine held now, whether its host has said hello (a booting machine
    # has no host to cordon yet).
    var joined: Bool

    def __init__(out self, kind: UInt8, var host: String, joined: Bool):
        self.kind = kind
        self.host = host^
        self.joined = joined


def named(records: Records, pool: String, id: HostRef) -> Named:
    """The record of `pool` whose provider id is `id`: a machine held now (a
    registered, draining or booting one), a machine of the records that is not held
    (its release is under way or done), or no machine of the records."""
    for ref record in records.instances:
        if record.pool != pool or not record.cloud_id:
            continue
        if record.cloud_id.value() != id.as_str():
            continue
        if record.phase == Phase.Registered or record.phase == Phase.Draining:
            return Named(Named.HELD, record.name.copy(), True)
        if record.phase == Phase.Booting:
            return Named(Named.HELD, record.name.copy(), False)
        return Named(Named.ENDING, String(), False)
    return Named(Named.UNKNOWN, String(), False)
