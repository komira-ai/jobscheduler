# =============================================================================
# queue.mojo: why a queued job waits, in the words the engine decides in and
# the job store records (`docs/design/queue-status.md`): a `QueueCode`, the
# `JobEventKind` of each event a job's history keeps, and the `QueueNote` one
# outcome of a pass makes for a job.
#
# The port of `js_types::queue` (crates/js-types/src/queue.rs).
#
# The engine decides a note and the job store applies it to the job's record
# with its own clock. Neither enum is open: a reader that meets a value it does
# not know reads it as the `Unspecified` value. Each enum writes its variant's
# name.
# =============================================================================

from .ids import HostId


struct QueueCode(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Why a job is where it is in the queue. The values and their numbers are
    those of the job service's `QueueStatusCode`. Ordered as declared."""

    var _v: UInt8

    # Nothing recorded yet.
    comptime Unspecified = QueueCode(_v=0)
    # No open host has room for the job now.
    comptime WaitingForCapacity = QueueCode(_v=1)
    # The job books a whole host and none is free.
    comptime WaitingForWholeHost = QueueCode(_v=2)
    # An acquire for the job was refused for quota; its instance type is passed
    # over in that region for a while.
    comptime QuotaBackoff = QueueCode(_v=3)
    # An acquire for the job was refused for capacity; the next zone, offer or
    # provider is asked.
    comptime FailingOver = QueueCode(_v=4)
    # The job was placed on a host.
    comptime Placed = QueueCode(_v=5)
    # A machine was launched for the job, and the job waits for it to join.
    comptime WaitingForMachine = QueueCode(_v=6)
    # An attempt of the job ended in a way that retries, and the job waits out
    # its backoff, and for the ended attempt's allocation to be freed, before
    # its next attempt is placed.
    comptime WaitingForRetry = QueueCode(_v=7)

    def __init__(out self, *, _v: UInt8):
        """The code numbered `_v` in declaration order."""
        self._v = _v

    @staticmethod
    def default() -> Self:
        """What is not recorded: `Unspecified`."""
        return Self.Unspecified

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("Unspecified")
        elif self._v == 1:
            writer.write("WaitingForCapacity")
        elif self._v == 2:
            writer.write("WaitingForWholeHost")
        elif self._v == 3:
            writer.write("QuotaBackoff")
        elif self._v == 4:
            writer.write("FailingOver")
        elif self._v == 5:
            writer.write("Placed")
        elif self._v == 6:
            writer.write("WaitingForMachine")
        else:
            writer.write("WaitingForRetry")


struct JobEventKind(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """What one event of a job's history says happened. The values and their
    numbers are those of the job service's `JobEventKind`. Ordered as
    declared."""

    var _v: UInt8

    # Not a kind: what a value this version does not know reads as.
    comptime Unspecified = JobEventKind(_v=0)
    # The job began to wait for room.
    comptime WaitingForCapacity = JobEventKind(_v=1)
    # The job began to wait for a whole host.
    comptime WaitingForWholeHost = JobEventKind(_v=2)
    # An acquire for the job was refused for quota.
    comptime QuotaBackoff = JobEventKind(_v=3)
    # An acquire for the job was refused for capacity.
    comptime FailingOver = JobEventKind(_v=4)
    # The job was placed on a host.
    comptime Placed = JobEventKind(_v=5)
    # A failed whole-host prepare, or a start refused by a host held for
    # maintenance, with no room for the job or still fetching the job's bundle,
    # sent the placed job back to the queue.
    comptime Requeued = JobEventKind(_v=6)
    # A machine was launched for the job.
    comptime WaitingForMachine = JobEventKind(_v=7)
    # An attempt of the job ended in a way that retries, and its next attempt
    # was queued.
    comptime RetryScheduled = JobEventKind(_v=8)

    def __init__(out self, *, _v: UInt8):
        """The kind numbered `_v` in declaration order."""
        self._v = _v

    @staticmethod
    def default() -> Self:
        """What is not recorded: `Unspecified`."""
        return Self.Unspecified

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def write_to(self, mut writer: Some[Writer]):
        if self._v == 0:
            writer.write("Unspecified")
        elif self._v == 1:
            writer.write("WaitingForCapacity")
        elif self._v == 2:
            writer.write("WaitingForWholeHost")
        elif self._v == 3:
            writer.write("QuotaBackoff")
        elif self._v == 4:
            writer.write("FailingOver")
        elif self._v == 5:
            writer.write("Placed")
        elif self._v == 6:
            writer.write("Requeued")
        elif self._v == 7:
            writer.write("WaitingForMachine")
        else:
            writer.write("RetryScheduled")


@fieldwise_init
struct QueueNote(Copyable, Equatable, Movable):
    """What one outcome of a pass records on a job: the code it now shows and
    the detail for a person, the event to append to its history if any, the
    host that event names, and whether the outcome was a placement attempt.
    The store stamps it with its own clock when it applies it."""

    # The code the job shows from now on.
    var code: QueueCode
    # Text for a person saying more. A program acts on the code only.
    var detail: String
    # The event to append, or None for a change that appends none (a detail
    # alone).
    var event: Optional[JobEventKind]
    # The host the event names: the one a job was placed on, or sent back from.
    var host: Optional[HostId]
    # Whether the outcome was a placement attempt, counted in the job's
    # attempts.
    var attempt: Bool

    def __eq__(self, other: Self) -> Bool:
        if self.code != other.code or self.detail != other.detail:
            return False
        if self.attempt != other.attempt:
            return False
        if Bool(self.event) != Bool(other.event):
            return False
        if self.event and self.event.value() != other.event.value():
            return False
        if Bool(self.host) != Bool(other.host):
            return False
        if self.host and self.host.value() != other.host.value():
            return False
        return True
