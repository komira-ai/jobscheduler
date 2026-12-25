# =============================================================================
# booking.mojo: what a host holds, as the booking table, the placement engine
# and the host listing read it: `Held`, one lease on a host; `Candidate`, a
# host a start could be booked on; and `HostCapacity`, one listed host and the
# leases it holds.
#
# The port of `js_types::booking` (crates/js-types/src/booking.rs). Plain
# records: each is built with `Type(field, ...)` in the Rust field order and
# compares by all its fields.
# =============================================================================

from .ids import HostId, LeaseId
from .memory import MemoryHeadroom
from .resources import Resources
from .shape import Shape


@fieldwise_init
struct Held(Copyable, Movable, Equatable):
    """One lease on a host and what it books there."""

    # The lease.
    var lease: LeaseId
    # What it books on the host: its own resources, or the whole shape for a
    # lease that books the whole host.
    var resources: Resources
    # Whether the lease books the whole host, whatever its resources add up
    # to.
    var whole: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.resources == other.resources
            and self.whole == other.whole
        )


@fieldwise_init
struct Candidate(Copyable, Movable, Equatable):
    """A host a start could be booked on: it fits the request, has room for it
    and is eligible. The booking table shows the candidates to the caller's
    choice."""

    # The host.
    var host: HostId
    # What the host offers to be booked.
    var shape: Shape
    # The leases booked on it, in the order they were booked.
    var leases: List[Held]

    def __eq__(self, other: Self) -> Bool:
        if self.host != other.host or self.shape != other.shape:
            return False
        if len(self.leases) != len(other.leases):
            return False
        for i in range(len(self.leases)):
            if self.leases[i] != other.leases[i]:
                return False
        return True


@fieldwise_init
struct HostCapacity(Copyable, Movable, Equatable):
    """One host of a pool's capacity and who holds it."""

    # The host.
    var host: HostId
    # What the host offers to be booked: its memory is already cut to the
    # pool's `memory_schedulable_percent`.
    var shape: Shape
    # The memory the operator configured for the host, the percent of it that
    # is booked and what that comes to (the memory of `shape`).
    var memory: MemoryHeadroom
    # The lease booked first on the host, or empty when it is free. A host
    # that books many leases has more: read `leases` to see them all.
    var leased_to: Optional[LeaseId]
    # Every lease booked on the host, in the order they were booked. Empty
    # when the host is free; `leased_to` is the first of them.
    var leases: List[LeaseId]

    def __eq__(self, other: Self) -> Bool:
        if self.host != other.host or self.shape != other.shape:
            return False
        if self.memory != other.memory:
            return False
        if Bool(self.leased_to) != Bool(other.leased_to):
            return False
        if self.leased_to and self.leased_to.value() != other.leased_to.value():
            return False
        if len(self.leases) != len(other.leases):
            return False
        for i in range(len(self.leases)):
            if self.leases[i] != other.leases[i]:
                return False
        return True
