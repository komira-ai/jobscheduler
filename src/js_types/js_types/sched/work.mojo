# =============================================================================
# work.mojo: the vocabulary of scheduled work: operations, workers, waiters,
# the work key, the request vector, fence policies, outcomes, and the records
# the scheduler commits to the control log.
#
# The port of `js_types::sched::work` (crates/js-types/src/sched/work.rs).
# These are shared because the front (which answers waiters), the server
# (which carries out scheduler effects) and the daemon (which runs leases) all
# speak them.
#
# What the port does differently from Rust:
#
#   - `LeaseCost` is declared here, not in `sched/usage`. The Rust `LeaseGrant`
#     holds a `LeaseCost` and `usage` holds a `WorkKey`, and the two modules
#     cannot import each other, so the lower item of the pair moved down.
#     `usage` imports it from here and offers it under its own name.
#   - `ResultRef.new` takes its identity as a `List[UInt8]` of any length:
#     it keeps the first 32 bytes and pads a shorter list with zero bytes.
#     The ref holds them in a `SIMD[DType.uint8, 32]`, Rust's `[u8; 32]`.
#   - `ControlRecord` carries the payload of its variant in an `Optional`
#     field per variant (`lease`, `result`, `refusal`), empty in the others.
#     Its `write_to` writes the variant's name only.
#   - The Rust `Ord` of the data enum `Outcome` is not ported; the ids,
#     `WorkKey`, `Resources`, `ResultRef`, `FencePolicy`, `LostWhy` and
#     `Failure` are ordered as Rust orders them (field by field, in
#     declaration order; `None` before `Some`; a data enum by variant, then
#     its fields). Of the Rust `Hash` derives only `Failure`'s is ported.
#   - `OperationId` and `WaiterId` hold their number in the public field
#     `value`.
# =============================================================================


from ._work_base import (
    Failure,
    FarmFault,
    FarmRun,
    FencePolicy,
    LostWhy,
    OperationId,
    RESULT_REF_ID_LEN,
    Resources,
    ResultRef,
    WaiterId,
    WorkKey,
    WorkerId,
)
from ._work_base import _same_text
from .lease import LeaseId, LeaseKind


# The tags of `Outcome`, in declaration order.
comptime _O_COMPLETED: UInt8 = 0
comptime _O_FAILED: UInt8 = 1


struct Outcome(Copyable, Movable, Equatable, Writable):
    """How an attempt ended, as its worker reports it. It writes as Rust's
    `{:?}` does. `action_result` is meaningful only for `Completed` and `value`
    only for `Failed`."""

    var _tag: UInt8
    var action_result: ResultRef
    var value: Failure

    def __init__(out self, *, tag: UInt8, var action_result: ResultRef, value: Failure):
        self._tag = tag
        self.action_result = action_result^
        self.value = value

    @staticmethod
    def Completed(var action_result: ResultRef) -> Self:
        """The action ran to completion (a failing test is still a
        completion); its result is stored under `action_result`."""
        return Self(tag=_O_COMPLETED, action_result=action_result^, value=Failure.Timeout())

    @staticmethod
    def Failed(failure: Failure) -> Self:
        """The attempt failed."""
        return Self(
            tag=_O_FAILED,
            action_result=ResultRef.new(List[UInt8](), UInt64(0)),
            value=failure,
        )

    def is_completed(self) -> Bool:
        """Whether this is `Completed`."""
        return self._tag == _O_COMPLETED

    def is_failed(self) -> Bool:
        """Whether this is `Failed`."""
        return self._tag == _O_FAILED

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _O_COMPLETED:
            return self.action_result == other.action_result
        return self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == _O_COMPLETED:
            writer.write("Completed { action_result: ", self.action_result, " }")
        else:
            writer.write("Failed(", self.value, ")")


# The tags of `MemoryKill`, in declaration order.
comptime _MK_OWN_LIMIT: UInt8 = 0
comptime _MK_NODE_PRESSURE: UInt8 = 1


