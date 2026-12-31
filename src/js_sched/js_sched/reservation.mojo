# =============================================================================
# reservation.mojo: how each large request's reservation went, as the
# scheduler reports it to its observer: one `ReservationRecord` per request
# when it leaves the queue (it starts, or it is cancelled), and one
# `LeaseRelease` per lease when the lease ends.
#
# The port of crates/js-sched/src/reservation.rs: `ReservationEvent`,
# `ReservationRecord`, `ReservationEnd` and `LeaseRelease`.
#
# A large request is one that fits no worker now and that the scheduler holds a
# worker for while that worker empties: a whole-machine request, an action
# that owns its worker, or a blocked head of the queue. As a `Requeue` is, a
# record changes no state outside the scheduler, so it is not an `Effect`. They
# live in memory only: no log record, store row or wire message carries them.
#
# Differences from the Rust code:
# - `ReservationEvent` and `ReservationEnd` are structs with a tag and the
#   fields their variants carry, as `js_sched.input.Event` is: the variant
#   functions (`ReservationEvent.Ended`, `ReservationEnd.Started`, ...) are
#   named as the Rust variants and `is_<variant>` tells the variant. A field a
#   variant does not carry holds its default.
# - `Duration` is `UInt64` nanoseconds: `LeaseRelease.estimate` is an
#   `Optional[UInt64]` of nanoseconds.
# =============================================================================

from js_types.sched import FarmTime, LeaseId, OperationId, WorkerId

comptime _STARTED: UInt8 = 0
comptime _CANCELLED: UInt8 = 1
comptime _REFUSED: UInt8 = 2
comptime _FINISHED: UInt8 = 3
comptime _TAKEN_ELSEWHERE: UInt8 = 4


