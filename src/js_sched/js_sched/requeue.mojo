# =============================================================================
# requeue.mojo: requeues as the scheduler reports them for the log: which
# lease it gave up, on which worker, and why. A lease that ended killed for
# memory and is run again is one too (failure classes, 6.1).
#
# The port of crates/js-sched/src/requeue.rs. A requeue changes no state
# outside the scheduler, so it is not an `Effect`: nothing has to be carried
# out. The scheduler keeps a list of them only when asked, for the caller to
# drain and log. Nothing the scheduler decides reads that list, so replaying
# the same inputs gives the same state either way.
#
# The Rust enum `RequeueReason` is a struct with a tag: its unit variants are
# `comptime` members and its two variants with data are the static methods
# `OutOfMemory(booked=, raised=)` and `Lost(why)`. Rust's `Display` is
# `write_to`, word for word. `run_end`, crate-private in Rust, is public here:
# Mojo has no crate privacy, and the scheduler of a later step calls it.
# =============================================================================

from js_types.sched import LeaseId, LostWhy, OperationId, WorkerId
from js_types.sched.usage import RunEnd

# Bytes in a GiB.
comptime _GIB: UInt64 = 1 << 30

# The tags of `RequeueReason`, in the Rust declaration order.
comptime _SILENT: UInt8 = 0
comptime _REPLACED: UInt8 = 1
comptime _RECONNECTED: UInt8 = 2
comptime _NOT_STARTED: UInt8 = 3
comptime _SESSION_SWITCH: UInt8 = 4
comptime _OUT_OF_MEMORY: UInt8 = 5
comptime _NODE_MEMORY_PRESSURE: UInt8 = 6
comptime _RESTARTED: UInt8 = 7
comptime _LOST: UInt8 = 8
comptime _INFRA: UInt8 = 9


