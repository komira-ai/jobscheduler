# =============================================================================
# state.mojo: where an operation is (`OpState`).
#
# The port of crates/js-sched/src/scheduler/state.rs. The Rust enum is a
# struct with a tag; each variant is a static method of its name, and its
# fields are kept only for the variants that carry them. Rust's
# `holding() -> Option<(LeaseId, &WorkerId)>` returns an `Optional[Holding]`
# (a copy of the worker id), and is public here: Mojo has no crate privacy,
# and the scheduler of a later step calls it.
# =============================================================================

from js_types.sched import Failure, LeaseId, ResultRef, WorkerId

# The tags of `OpState`, in the Rust declaration order.
comptime _QUEUED: UInt8 = 0
comptime _LEASED: UInt8 = 1
comptime _RUNNING: UInt8 = 2
comptime _COMPLETED: UInt8 = 3
comptime _FAILED: UInt8 = 4
comptime _REFUSED: UInt8 = 5


@fieldwise_init
struct Holding(Copyable, Movable, Equatable):
    """The lease a leased or running operation holds, and the worker it is
    held on."""

    # The lease.
    var lease: LeaseId
    # Where it runs.
    var worker: WorkerId

    def __eq__(self, other: Self) -> Bool:
        return self.lease == other.lease and self.worker == other.worker

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct OpState(Copyable, Movable, Equatable):
    """Where an operation is.

    `Queued -> Leased -> Running -> Completed | Failed`. A lease that expires
    sends its operation back to `Queued`, to be granted again under a new
    lease, and so does a memory kill that runs it again (see `MemoryRun`).
    `Refused` is work no live worker could run for the unservable wait, whose
    refusal was committed."""

    var _tag: UInt8
    # The lease: every variant but `Queued` and `Refused`.
    var _lease: LeaseId
    # Where it runs: `Leased` and `Running`.
    var _worker: Optional[WorkerId]
    # Whether the grant is committed (and its `Start` emitted): `Leased`.
    var _committed: Bool
    # Where the result is stored: `Completed`.
    var _result: Optional[ResultRef]
    # Why it failed: `Failed`.
    var _failure: Optional[Failure]
    # Why no worker could run it: `Refused`.
    var _reason: String

    def __init__(
        out self,
        *,
        _tag: UInt8,
        _lease: LeaseId = LeaseId.new(0, 0),
        var _worker: Optional[WorkerId] = None,
        _committed: Bool = False,
        var _result: Optional[ResultRef] = None,
        var _failure: Optional[Failure] = None,
        var _reason: String = "",
    ):
        self._tag = _tag
        self._lease = _lease
        self._worker = _worker^
        self._committed = _committed
        self._result = _result^
        self._failure = _failure^
        self._reason = _reason^

    @staticmethod
    def Queued() -> Self:
        """Waiting for room."""
        return Self(_tag=_QUEUED)

    @staticmethod
    def Leased(lease: LeaseId, var worker: WorkerId, *, committed: Bool) -> Self:
        """Granted to `worker` under `lease`. Until `committed`, the grant is
        only proposed and no `Start` has been sent."""
        return Self(
            _tag=_LEASED,
            _lease=lease,
            _worker=Optional[WorkerId](worker^),
            _committed=committed,
        )

    @staticmethod
    def Running(lease: LeaseId, var worker: WorkerId) -> Self:
        """The worker holding `lease` has started it."""
        return Self(_tag=_RUNNING, _lease=lease, _worker=Optional[WorkerId](worker^))

    @staticmethod
    def Completed(lease: LeaseId, var action_result: ResultRef) -> Self:
        """Finished: the result of `lease` was committed; `action_result` is
        where it is stored."""
        return Self(
            _tag=_COMPLETED,
            _lease=lease,
            _result=Optional[ResultRef](action_result^),
        )

    @staticmethod
    def Failed(lease: LeaseId, failure: Failure) -> Self:
        """Failed: the failure of `lease` was committed."""
        return Self(_tag=_FAILED, _lease=lease, _failure=Optional[Failure](failure))

    @staticmethod
    def Refused(var reason: String) -> Self:
        """Refused without running: no live worker could run it for the
        unservable wait, and the refusal was committed. `reason` says why."""
        return Self(_tag=_REFUSED, _reason=reason^)

    def holding(self) -> Optional[Holding]:
        """The lease the operation holds and its worker: while it is leased
        (proposed or committed) or running."""
        if self._tag != _LEASED and self._tag != _RUNNING:
            return Optional[Holding]()
        return Optional[Holding](Holding(lease=self._lease, worker=self._worker.value().copy()))

    def held_on(self, worker: WorkerId) -> Bool:
        """Whether the operation holds a lease on `worker` (`holding` names it),
        without making a copy of the holding."""
        return (
            self._tag == _LEASED or self._tag == _RUNNING
        ) and self._worker.value() == worker

    def is_done(self) -> Bool:
        """Whether the operation is finished."""
        return self._tag == _COMPLETED or self._tag == _FAILED or self._tag == _REFUSED

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _QUEUED:
            return True
        if self._tag == _REFUSED:
            return self._reason == other._reason
        if self._lease != other._lease:
            return False
        if self._tag == _LEASED:
            return (
                self._worker.value() == other._worker.value()
                and self._committed == other._committed
            )
        if self._tag == _RUNNING:
            return self._worker.value() == other._worker.value()
        if self._tag == _COMPLETED:
            return self._result.value() == other._result.value()
        return self._failure.value() == other._failure.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
