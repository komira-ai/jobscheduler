# =============================================================================
# whole_restore.mojo: putting back the whole-node state of an operation that a
# caller keeps outside the scheduler, and the hard bars a caller sets.
#
# The port of crates/js-sched/src/scheduler/whole/restore.rs: `RestoredWhole`,
# `RestoredMark`, `WholeError`, `restore_whole`, `bar_whole`, `whole_barred`,
# `whole_operation` and `markable`.
#
# Both `restore_whole` and `bar_whole` are methods of the scheduler, not `Event`s:
# see the module docs of `whole`.
#
# Differences from the Rust code:
# - `WholeError` is a struct with a tag and the fields of its variants, writing the
#   Rust `thiserror` text, and the error type of `raises WholeError` functions.
# - `bars` is an `OrderedMap[WorkerId, Bar]`; free functions take the `Scheduler`
#   first; `whole_operation` answers the operation id it checked and `markable`
#   takes the operation's id.
# =============================================================================

from js_sched.ordered import OrderedMap
from js_sched.scheduler.core import Scheduler
from js_sched.state import OpState
from js_sched.whole.bar import Bar
from js_sched.whole.drain import WholeMark
from js_types.sched import FarmTime, LeaseKind, OperationId, WorkerId

comptime _OFF: UInt8 = 0
comptime _UNKNOWN_OPERATION: UInt8 = 1
comptime _NOT_WHOLE_MACHINE: UInt8 = 2
comptime _NOT_QUEUED: UInt8 = 3
comptime _UNKNOWN_WORKER: UInt8 = 4
comptime _MARKED: UInt8 = 5
comptime _BARRED: UInt8 = 6