struct RequeueReason(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a lease was given up. It writes the reason's plain words, as the
    log shows them."""

    var _tag: UInt8
    # The booking of the killed run, in bytes: `OutOfMemory` only.
    var _booked: UInt64
    # The booking of the next run, in bytes: `OutOfMemory` only.
    var _raised: UInt64
    # How the farm lost the run: `Lost` only.
    var _why: LostWhy

    def __init__(
        out self,
        *,
        _tag: UInt8,
        _booked: UInt64 = 0,
        _raised: UInt64 = 0,
        _why: LostWhy = LostWhy.DaemonRestarted,
    ):
        self._tag = _tag
        self._booked = _booked
        self._raised = _raised
        self._why = _why

    # Its worker was not heard from for the lease grace G.
    comptime Silent = RequeueReason(_tag=_SILENT, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))
    # Another daemon process registered as its worker, the handover grace has
    # ended, and the worker does not list the lease as running.
    comptime Replaced = RequeueReason(_tag=_REPLACED, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))
    # Its `Start` went to an earlier session of the daemon process, which
    # registered again and does not list the lease as running.
    comptime Reconnected = RequeueReason(_tag=_RECONNECTED, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))
    # Its `Start` has been out for the start grace and the worker does not
    # list the lease as running.
    comptime NotStarted = RequeueReason(_tag=_NOT_STARTED, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))
    # Its worker switched the GUI session for it and was silent past the
    # session switch grace.
    comptime SessionSwitch = RequeueReason(_tag=_SESSION_SWITCH, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))
    # The node killed the lease for memory while the action was under its own
    # limit; it runs again with the same booking.
    comptime NodeMemoryPressure = RequeueReason(_tag=_NODE_MEMORY_PRESSURE, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))
    # Another daemon process registered as its worker, naming the process its
    # `Start` went to as its predecessor, which the restarted daemon's drivers
    # killed every run of before it registered; the worker does not list the
    # lease as running.
    comptime Restarted = RequeueReason(_tag=_RESTARTED, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))
    # The worker reported that the farm could not run the action
    # (`Failure.Infra`); it runs again.
    comptime Infra = RequeueReason(_tag=_INFRA, _booked=0, _raised=0, _why=LostWhy(UInt8(0)))

    @staticmethod
    def OutOfMemory(*, booked: UInt64, raised: UInt64) -> Self:
        """The action passed its own memory limit with `booked` bytes booked,
        and runs again with `raised` bytes booked."""
        return Self(_tag=_OUT_OF_MEMORY, _booked=booked, _raised=raised)

    @staticmethod
    def Lost(why: LostWhy) -> Self:
        """The worker reported that the farm lost the run (`why`); it runs
        again."""
        return Self(_tag=_LOST, _why=why)

    def run_end(self) -> RunEnd:
        """How the run of the lease ended, for the per-minute store and the
        shape guard: a kill at its own limit or by the node's backstop, or else
        a run that did not run to its end."""
        if self._tag == _OUT_OF_MEMORY:
            return RunEnd.KilledAtLimit
        if self._tag == _NODE_MEMORY_PRESSURE:
            return RunEnd.BackstopKilled
        return RunEnd.Requeued

    def is_loss(self) -> Bool:
        """Whether the give-up is a lost lease: the node was silent, the
        daemon was replaced, restarted or reconnected without the lease. They
        count toward the cap on lost leases. The ones a worker reports, the
        memory ladder's, a switch of the GUI session and a `Start` that never
        arrived have budgets of their own."""
        return (
            self._tag == _SILENT
            or self._tag == _REPLACED
            or self._tag == _RECONNECTED
            or self._tag == _RESTARTED
        )

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _OUT_OF_MEMORY:
            return self._booked == other._booked and self._raised == other._raised
        if self._tag == _LOST:
            return self._why == other._why
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the reason's words, as the Rust `Display` does."""
        if self._tag == _SILENT:
            writer.write("the node was silent past the lease grace")
        elif self._tag == _REPLACED:
            writer.write(
                "another daemon process registered as the node and does not run it"
                " (handover grace over)"
            )
        elif self._tag == _SESSION_SWITCH:
            writer.write(
                "the node was silent past the session switch grace while it switched the"
                " GUI session for the lease"
            )
        elif self._tag == _RECONNECTED:
            writer.write("the daemon reconnected and does not list it as running")
        elif self._tag == _NOT_STARTED:
            writer.write("the node has not listed it as running within the start grace")
        elif self._tag == _OUT_OF_MEMORY:
            writer.write(
                "the action passed its memory limit with ",
                Gib(self._booked),
                " booked; it runs again with ",
                Gib(self._raised),
                " booked",
            )
        elif self._tag == _NODE_MEMORY_PRESSURE:
            writer.write(
                "the node killed it for memory below the action's own limit (node memory"
                " pressure); it runs again with the same booking"
            )
        elif self._tag == _RESTARTED:
            writer.write("the daemon restarted, and its successor killed the run before registering")
        elif self._tag == _LOST:
            writer.write("the farm lost the run (", self._why, "); it runs again")
        else:
            writer.write("the farm could not run the action (infra failure); it runs again")


@fieldwise_init
struct Gib(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """A memory size in bytes, written in GiB: whole (`2 GiB`) when it is a
    whole number of GiB, else to two decimals (`1.50 GiB`)."""

    # The size, in bytes.
    var value: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the size in GiB, rounded to the nearest hundredth when it is
        not whole."""
        if self.value % _GIB == 0:
            writer.write(self.value // _GIB, " GiB")
            return
        # Rounded to the nearest hundredth, in integers (no float in a pure
        # package's output); 128 bits, so no size overflows.
        var hundredths = (UInt128(self.value) * 100 + UInt128(_GIB // 2)) // UInt128(_GIB)
        var whole = (hundredths // 100).cast[DType.uint64]()
        var part = (hundredths % 100).cast[DType.uint64]()
        writer.write(whole, ".")
        if part < 10:
            writer.write("0")
        writer.write(part, " GiB")


@fieldwise_init
struct Requeue(Copyable, Movable, Equatable):
    """A lease given up, its operation sent back to the queue to be granted
    again."""

    # The operation, queued again.
    var operation: OperationId
    # The lease given up.
    var lease: LeaseId
    # The worker that held it.
    var worker: WorkerId
    # Why it was given up.
    var reason: RequeueReason

    def __eq__(self, other: Self) -> Bool:
        return (
            self.operation == other.operation
            and self.lease == other.lease
            and self.worker == other.worker
            and self.reason == other.reason
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
