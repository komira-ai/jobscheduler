# =============================================================================
# host_view.mojo: what the registry shows of one host.
#
# The port of `HostView` of crates/js-registry/src/registry.rs and of its
# `placement_shape` of crates/js-registry/src/registry/view.rs. The view is
# built by the registry (`Registry.hosts`); a host that is lost shows no load.
#
# Differences from Rust:
#   - `HostView` is equal to another when every field is, with the wire `Taint`
#     compared field for field.
#   - `lease`, `leases`, `reserved_for` and `drain_deadline` are always empty,
#     as they are in Rust.
# =============================================================================

from js_types import (
    CordonHolder,
    HostId,
    HostMark,
    HostState,
    LeaseId,
    MemoryHeadroom,
    RequestId,
    Shape,
    TextMap,
    Timestamp,
)
from js_types.sched.usage import NodeLoad
from js_wire import Phase, Taint

from ._eq import opt_eq, opt_taint_eq
from .config_shape import placement_shape
from .load import LoadSeconds


def _ids_eq(a: List[LeaseId], b: List[LeaseId]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


@fieldwise_init
struct HostView(Copyable, Movable, Equatable):
    """What the registry shows of a host."""

    # The host's id.
    var id: HostId
    # Where the host's session stands.
    var state: HostState
    # The phase the host last announced.
    var phase: Phase
    # Always none: no lease is booked on a host.
    var lease: Optional[LeaseId]
    # Always empty: no lease is booked on a host.
    var leases: List[LeaseId]
    # What the host is listed with: the pool's shape for it, as booked.
    var shape: Shape
    # The host's memory, and the percent of it that is booked.
    var memory: MemoryHeadroom
    # The shape the host claimed in its hello.
    var claim: Optional[Shape]
    # Whether the host is placed by what its hello reports.
    var by_hello: Bool
    # The labels the host announced.
    var labels: TextMap
    # The agent's version text.
    var agent_version: Optional[String]
    # The session's epoch.
    var epoch: UInt64
    # Whether the host has been heard since its hello (a host put back has not
    # said hello, and reads as heard).
    var heard_since_hello: Bool
    # Whether the host holds a run, so it cannot be released.
    var releasing: Bool
    # The taint the registry holds.
    var taint: Optional[Taint]
    # How the host is set aside.
    var mark: Optional[HostMark]
    # Always none: no host is reserved for a request.
    var reserved_for: Optional[RequestId]
    # Always none: no host has a drain deadline.
    var drain_deadline: Optional[Timestamp]
    # When the cordon lapses, when one is in force.
    var cordon_until: Optional[Timestamp]
    # Who holds the cordon.
    var cordon_holder: Optional[CordonHolder]
    # The latest load reading; none for a lost host.
    var load: Optional[NodeLoad]
    # The per-second series of that reading; empty for a lost host.
    var load_seconds: LoadSeconds
    # How many times the kernel's OOM killer ran for the actions group; none
    # for a lost host.
    var actions_oom_events: Optional[UInt64]
    # The host's swap in use, in bytes; none for a lost host.
    var host_swap_used_bytes: Optional[UInt64]
    # The host's swap size, in bytes.
    var swap_bytes: Optional[UInt64]
    # The agent's own resident memory, in bytes; none for a lost host.
    var agent_rss_bytes: Optional[UInt64]
    # When the agent program started, in seconds since the epoch.
    var agent_start_secs: Optional[UInt64]

    def placement_shape(self) -> Shape:
        """The shape the host is placed on: its listed shape with the keys
        only its claim sets taken from the claim (`placement_shape`)."""
        return placement_shape(self.shape, self.claim, self.by_hello)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.state == other.state
            and self.phase == other.phase
            and opt_eq(self.lease, other.lease)
            and _ids_eq(self.leases, other.leases)
            and self.shape == other.shape
            and self.memory == other.memory
            and opt_eq(self.claim, other.claim)
            and self.by_hello == other.by_hello
            and self.labels == other.labels
            and opt_eq(self.agent_version, other.agent_version)
            and self.epoch == other.epoch
            and self.heard_since_hello == other.heard_since_hello
            and self.releasing == other.releasing
            and opt_taint_eq(self.taint, other.taint)
            and opt_eq(self.mark, other.mark)
            and opt_eq(self.reserved_for, other.reserved_for)
            and opt_eq(self.drain_deadline, other.drain_deadline)
            and opt_eq(self.cordon_until, other.cordon_until)
            and opt_eq(self.cordon_holder, other.cordon_holder)
            and opt_eq(self.load, other.load)
            and self.load_seconds == other.load_seconds
            and opt_eq(self.actions_oom_events, other.actions_oom_events)
            and opt_eq(self.host_swap_used_bytes, other.host_swap_used_bytes)
            and opt_eq(self.swap_bytes, other.swap_bytes)
            and opt_eq(self.agent_rss_bytes, other.agent_rss_bytes)
            and opt_eq(self.agent_start_secs, other.agent_start_secs)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
