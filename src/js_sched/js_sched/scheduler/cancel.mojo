# =============================================================================
# cancel.mojo: cancelling an operation in any state.
#
# The port of crates/js-sched/src/scheduler/cancel.rs: `Cancelled` and
# `cancel_whole`.
#
# A method of the scheduler, not an `Event`, as `unplace` is: the caller learns of
# the cancel from outside the event stream (a client, its ledger) and calls it
# under the lock that serialises its inputs.
#
# Differences from the Rust code:
# - `Cancelled` is a struct with a tag and the fields of the three variants, built
#   by `Cancelled.Queued`, `Cancelled.Held` and `Cancelled.Nothing`.
# =============================================================================

from js_sched.reservation import ReservationEnd
from js_sched.scheduler.core import Scheduler
from js_sched.scheduler.handoff import drop_operation
from js_sched.scheduler.queueing import release
from js_sched.scheduler.reservation_ops import reservation_ended
from js_types.sched import LeaseId, OperationId, WaiterId, WorkerId
from js_types.sched.usage import RunEnd

comptime _QUEUED: UInt8 = 0
comptime _HELD: UInt8 = 1
comptime _NOTHING: UInt8 = 2


struct Cancelled(Copyable, Movable, Equatable):
    """What `cancel_whole` did."""

    var _tag: UInt8
    # Its callers, for the caller to answer: `Queued` and `Held`.
    var waiters: List[WaiterId]
    # The worker its whole-node mark was on, now free of it: `Queued`.
    var mark: Optional[WorkerId]
    # The released lease: `Held`.
    var lease: Optional[LeaseId]
    # The worker it was on: `Held`.
    var worker: Optional[WorkerId]

    def __init__(out self, *, _tag: UInt8):
        self._tag = _tag
        self.waiters = List[WaiterId]()
        self.mark = Optional[WorkerId]()
        self.lease = Optional[LeaseId]()
        self.worker = Optional[WorkerId]()

    @staticmethod
    def Queued(var waiters: List[WaiterId], var mark: Optional[WorkerId]) -> Self:
        """The operation was queued: it left the queue, with the mark it had."""
        var out = Self(_tag=_QUEUED)
        out.waiters = waiters^
        out.mark = mark^
        return out^

    @staticmethod
    def Held(lease: LeaseId, var worker: WorkerId, var waiters: List[WaiterId]) -> Self:
        """The operation held `lease` on `worker`, leased or running: the lease is
        released there, and the caller stops it on the worker if its `Start` was
        sent."""
        var out = Self(_tag=_HELD)
        out.lease = Optional[LeaseId](lease)
        out.worker = Optional[WorkerId](worker^)
        out.waiters = waiters^
        return out^

    @staticmethod
    def Nothing() -> Self:
        """Nothing was cancelled: the operation is finished (kept for the finished
        retention), or the scheduler does not hold it (unknown, or cancelled
        already)."""
        return Self(_tag=_NOTHING)

    def is_queued(self) -> Bool:
        """Whether this is `Queued`."""
        return self._tag == _QUEUED

    def is_held(self) -> Bool:
        """Whether this is `Held`."""
        return self._tag == _HELD

    def is_nothing(self) -> Bool:
        """Whether this is `Nothing`."""
        return self._tag == _NOTHING

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if len(self.waiters) != len(other.waiters):
            return False
        for i in range(len(self.waiters)):
            if self.waiters[i] != other.waiters[i]:
                return False
        return (
            self.mark == other.mark
            and self.lease == other.lease
            and self.worker == other.worker
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def cancel_whole(mut s: Scheduler, operation: OperationId) -> Cancelled:
    """Cancels `operation`, whatever its state, and forgets it as `forget_queued`
    does, recording nothing (no result, no give-up, no farm fault); a held lease
    is released on its worker. A queued one leaves the queue, and its whole-node
    mark, give-up count and bars go in the same call. A finished operation, or one
    the scheduler does not hold, is left as it is; so cancelling twice is
    cancelling once."""
    var at = s.ops.index_of(operation)
    if at < 0:
        return Cancelled.Nothing()
    if s.ops.value_ref(at).state.is_done():
        return Cancelled.Nothing()
    var holding = s.ops.value_ref(at).state.holding()
    var marked = s.drain.marks.get(operation)
    var mark = Optional[WorkerId]()
    if marked:
        mark = Optional[WorkerId](marked.value().worker.copy())
    reservation_ended(s, operation, ReservationEnd.Cancelled())
    release(s, operation, RunEnd.Cancelled)
    var waiters = drop_operation(s, operation)
    if holding:
        return Cancelled.Held(
            holding.value().lease, holding.value().worker.copy(), waiters^
        )
    return Cancelled.Queued(waiters^, mark^)
