# =============================================================================
# placer.mojo: the placer the registry tells of its hosts.
#
# The port of crates/js-registry/src/placer.rs. The registry tells a placer
# when a host is listed, reshaped or gone, what each host's load and jobs'
# memory are, and asks it whether it holds work on a host. Every call is made
# while the registry holds its own lock, and a placer never calls the registry.
# A placer that cannot answer `holds_work_on` at once must answer `true`.
#
# Differences from Rust:
#   - The memory of a host's jobs is an `OrderedMap[String, UInt64]`, where
#     Rust has a `BTreeMap<String, u64>`; a reading is an `Optional[NodeLoad]`
#     (a copy), where Rust passes `Option<&NodeLoad>`.
#   - A `Placer` is `Copyable`: a copy of a placer is the same placer (it
#     shares its state), so the registry and the caller each hold one.
#   - `NullPlacer` is the placer that takes every default, which Rust's tests
#     call `Plain`.
# =============================================================================

from js_types import HostId, Shape
from js_types.sched.usage import NodeLoad

from .ordered import OrderedMap


trait Placer(Copyable, Movable, Deinitable):
    """The placer the registry tells of its hosts. Every method has a default
    that does nothing (`holds_work_on` answers false), so an implementer takes
    only the calls it needs."""

    def host_up(self, host: HostId, shape: Shape):
        """A host was listed with `shape` (a hello, or a host put back). The
        default does nothing."""
        pass

    def host_reshaped(self, host: HostId, shape: Shape):
        """A host's listing changed to `shape` because its heartbeat reported
        other swap facts. The default does nothing."""
        pass

    def heard(self, host: HostId, load: Optional[NodeLoad]):
        """A heartbeat of `host` was accepted; `load` is the reading it carried
        and the registry kept, or none. The default does nothing."""
        pass

    def jobs_memory(self, host: HostId, memory: OrderedMap[String, UInt64]):
        """The memory each running job of `host` holds, by job id, as its
        heartbeat reported. The default does nothing."""
        pass

    def host_gone(self, host: HostId):
        """A host is no longer listed. The default does nothing."""
        pass

    def holds_work_on(self, host: HostId) -> Bool:
        """Whether the placer holds work on `host`, so the registry must not
        forget it. The default answers false."""
        return False


struct NullPlacer(Placer, Copyable, Movable):
    """A placer that takes every default: it holds no work and keeps nothing
    of what it is told."""

    def __init__(out self):
        """The placer."""
        pass