struct MemoryKill(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """How a run was killed for memory. It writes as Rust's `{:?}` does.
    `cap` is meaningful only for `OwnLimit`."""

    var _tag: UInt8
    var cap: UInt64

    def __init__(out self, *, tag: UInt8, cap: UInt64):
        self._tag = tag
        self.cap = cap

    @staticmethod
    def OwnLimit(cap: UInt64) -> Self:
        """The action passed its own memory limit. `cap` is the memory of the
        largest node that could run it when the kill was committed, in
        bytes."""
        return Self(tag=_MK_OWN_LIMIT, cap=cap)

    @staticmethod
    def NodePressure() -> Self:
        """The node killed it under memory pressure, below its own limit."""
        return Self(tag=_MK_NODE_PRESSURE, cap=UInt64(0))

    def is_own_limit(self) -> Bool:
        """Whether this is `OwnLimit`."""
        return self._tag == _MK_OWN_LIMIT

    def is_node_pressure(self) -> Bool:
        """Whether this is `NodePressure`."""
        return self._tag == _MK_NODE_PRESSURE

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _MK_OWN_LIMIT:
            return self.cap == other.cap
        return True

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == _MK_OWN_LIMIT:
            writer.write("OwnLimit { cap: ", self.cap, " }")
        else:
            writer.write("NodePressure")


@fieldwise_init
struct MemoryRun(Copyable, Movable, Equatable):
    """One run of an operation that was killed for memory."""

    # The node it ran on.
    var worker: WorkerId
    # Its memory booking, in bytes.
    var booked: UInt64
    # How it was killed.
    var kill: MemoryKill

    def __eq__(self, other: Self) -> Bool:
        return (
            self.worker == other.worker
            and self.booked == other.booked
            and self.kill == other.kill
        )


@fieldwise_init
struct LeaseCost(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """What admission charged one lease when it placed it: fixed then, kept
    until the lease's result, and written into the grant record so that a
    scheduler rebuilt from the log or the state store holds the same figure and
    never asks the estimator again.

    The three memory-like figures are kept apart on purpose: the predicted peak
    is what admission sums, the limit is the memory the lease first runs under
    (the rung of the memory ladder), and neither is the other."""

    # Predicted cores, in millicores (`p`).
    var cpu_millis: UInt64
    # Predicted memory peak, in bytes (`m`); 0 when nothing predicted it.
    var memory_bytes: UInt64
    # The memory limit the lease runs under, in bytes: the rung it was granted
    # at.
    var limit_bytes: UInt64
    # The key had no usable estimate: the cold costs were charged, and the
    # lease counted against the worker's cold cap.
    var cold: Bool
    # The lease is a rerun up the memory ladder, charged at its rung (at least
    # the limit) rather than at the learned peak. Apart from `cold`, which
    # marks an unlearned key and drives the cold cap.
    var retry: Bool
    # The hash of the action key the lease runs: the identity the scoring
    # counts same-key leases by. 0 when unknown (a cost built by hand).
    var key_hash: UInt64

    @staticmethod
    def default() -> Self:
        """The all-zero cost: nothing predicted, not cold, not a retry, key
        unknown."""
        return Self(
            cpu_millis=UInt64(0),
            memory_bytes=UInt64(0),
            limit_bytes=UInt64(0),
            cold=False,
            retry=False,
            key_hash=UInt64(0),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.limit_bytes == other.limit_bytes
            and self.cold == other.cold
            and self.retry == other.retry
            and self.key_hash == other.key_hash
        )


@fieldwise_init
struct LeaseGrant(Copyable, Movable, Equatable):
    """A lease grant: `operation` runs on `worker` under `lease`."""

    # The lease.
    var lease: LeaseId
    # The operation it runs.
    var operation: OperationId
    # Where.
    var worker: WorkerId
    # What admission charged the lease, fixed at the grant and held until its
    # result. Not part of the trace text. A lease row built from the grant
    # keeps it, and a scheduler recovered from the rows charges the lease the
    # same.
    var cost: LeaseCost

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.operation == other.operation
            and self.worker == other.worker
            and self.cost == other.cost
        )


@fieldwise_init
struct ResultRecord(Copyable, Movable, Equatable):
    """A result the scheduler accepted from the holder of `lease`."""

    # The lease the result came from.
    var lease: LeaseId
    # The operation it answers.
    var operation: OperationId
    # What happened.
    var outcome: Outcome

    def __eq__(self, other: Self) -> Bool:
        return (
            self.lease == other.lease
            and self.operation == other.operation
            and self.outcome == other.outcome
        )


@fieldwise_init
struct RefusalRecord(Copyable, Movable, Equatable):
    """The scheduler gives up on a queued operation without running it: no
    live worker could run it for the whole of the wait bound."""

    # The operation.
    var operation: OperationId
    # Why no worker could run it, for its callers.
    var reason: String

    def __eq__(self, other: Self) -> Bool:
        return self.operation == other.operation and self.reason == other.reason


# The tags of `ControlRecord`, in declaration order.
comptime _C_LEASE: UInt8 = 0
comptime _C_RESULT: UInt8 = 1
comptime _C_REFUSAL: UInt8 = 2


struct ControlRecord(Copyable, Movable, Equatable, Writable):
    """An entry of the control log that the scheduler asks to commit. Of the
    fields `lease`, `result` and `refusal` only the one of the variant is set.
    It writes its variant's name."""

    var _tag: UInt8
    var lease: Optional[LeaseGrant]
    var result: Optional[ResultRecord]
    var refusal: Optional[RefusalRecord]

    def __init__(
        out self,
        *,
        tag: UInt8,
        var lease: Optional[LeaseGrant],
        var result: Optional[ResultRecord],
        var refusal: Optional[RefusalRecord],
    ):
        self._tag = tag
        self.lease = lease^
        self.result = result^
        self.refusal = refusal^

    @staticmethod
    def Lease(var grant: LeaseGrant) -> Self:
        """A lease grant. Its `Start` is sent only once this is committed."""
        return Self(
            tag=_C_LEASE,
            lease=Optional[LeaseGrant](grant^),
            result=Optional[ResultRecord](),
            refusal=Optional[RefusalRecord](),
        )

    @staticmethod
    def Result(var record: ResultRecord) -> Self:
        """An accepted result. Its waiters are answered only once this is
        committed."""
        return Self(
            tag=_C_RESULT,
            lease=Optional[LeaseGrant](),
            result=Optional[ResultRecord](record^),
            refusal=Optional[RefusalRecord](),
        )

    @staticmethod
    def Refusal(var record: RefusalRecord) -> Self:
        """A refusal. Its waiters are answered only once this is committed."""
        return Self(
            tag=_C_REFUSAL,
            lease=Optional[LeaseGrant](),
            result=Optional[ResultRecord](),
            refusal=Optional[RefusalRecord](record^),
        )

    def is_lease(self) -> Bool:
        """Whether this is `Lease`."""
        return self._tag == _C_LEASE

    def is_result(self) -> Bool:
        """Whether this is `Result`."""
        return self._tag == _C_RESULT

    def is_refusal(self) -> Bool:
        """Whether this is `Refusal`."""
        return self._tag == _C_REFUSAL

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _C_LEASE:
            return self.lease.value() == other.lease.value()
        if self._tag == _C_RESULT:
            return self.result.value() == other.result.value()
        return self.refusal.value() == other.refusal.value()

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == _C_LEASE:
            writer.write("Lease")
        elif self._tag == _C_RESULT:
            writer.write("Result")
        else:
            writer.write("Refusal")


@fieldwise_init
struct StartLease(Copyable, Movable, Equatable):
    """Tells `worker` to run `operation` under a committed `lease`."""

    # The worker that runs it.
    var worker: WorkerId
    # The committed lease.
    var lease: LeaseId
    # The operation; the worker names it in its reports.
    var operation: OperationId
    # The work to run.
    var key: WorkKey
    # What the lease takes: a share of the worker, or all of it.
    var kind: LeaseKind
    # What the scheduler booked for it on `worker`: the request for an action
    # lease, the worker's whole capacity for a whole-machine one.
    var resources: Resources
    # What the worker does if it loses touch.
    var fence: FencePolicy
    # The iOS device booked for the lease, by id (the UDID), if the action
    # asked for one (`ios.device=1`).
    var device: Optional[String]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.worker == other.worker
            and self.lease == other.lease
            and self.operation == other.operation
            and self.key == other.key
            and self.kind == other.kind
            and self.resources == other.resources
            and self.fence == other.fence
            and _same_text(self.device, other.device)
        )


