# =============================================================================
# gate.mojo: the start time of every worker held in a placement round, carried
# from the pick that held it into `fit`, where later work is placed on it only
# as backfill (`backfill`). The part that reads no scheduler.
#
# The port of the types and `impl`s of crates/js-sched/src/scheduler/gate.rs
# that do not name `Scheduler`: `Gate`, `Holds` (`round`, `hold`, `only`,
# `judged`, `memory_judged`, `blocked`, `end_round`, `forget`, `holder`) and
# `tail_of`. The `impl Scheduler` (`with_backfill`, `reserve_outside`,
# `release_outside`, `place_only_on`, `set_cpu_judged`, `set_memory_judged`,
# `backfill_ask`, `overdue_margin_ms`, `wall_ceiling_ms`) is in `gate_ops.mojo`,
# which reads `core.mojo`, which reads this module. The tests of gate.rs
# (`#[cfg(test)] mod tests`) are ported with the scheduler, in a later step.
#
# Differences from the Rust code:
# - The BTreeSets are sorted lists (`ordered`); `only`, `judged` and
#   `memory_judged` answer a copy, or an empty `Optional`.
# - The pair `(WorkerId, Option<u64>)` is `Hold` (`reservation_log.mojo`).
# - `Gate.round` answers a `RoundStart` for Rust's pair; `Holds.holder` finds the
#   first operation by id.
# - `tail_of` reads a `List[DrainCost]`.
# - The fields and methods Rust keeps `pub(super)` are public.
# =============================================================================

from js_sched.backfill import Backfill, kept
from js_sched.ordered import OrderedMap
from js_sched.scheduler.reservation_log import Hold, Log
from js_types.sched import FarmTime, OperationId, WorkerId
from js_whole.cost import DrainCost


struct Holds(Copyable, Movable):
    """The holds of one placement round."""

    # The start time of each held worker, as farm milliseconds; what `fit`
    # reads.
    var starts: OrderedMap[WorkerId, Optional[UInt64]]
    # The worker each operation holds and its start time, kept for the next
    # round.
    var by_operation: OrderedMap[OperationId, Hold]

    def __init__(out self):
        """No holds."""
        self.starts = OrderedMap[WorkerId, Optional[UInt64]]()
        self.by_operation = OrderedMap[OperationId, Hold]()

    def holder(self, worker: WorkerId) -> Optional[OperationId]:
        """The operation that holds `worker` this round, if one of this
        scheduler does (the first by id)."""
        for i in range(len(self.by_operation)):
            if self.by_operation.value_ref(i).worker == worker:
                return Optional[OperationId](self.by_operation.key_at(i))
        return Optional[OperationId]()


struct RoundStart(Copyable, Movable):
    """The start of a round: the workers held outside, and the round's first
    holds."""

    var reserved: List[WorkerId]
    var holds: Holds

    def __init__(out self, var reserved: List[WorkerId], var holds: Holds):
        """A round start."""
        self.reserved = reserved^
        self.holds = holds^