struct RestoredMark(Copyable, Movable, Equatable):
    """The mark of a `RestoredWhole`: the fields of `WholeMark`."""

    # The held worker.
    var worker: WorkerId
    # When the mark was made.
    var made: FarmTime
    # When the worker is expected to be drained at the latest
    # (`WholeMark.deadline`).
    var deadline: FarmTime
    # The end of the worker's tail when the mark was made (empty: not known).
    var tail_end: Optional[FarmTime]

    def __init__(
        out self,
        var worker: WorkerId,
        made: FarmTime,
        deadline: FarmTime,
        tail_end: Optional[FarmTime],
    ):
        """A mark with every field given."""
        self.worker = worker^
        self.made = made
        self.deadline = deadline
        self.tail_end = tail_end

    def __eq__(self, other: Self) -> Bool:
        return (
            self.worker == other.worker
            and self.made == other.made
            and self.deadline == other.deadline
            and self.tail_end == other.tail_end
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct RestoredWhole(Copyable, Movable, Equatable):
    """The whole-node state of one operation as a caller kept it outside the
    scheduler (its ledger, a store), for `restore_whole`."""

    # The operation: a whole-machine request the scheduler holds (recovered or
    # submitted).
    var operation: OperationId
    # When it entered the queue: `queue_snapshot` ages it from then.
    var queued_at: FarmTime
    # The workers barred to it, and how (`whole_barred`).
    var bars: OrderedMap[WorkerId, Bar]
    # The mark it has, if it is queued and holds a worker.
    var mark: Optional[RestoredMark]

    def __init__(
        out self,
        operation: OperationId,
        queued_at: FarmTime,
        var bars: OrderedMap[WorkerId, Bar],
        var mark: Optional[RestoredMark],
    ):
        """A restored state with every field given."""
        self.operation = operation
        self.queued_at = queued_at
        self.bars = bars^
        self.mark = mark^

    def __eq__(self, other: Self) -> Bool:
        if (
            self.operation != other.operation
            or self.queued_at != other.queued_at
            or self.mark != other.mark
            or len(self.bars) != len(other.bars)
        ):
            return False
        for i in range(len(self.bars)):
            if self.bars.key_at(i) != other.bars.key_at(i):
                return False
            if self.bars.value_ref(i) != other.bars.value_ref(i):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct WholeError(Copyable, Movable, Equatable, Writable):
    """Why `restore_whole` or `bar_whole` changed nothing."""

    var _tag: UInt8
    # The operation every variant but `Off` names.
    var operation: OperationId
    # The worker of `UnknownWorker`, `Marked` and `Barred`.
    var worker: Optional[WorkerId]
    # The operation whose mark is on the worker: `Marked`.
    var by: Optional[OperationId]

    def __init__(out self, *, _tag: UInt8, operation: OperationId = OperationId(value=0)):
        self._tag = _tag
        self.operation = operation
        self.worker = Optional[WorkerId]()
        self.by = Optional[OperationId]()

    @staticmethod
    def Off() -> Self:
        """The scheduler has no whole-node settings (`with_whole_node`), so it
        keeps no whole-node state."""
        return Self(_tag=_OFF)

    @staticmethod
    def UnknownOperation(operation: OperationId) -> Self:
        """The scheduler holds no such operation."""
        return Self(_tag=_UNKNOWN_OPERATION, operation=operation)

    @staticmethod
    def NotWholeMachine(operation: OperationId) -> Self:
        """The operation is not a whole-machine request."""
        return Self(_tag=_NOT_WHOLE_MACHINE, operation=operation)

    @staticmethod
    def NotQueued(operation: OperationId) -> Self:
        """A mark was given for an operation that is not queued."""
        return Self(_tag=_NOT_QUEUED, operation=operation)

    @staticmethod
    def UnknownWorker(operation: OperationId, var worker: WorkerId) -> Self:
        """A mark was given on a worker that has not registered."""
        var out = Self(_tag=_UNKNOWN_WORKER, operation=operation)
        out.worker = Optional[WorkerId](worker^)
        return out^

    @staticmethod
    def Marked(operation: OperationId, var worker: WorkerId, by: OperationId) -> Self:
        """A mark was given on a worker another operation marks."""
        var out = Self(_tag=_MARKED, operation=operation)
        out.worker = Optional[WorkerId](worker^)
        out.by = Optional[OperationId](by)
        return out^

    @staticmethod
    def Barred(operation: OperationId, var worker: WorkerId) -> Self:
        """A mark was given on a worker the operation is barred from."""
        var out = Self(_tag=_BARRED, operation=operation)
        out.worker = Optional[WorkerId](worker^)
        return out^

    def is_off(self) -> Bool:
        """Whether this is `Off`."""
        return self._tag == _OFF

    def is_unknown_operation(self) -> Bool:
        """Whether this is `UnknownOperation`."""
        return self._tag == _UNKNOWN_OPERATION

    def is_not_whole_machine(self) -> Bool:
        """Whether this is `NotWholeMachine`."""
        return self._tag == _NOT_WHOLE_MACHINE

    def is_not_queued(self) -> Bool:
        """Whether this is `NotQueued`."""
        return self._tag == _NOT_QUEUED

    def is_unknown_worker(self) -> Bool:
        """Whether this is `UnknownWorker`."""
        return self._tag == _UNKNOWN_WORKER

    def is_marked(self) -> Bool:
        """Whether this is `Marked`."""
        return self._tag == _MARKED

    def is_barred(self) -> Bool:
        """Whether this is `Barred`."""
        return self._tag == _BARRED

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self.operation == other.operation
            and self.worker == other.worker
            and self.by == other.by
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust error text."""
        if self._tag == _OFF:
            writer.write("whole-node settings are off")
        elif self._tag == _UNKNOWN_OPERATION:
            writer.write(self.operation, " is not an operation this scheduler holds")
        elif self._tag == _NOT_WHOLE_MACHINE:
            writer.write(self.operation, " is not a whole-machine request")
        elif self._tag == _NOT_QUEUED:
            writer.write(self.operation, " is not queued, so it holds no mark")
        elif self._tag == _UNKNOWN_WORKER:
            writer.write(
                self.operation,
                " cannot mark ",
                self.worker.value(),
                ": the worker is not registered",
            )
        elif self._tag == _MARKED:
            writer.write(
                self.operation,
                " cannot mark ",
                self.worker.value(),
                ": ",
                self.by.value(),
                " marks it",
            )
        else:
            writer.write(
                self.operation,
                " cannot mark ",
                self.worker.value(),
                ": the worker is barred to it",
            )


def restore_whole(mut s: Scheduler, var state: RestoredWhole) raises WholeError:
    """Puts back the whole-node state `state` names for an operation this
    scheduler holds (one taken up with `recover` or `take_in`, or submitted): its
    queue time, its bars and its mark, each replacing what the scheduler has for
    it. A restart then neither resets the operation's age nor lifts a back-off or a
    bar, and a standing mark keeps its deadline and its tail end. The next
    placement round reads them as it reads its own.

    Refused, changing nothing, without whole-node settings (`WholeError.Off`), for
    an operation it does not hold or that is not a whole-machine request, and for a
    mark of an operation that is not queued, on a worker that has not registered, on
    one another operation marks, or on one the operation is barred from."""
    var operation = state.operation
    whole_operation(s, operation)
    if state.mark:
        markable(s, operation, state.mark.value(), state.bars)
    s.ops.value_mut(s.ops.index_of(operation)).queued_at = state.queued_at
    s.drain.restore(operation, state.bars.copy())
    # The start a hold kept from the mark it replaces is not the restored mark's.
    s.backfill.forget(operation)
    _ = s.drain.marks.remove(operation)
    if state.mark:
        var mark = state.mark.value().copy()
        s.drain.marks.insert(
            operation,
            WholeMark(
                worker=mark.worker.copy(),
                made=mark.made,
                deadline=mark.deadline,
                tail_end=mark.tail_end,
            ),
        )


def bar_whole(
    mut s: Scheduler, operation: OperationId, var worker: WorkerId, bar: Bar
) raises WholeError:
    """Bars `worker` to whole-machine `operation` with `bar` (the worker keeps the
    stronger bar it has). Refused, changing nothing, as `restore_whole` is."""
    whole_operation(s, operation)
    var now = s.now
    var marked = s.drain.marks.get(operation)
    if bar.holds_at(now) and marked and marked.value().worker == worker:
        _ = s.drain.marks.remove(operation)
    s.drain.bar(operation, worker^, bar, now)


def whole_barred(s: Scheduler, operation: OperationId, now: FarmTime) -> OrderedMap[WorkerId, Bar]:
    """The workers barred to `operation` at `now`, each with its bar: those set
    with `bar_whole` or put back, and those a give-up of a hold set, until their
    bar ends."""
    return s.drain.bars_at(operation, now)


def whole_operation(s: Scheduler, operation: OperationId) raises WholeError:
    """Checks that whole-node settings are on and that `operation` is a
    whole-machine request this scheduler holds; raises the `WholeError` it is not
    (`Off`, `UnknownOperation`, `NotWholeMachine`)."""
    if not s.whole_node:
        raise WholeError.Off()
    var at = s.ops.index_of(operation)
    if at < 0:
        raise WholeError.UnknownOperation(operation)
    if s.ops.value_ref(at).request.kind != LeaseKind.WholeMachine:
        raise WholeError.NotWholeMachine(operation)


def markable(
    s: Scheduler,
    operation: OperationId,
    mark: RestoredMark,
    bars: OrderedMap[WorkerId, Bar],
) raises WholeError:
    """Checks that `operation`, barred as `bars` says, may hold `mark`: it is
    queued, the worker is registered, no other operation marks it and it is not
    barred; raises the `WholeError` it is not."""
    var at = s.ops.index_of(operation)
    if at < 0 or not (s.ops.value_ref(at).state == OpState.Queued()):
        raise WholeError.NotQueued(operation)
    if not s.workers.contains(mark.worker):
        raise WholeError.UnknownWorker(operation, mark.worker.copy())
    for i in range(len(s.drain.marks)):
        var by = s.drain.marks.key_at(i)
        if by != operation and s.drain.marks.value_ref(i).worker == mark.worker:
            raise WholeError.Marked(operation, mark.worker.copy(), by)
    var bar = bars.get(mark.worker)
    if bar and bar.value().holds_at(s.now):
        raise WholeError.Barred(operation, mark.worker.copy())