def _same_waiters(a: List[WaiterId], b: List[WaiterId]) -> Bool:
    """Whether two lists hold the same waiters in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _same_memory_runs(a: List[MemoryRun], b: List[MemoryRun]) -> Bool:
    """Whether two lists hold the same memory runs in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _same_farm_runs(a: List[FarmRun], b: List[FarmRun]) -> Bool:
    """Whether two lists hold the same farm runs in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


@fieldwise_init
struct Answer(Copyable, Movable, Equatable):
    """Answers every waiter of a finished operation with its committed
    result."""

    # The operation.
    var operation: OperationId
    # The lease whose result was accepted.
    var lease: LeaseId
    # Every waiter attached to the operation, in attach order.
    var waiters: List[WaiterId]
    # The result.
    var outcome: Outcome
    # The operation's runs that were killed for memory, oldest first: what
    # callers of an operation finished by a memory kill are told about.
    var memory_runs: List[MemoryRun]
    # The operation's runs that ended as the farm's fault, oldest first: what
    # callers of an operation whose farm reruns are used up are told about.
    var farm_runs: List[FarmRun]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.operation == other.operation
            and self.lease == other.lease
            and _same_waiters(self.waiters, other.waiters)
            and self.outcome == other.outcome
            and _same_memory_runs(self.memory_runs, other.memory_runs)
            and _same_farm_runs(self.farm_runs, other.farm_runs)
        )


@fieldwise_init
struct Waiting(Copyable, Movable, Equatable):
    """Why a queued operation is waiting, when no live worker can run it now.
    Its callers see the reason while it waits."""

    # The operation.
    var operation: OperationId
    # Why no live worker can run it, or empty once one can again.
    var reason: Optional[String]

    def __eq__(self, other: Self) -> Bool:
        return self.operation == other.operation and _same_text(self.reason, other.reason)


@fieldwise_init
struct Refusal(Copyable, Movable, Equatable):
    """Answers every waiter of an operation the scheduler refused to run, with
    the committed reason."""

    # The operation.
    var operation: OperationId
    # Every waiter attached to it, in attach order.
    var waiters: List[WaiterId]
    # Why no worker could run it.
    var reason: String

    def __eq__(self, other: Self) -> Bool:
        return (
            self.operation == other.operation
            and _same_waiters(self.waiters, other.waiters)
            and self.reason == other.reason
        )