struct Gate(Copyable, Movable):
    """The backfill setting and what it keeps between rounds."""

    # The setting (`with_backfill`).
    var settings: Backfill
    # Workers held for requests this scheduler does not queue, with their start
    # times (`reserve_outside`).
    var outside: OrderedMap[WorkerId, Optional[UInt64]]
    # The worker each operation held last round, with its start time.
    var last: OrderedMap[OperationId, Hold]
    # The workers an operation may be placed on, for an operation held to some
    # (`place_only_on`), each a sorted set.
    var only: OrderedMap[OperationId, List[WorkerId]]
    # The workers whose CPU the caller judges for an operation, each with the
    # booked CPU the pack limit reads there (`set_cpu_judged`).
    var judged: OrderedMap[OperationId, OrderedMap[WorkerId, UInt64]]
    # The workers whose memory the caller judges for an operation
    # (`set_memory_judged`), each a sorted set.
    var memory_judged: OrderedMap[OperationId, List[WorkerId]]
    # The reservation records, while the scheduler keeps them
    # (`recording_reservations`).
    var log: Optional[Log]

    def __init__(out self):
        """A gate with the default backfill setting and nothing kept."""
        self.settings = Backfill.default()
        self.outside = OrderedMap[WorkerId, Optional[UInt64]]()
        self.last = OrderedMap[OperationId, Hold]()
        self.only = OrderedMap[OperationId, List[WorkerId]]()
        self.judged = OrderedMap[OperationId, OrderedMap[WorkerId, UInt64]]()
        self.memory_judged = OrderedMap[OperationId, List[WorkerId]]()
        self.log = Optional[Log]()

    def round(self) -> RoundStart:
        """The start of a round: the workers held outside, as the round's first
        holds."""
        var holds = Holds()
        holds.starts = self.outside.copy()
        return RoundStart(self.outside.keys(), holds^)

    def hold(
        self,
        mut holds: Holds,
        operation: OperationId,
        worker: WorkerId,
        start: Optional[UInt64],
    ):
        """Records that `operation` holds `worker` this round, which the pick
        expects it to start on at `start`. A hold kept on the worker it held
        last round keeps the earlier start (`backfill.kept`): work placed since
        cannot move it later."""
        var at = self.last.index_of(operation)
        var chosen = start
        if at >= 0 and self.last.value_ref(at).worker == worker:
            chosen = kept(self.last.value_ref(at).start, start)
        holds.starts.insert(worker.copy(), chosen)
        holds.by_operation.insert(operation, Hold(worker.copy(), chosen))

    def only_of(self, operation: OperationId) -> Optional[List[WorkerId]]:
        """The workers `operation` may be placed on, when it is held to some."""
        var at = self.only.index_of(operation)
        if at < 0:
            return Optional[List[WorkerId]]()
        return Optional[List[WorkerId]](self.only.value_ref(at).copy())

    def judged_of(
        self, operation: OperationId
    ) -> Optional[OrderedMap[WorkerId, UInt64]]:
        """The workers whose CPU the caller judges for `operation`, with their
        booked CPU."""
        var at = self.judged.index_of(operation)
        if at < 0:
            return Optional[OrderedMap[WorkerId, UInt64]]()
        return Optional[OrderedMap[WorkerId, UInt64]](
            self.judged.value_ref(at).copy()
        )

    def memory_judged_of(self, operation: OperationId) -> Optional[List[WorkerId]]:
        """The workers whose memory the caller judges for `operation`."""
        var at = self.memory_judged.index_of(operation)
        if at < 0:
            return Optional[List[WorkerId]]()
        return Optional[List[WorkerId]](self.memory_judged.value_ref(at).copy())

    def blocked(mut self, operation: OperationId, now: FarmTime):
        """`operation` is blocked as a large request in the round at `now`, for
        its reservation record."""
        if self.log:
            self.log.value().blocked(operation, now)

    def end_round(mut self, var holds: Holds, now: FarmTime):
        """The end of the round at `now`: its holds are the ones the next round
        keeps, and go into the reservation records."""
        if self.log:
            self.log.value().held(now, holds.by_operation)
        self.last = holds.by_operation.copy()

    def forget(mut self, operation: OperationId):
        """Forgets the hold `operation` had last round, so its next hold keeps
        no earlier start, and the workers it was held to (`place_only_on`)."""
        _ = self.last.remove(operation)
        _ = self.only.remove(operation)
        _ = self.judged.remove(operation)
        _ = self.memory_judged.remove(operation)


def tail_of(drain: List[DrainCost], worker: WorkerId) -> Optional[UInt64]:
    """The tail end `drain` gives `worker`: when a request that holds it is
    expected to start."""
    for cost in drain:
        if cost.id == worker.as_str():
            return cost.tail_end
    return Optional[UInt64]()