struct ReservationEnd(Copyable, Movable, Equatable):
    """How a large request left the queue."""

    var _tag: UInt8
    # The worker it was granted: `Started`.
    var _worker: WorkerId

    def __init__(out self, *, _tag: UInt8, var _worker: WorkerId):
        self._tag = _tag
        self._worker = _worker^

    @staticmethod
    def Started(var worker: WorkerId) -> Self:
        """It was granted a lease on `worker`."""
        return Self(_tag=_STARTED, _worker=worker^)

    @staticmethod
    def Cancelled() -> Self:
        """It was cancelled (the scheduler's `cancel_whole`)."""
        return Self(_tag=_CANCELLED, _worker=WorkerId.new(""))

    @staticmethod
    def Refused() -> Self:
        """It was refused, its refusal committed (no worker could run it for
        the unservable wait, or it lost too many leases)."""
        return Self(_tag=_REFUSED, _worker=WorkerId.new(""))

    @staticmethod
    def Finished() -> Self:
        """A result of an earlier run of it was committed while it waited to
        run again."""
        return Self(_tag=_FINISHED, _worker=WorkerId.new(""))

    @staticmethod
    def TakenElsewhere() -> Self:
        """Another scheduler of the same state store took it (the scheduler's
        `forget_queued`)."""
        return Self(_tag=_TAKEN_ELSEWHERE, _worker=WorkerId.new(""))

    def is_started(self) -> Bool:
        """Whether this is `Started`."""
        return self._tag == _STARTED

    def is_cancelled(self) -> Bool:
        """Whether this is `Cancelled`."""
        return self._tag == _CANCELLED

    def is_refused(self) -> Bool:
        """Whether this is `Refused`."""
        return self._tag == _REFUSED

    def is_finished(self) -> Bool:
        """Whether this is `Finished`."""
        return self._tag == _FINISHED

    def is_taken_elsewhere(self) -> Bool:
        """Whether this is `TakenElsewhere`."""
        return self._tag == _TAKEN_ELSEWHERE

    def worker(self) -> Optional[WorkerId]:
        """The worker it was granted: set for `Started` only."""
        if self._tag == _STARTED:
            return Optional[WorkerId](self._worker.copy())
        return Optional[WorkerId]()

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self._worker == other._worker

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct ReservationRecord(Copyable, Movable, Equatable):
    """How one large request's reservation went, from the round it was first
    blocked to the one it left the queue in.

    A request blocked again after it started (its lease given up and the
    request queued again) is a new reservation, with a record of its own when
    it leaves the queue again."""

    # The request.
    var operation: OperationId
    # The first placement round it was blocked in: a whole-machine request or
    # an action that owns its worker that was not placed (no worker fit it, or
    # the round had placed its limit or a whole-node cap kept it off a quiet
    # worker before it was reached), or the round it first held a worker as a
    # blocked head.
    var blocked_at: FarmTime
    # The first round it held a worker; empty if it never held one.
    var reserved_at: Optional[FarmTime]
    # The start the pick expected on the worker it first held, in that round;
    # empty when it never held one or the pick did not know when the request
    # could start (a hold made without whole-node settings, say).
    var estimated_start: Optional[FarmTime]
    # The start expected on the worker it held in the last round it held one;
    # empty as for `estimated_start`.
    var last_estimate: Optional[FarmTime]
    # How many times its hold went to another worker than the one it held
    # before.
    var moves: UInt32
    # The work placed as backfill on the worker it held while it waited, in
    # core-seconds (booked cores times the time from each lease's grant to its
    # end, or to this record if the lease still runs), rounded down.
    var backfilled_core_seconds: UInt64
    # When it left the queue: for `ReservationEnd.Started`, its actual start
    # (the round its lease was granted in).
    var ended_at: FarmTime
    # How it left the queue.
    var end: ReservationEnd

    def __eq__(self, other: Self) -> Bool:
        return (
            self.operation == other.operation
            and self.blocked_at == other.blocked_at
            and self.reserved_at == other.reserved_at
            and self.estimated_start == other.estimated_start
            and self.last_estimate == other.last_estimate
            and self.moves == other.moves
            and self.backfilled_core_seconds == other.backfilled_core_seconds
            and self.ended_at == other.ended_at
            and self.end == other.end
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct LeaseRelease(Copyable, Movable, Equatable):
    """A lease that ended, with what placement expected of it."""

    # The lease.
    var lease: LeaseId
    # Its request.
    var operation: OperationId
    # The worker it held.
    var worker: WorkerId
    # When it was granted.
    var granted_at: FarmTime
    # When it ended.
    var released_at: FarmTime
    # How long placement expected it to run, in nanoseconds: its backfill
    # duration (`Backfill`), the P90 of its key's wall minutes cut to its
    # enforced max wall time, else that bound. Empty when backfill is off, its
    # bound is not known or not trusted, or the lease was recovered rather
    # than placed by this scheduler.
    var estimate: Optional[UInt64]
    # Whether it was placed as backfill: on a worker held for a large request
    # (or held from outside, the scheduler's `reserve_outside`) because it was
    # expected to end before that request could start there.
    var backfilled: Bool

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.operation == other.operation
            and self.worker == other.worker
            and self.granted_at == other.granted_at
            and self.released_at == other.released_at
            and self.estimate == other.estimate
            and self.backfilled == other.backfilled
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ReservationEvent(Copyable, Movable, Equatable):
    """What the scheduler reports to its observer about reservations, in the
    order it happened."""

    var _ended: Optional[ReservationRecord]
    var _released: Optional[LeaseRelease]

    def __init__(
        out self,
        var _ended: Optional[ReservationRecord],
        var _released: Optional[LeaseRelease],
    ):
        self._ended = _ended^
        self._released = _released^

    @staticmethod
    def Ended(var record: ReservationRecord) -> Self:
        """A large request left the queue: one per request and time it was
        blocked."""
        return Self(Optional[ReservationRecord](record^), Optional[LeaseRelease]())

    @staticmethod
    def Released(var release: LeaseRelease) -> Self:
        """A lease ended, whatever its request."""
        return Self(Optional[ReservationRecord](), Optional[LeaseRelease](release^))

    def is_ended(self) -> Bool:
        """Whether this is `Ended`."""
        return Bool(self._ended)

    def is_released(self) -> Bool:
        """Whether this is `Released`."""
        return Bool(self._released)

    def record(self) -> Optional[ReservationRecord]:
        """The record of `Ended`; empty for `Released`."""
        return self._ended.copy()

    def release(self) -> Optional[LeaseRelease]:
        """The release of `Released`; empty for `Ended`."""
        return self._released.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._ended == other._ended and self._released == other._released

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
