# =============================================================================
# reservation_log.mojo: keeping the reservation records (`reservation`):
# which large requests are blocked, the worker each holds and the start
# expected there round by round, and what each lease's placement expected of
# it. The part that reads no scheduler.
#
# The port of the types and `impl`s of crates/js-sched/src/scheduler/
# reservation_log.rs that do not name `Scheduler`: `Placement`, `Log`, `Open`
# and `core_millis`. `Placed::noted` is `noted` in `gate_ops.mojo`, and the
# `impl Scheduler` (`recording_reservations`, `take_reservations`,
# `reservation_ended`, `record_release`) is in `reservation_ops.mojo`: both
# read modules that read this one.
#
# A request is tracked from the first placement round it is blocked as a large
# request (`Log.blocked`, or the first round it holds a worker) until it leaves
# the queue, when its record is emitted (`reservation_ended`). Each round's
# holds give its first and last expected start and count its moves. All of it
# is kept only while the scheduler records (`recording_reservations`), and
# nothing the scheduler decides reads it.
#
# Differences from the Rust code:
# - `Log.blocked` returns nothing (Rust returns `&mut Open`); `Log.open_at`
#   answers the index of an open request and `Log.open` is an `OrderedMap`
#   whose values the caller changes with `value_mut`.
# - The pair `(WorkerId, Option<u64>)` of a hold is the struct `Hold`.
# - `Placement` fields are public: Mojo has no crate privacy.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_sched.reservation import ReservationEvent
from js_types.sched import FarmTime, OperationId, WorkerId


@fieldwise_init
struct Placement(ImplicitlyCopyable, Copyable, Movable):
    """What a lease's placement expected of it, kept with the lease until it
    ends."""

    # How long it was expected to run, in milliseconds (`Backfill`).
    var estimate: Optional[UInt64]
    # Whether it went on a held worker, as backfill.
    var backfilled: Bool
    # The request of this scheduler that held that worker (empty for a worker
    # held from outside, or for a lease not backfilled).
    var holder: Optional[OperationId]

    @staticmethod
    def default() -> Self:
        """No estimate, not backfilled, no holder."""
        return Self(
            estimate=Optional[UInt64](),
            backfilled=False,
            holder=Optional[OperationId](),
        )


@fieldwise_init
struct Hold(Copyable, Movable):
    """The worker an operation holds and the start expected there, in farm
    milliseconds (empty: not known)."""

    var worker: WorkerId
    var start: Optional[UInt64]


struct Open(Copyable, Movable):
    """A large request still queued: its record so far."""

    var blocked_at: FarmTime
    var reserved_at: Optional[FarmTime]
    var estimated_start: Optional[FarmTime]
    var last_estimate: Optional[FarmTime]
    # The worker it held last, in any round.
    var worker: Optional[WorkerId]
    var moves: UInt32
    # Backfill on its worker, in thousandths of a core times milliseconds, from
    # the leases already ended.
    var backfilled: UInt64

    def __init__(out self, blocked_at: FarmTime):
        """A request blocked for the first time at `blocked_at`."""
        self.blocked_at = blocked_at
        self.reserved_at = Optional[FarmTime]()
        self.estimated_start = Optional[FarmTime]()
        self.last_estimate = Optional[FarmTime]()
        self.worker = Optional[WorkerId]()
        self.moves = 0
        self.backfilled = 0


struct Log(Copyable, Movable):
    """The records not yet taken, and the large requests still queued."""

    # Every large request still queued, by request.
    var open: OrderedMap[OperationId, Open]
    # What happened since the caller last took it, oldest first.
    var events: List[ReservationEvent]

    def __init__(out self):
        """An empty log."""
        self.open = OrderedMap[OperationId, Open]()
        self.events = List[ReservationEvent]()

    def blocked(mut self, operation: OperationId, now: FarmTime):
        """`operation` is blocked as a large request in the round at `now`:
        tracked from now, if it is not yet."""
        if self.open.index_of(operation) < 0:
            self.open.insert(operation, Open(now))

    def held(mut self, now: FarmTime, holds: OrderedMap[OperationId, Hold]):
        """The holds of the round at `now`, each request's worker and expected
        start (farm milliseconds): the first one a request has is its
        reservation, one on another worker than its last is a move, and each is
        its last estimate."""
        for i in range(len(holds)):
            var operation = holds.key_at(i)
            self.blocked(operation, now)
            var at = self.open.index_of(operation)
            ref hold = holds.value_ref(i)
            var start = Optional[FarmTime]()
            if hold.start:
                start = Optional[FarmTime](FarmTime.from_millis(hold.start.value()))
            ref entry = self.open.value_mut(at)
            if not entry.worker:
                entry.reserved_at = Optional[FarmTime](now)
                entry.estimated_start = start.copy()
            elif entry.worker.value() != hold.worker:
                entry.moves += 1
            entry.worker = Optional[WorkerId](hold.worker.copy())
            entry.last_estimate = start^


def core_millis(cpu_millis: UInt64, start: FarmTime, end: FarmTime) -> UInt64:
    """Thousandths of a core times milliseconds that `cpu_millis` booked from
    `start` to `end` come to (saturating)."""
    var from_ms = start.as_millis()
    var to_ms = end.as_millis()
    var ms = to_ms - from_ms if to_ms > from_ms else UInt64(0)
    if cpu_millis != 0 and ms > UInt64.MAX // cpu_millis:
        return UInt64.MAX
    return cpu_millis * ms
