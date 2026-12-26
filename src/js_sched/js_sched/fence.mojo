# =============================================================================
# fence.mojo: lease timing: the re-dispatch grace G on the scheduler's side and
# the self-fence T on the worker's side.
#
# The port of crates/js-sched/src/fence.rs. The constants and the argument
# that relates them live in `js_types.sched.fence`, so the scheduler and the
# host agent share one definition; they are re-exported here, with their
# `_NS` names (UInt64 nanoseconds). What stays in this module is `SelfFence`,
# the worker's clock. The Rust `Default` is the initializer with no argument,
# which `new` also gives.
# =============================================================================

from js_types.sched import FarmTime
from js_types.sched.fence import (
    HANDOVER_GRACE_NS,
    LEADER_LEASE_MARGIN_NS,
    LEASE_GRACE_NS,
    SELF_FENCE_NS,
    SESSION_SWITCH_GRACE_NS,
    START_GRACE_NS,
    START_VALIDITY_NS,
)


struct SelfFence(Copyable, Movable, Equatable):
    """A worker's self-fence clock, kept by the daemon.

    The worker records the send time of each heartbeat the scheduler
    acknowledges. It may start or keep running a self-fenced lease only while
    the newest of those is less than `SELF_FENCE_NS` old. A worker that has
    never been acknowledged may not run one at all. Lease kinds with
    `FencePolicy.RunOn` ignore the fence."""

    var _newest_acked_send: Optional[FarmTime]

    def __init__(out self):
        """A fence that has seen no acknowledgement: it allows nothing."""
        self._newest_acked_send = Optional[FarmTime]()

    @staticmethod
    def new() -> Self:
        """A fence that has seen no acknowledgement: it allows nothing."""
        return Self()

    def acknowledged(mut self, sent_at: FarmTime):
        """The scheduler acknowledged the heartbeat this worker sent at
        `sent_at`. An older acknowledgement arriving late never moves the
        deadline back."""
        if Bool(self._newest_acked_send) and sent_at <= self._newest_acked_send.value():
            return
        self._newest_acked_send = Optional[FarmTime](sent_at)

    def deadline(self) -> Optional[FarmTime]:
        """The time at which self-fenced leases must stop, if any heartbeat
        was acknowledged."""
        if not self._newest_acked_send:
            return Optional[FarmTime]()
        return Optional[FarmTime](self._newest_acked_send.value().saturating_add(SELF_FENCE_NS))

    def allows(self, now: FarmTime) -> Bool:
        """Whether a self-fenced lease may run at `now`."""
        var deadline = self.deadline()
        return Bool(deadline) and now < deadline.value()

    def __eq__(self, other: Self) -> Bool:
        if not self._newest_acked_send or not other._newest_acked_send:
            return Bool(self._newest_acked_send) == Bool(other._newest_acked_send)
        return self._newest_acked_send.value() == other._newest_acked_send.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
