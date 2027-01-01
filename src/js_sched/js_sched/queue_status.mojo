# =============================================================================
# queue_status.mojo: what a pass records of why a queued job waits
# (docs/design/queue-status.md, section 2).
#
# The port of crates/js-sched/src/queue_status.rs: `Outcome`, `note`, `notes`
# and the private `sent_back` and `refusal`. `note` turns the `Outcome` a pass
# reached for one job, and the code the job shows now, into the `QueueNote` the
# job store applies to the job's record, or nothing.
#
# Pass 1 (the placement walk over the open hosts) reaches `Waiting`,
# `WholeHost` and `Placed`; pass 2 (the acquire of a machine, with its
# failover) reaches `Refused` and `Launched`; a failed whole-host prepare
# reaches `Requeued`, a start a held host refused `HeldRequeued`, a start a host
# refused for capacity `CapacityRequeued`, a start a host refused while it
# fetches the job's bundle `BundlePendingRequeued` and a start whose input
# provider did not mount a source in time `InputRequeued`. A pass-2 reason
# outlives pass 1's "nothing is free": a job that shows `QuotaBackoff`,
# `FailingOver` or `WaitingForMachine` keeps it through `Waiting`, and through
# a `WholeHost` with no host being emptied for it, until it is placed, a host
# is emptied or a machine is launched for it, or another refusal comes. An
# event is appended on every change of code, and on every attempt and requeue
# even when the code stays; a change of the detail alone appends none.
#
# Nothing here reads a clock: the store stamps a note with its own when it
# applies it.
#
# Differences from the Rust code:
# - `failover.Refused` is imported as `AcquireRefused`, because `Outcome.Refused` is the variant of that name.
# - The Rust enum `Outcome` is a struct with a tag: each variant is a static
#   method (`Outcome.Waiting(capable)`, `Outcome.Placed(host)`, ...), and the
#   fields of the variants are public fields of the struct that the variant
#   does not use hold their empty value. `Outcome.Refused` holds its `Refused`
#   in the `refused` field.
# - `notes` takes the outcomes as a list, where Rust takes any iterator of
#   references, and returns the notes as a list.
# - Rust's `Debug` derive is not written; the tests compare outcomes and notes
#   by `==`.
# =============================================================================

from js_elastic import RefusalCode
from js_types import HostId, JobEventKind, QueueCode, QueueNote

from .failover import Refused as AcquireRefused

# The tags of `Outcome`, in the Rust declaration order.
comptime _WAITING: UInt8 = 0
comptime _WHOLE_HOST: UInt8 = 1
comptime _REFUSED: UInt8 = 2
comptime _LAUNCHED: UInt8 = 3
comptime _PLACED: UInt8 = 4
comptime _REQUEUED: UInt8 = 5
comptime _HELD_REQUEUED: UInt8 = 6
comptime _CAPACITY_REQUEUED: UInt8 = 7
comptime _BUNDLE_PENDING_REQUEUED: UInt8 = 8
comptime _INPUT_REQUEUED: UInt8 = 9


struct Outcome(Copyable, Movable, Equatable):
    """The outcome a pass reached for one job."""

    # Which variant it is.
    var tag: UInt8
    # `Waiting`: some open host could run the job, but none has room now;
    # otherwise no open host can run it at all.
    var capable: Bool
    # `WholeHost`: the host being emptied for the job (its mark), when there is
    # one. `Placed`, `Requeued`, `HeldRequeued`, `CapacityRequeued`,
    # `BundlePendingRequeued` and `InputRequeued`: the host the variant names.
    var host: Optional[HostId]
    # `Refused`: the refusal, as `AcquireMemory.answered` recorded it.
    var refused: Optional[AcquireRefused]
    # `Launched`: the machine's name.
    var machine: String
    # `HeldRequeued`, `BundlePendingRequeued` and `InputRequeued`: whether the
    # job books a whole host.
    var whole_host: Bool

    def __init__(
        out self,
        *,
        tag: UInt8,
        capable: Bool = False,
        var host: Optional[HostId] = None,
        var refused: Optional[AcquireRefused] = None,
        var machine: String = String(),
        whole_host: Bool = False,
    ):
        self.tag = tag
        self.capable = capable
        self.host = host^
        self.refused = refused^
        self.machine = machine^
        self.whole_host = whole_host

    @staticmethod
    def Waiting(capable: Bool) -> Self:
        """Pass 1 placed the job nowhere. `capable`: some open host could run
        it, but none has room now; otherwise no open host can run it at all."""
        return Self(tag=_WAITING, capable=capable)

    @staticmethod
    def WholeHost(var emptying: Optional[HostId]) -> Self:
        """Pass 1 did not commit the job, which books a whole host. `emptying`:
        the host being emptied for it (its mark), when there is one."""
        return Self(tag=_WHOLE_HOST, host=emptying^)

    @staticmethod
    def Refused(var refused: AcquireRefused) -> Self:
        """Pass 2: an acquire made for the job's request was refused, as
        `AcquireMemory.answered` recorded it."""
        return Self(tag=_REFUSED, refused=Optional[AcquireRefused](refused^))

    @staticmethod
    def Launched(var machine: String) -> Self:
        """Pass 2 launched `machine` for the job's request."""
        return Self(tag=_LAUNCHED, machine=machine^)

    @staticmethod
    def Placed(var host: HostId) -> Self:
        """The job was placed on `host`."""
        return Self(tag=_PLACED, host=Optional[HostId](host^))

    @staticmethod
    def Requeued(var host: HostId) -> Self:
        """A failed whole-host prepare on `host` sent the placed job back to
        the queue."""
        return Self(tag=_REQUEUED, host=Optional[HostId](host^))

    @staticmethod
    def HeldRequeued(var host: HostId, whole_host: Bool) -> Self:
        """`host`, held for maintenance, refused the start of the placed job
        (the agent's code `host-held`), which went back to the queue.
        `whole_host`: the job books a whole host."""
        return Self(tag=_HELD_REQUEUED, host=Optional[HostId](host^), whole_host=whole_host)

    @staticmethod
    def CapacityRequeued(var host: HostId) -> Self:
        """`host` had no room for the placed job when its start reached it (the
        agent's code `no-capacity`), and the job went back to the queue."""
        return Self(tag=_CAPACITY_REQUEUED, host=Optional[HostId](host^))

    @staticmethod
    def BundlePendingRequeued(var host: HostId, whole_host: Bool) -> Self:
        """`host` was fetching the bundle the placed job names and did not hold
        it yet when the job's start reached it (the agent's code
        `bundle-pending`), and the job went back to the queue. `whole_host`: the
        job books a whole host."""
        return Self(tag=_BUNDLE_PENDING_REQUEUED, host=Optional[HostId](host^), whole_host=whole_host)

    @staticmethod
    def InputRequeued(var host: HostId, whole_host: Bool) -> Self:
        """The input provider of `host` did not mount a source of the placed
        job within its agent's wait (the agent's detail `input-unavailable:
        provider-wait`), and the job went back to the queue. `whole_host`: the
        job books a whole host."""
        return Self(tag=_INPUT_REQUEUED, host=Optional[HostId](host^), whole_host=whole_host)

    def __eq__(self, other: Self) -> Bool:
        if self.tag != other.tag:
            return False
        if self.tag == _WAITING:
            return self.capable == other.capable
        if self.tag == _REFUSED:
            return self.refused.value() == other.refused.value()
        if self.tag == _LAUNCHED:
            return self.machine == other.machine
        if self.tag == _WHOLE_HOST:
            if Bool(self.host) != Bool(other.host):
                return False
            return not self.host or self.host.value() == other.host.value()
        if self.host.value() != other.host.value():
            return False
        if self.tag == _HELD_REQUEUED or self.tag == _BUNDLE_PENDING_REQUEUED or self.tag == _INPUT_REQUEUED:
            return self.whole_host == other.whole_host
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _waiting(detail: String, current: QueueCode) -> QueueNote:
    """The note of a job that waits for room: an event on the change of code
    only."""
    var kind = Optional[JobEventKind]()
    if QueueCode.WaitingForCapacity != current:
        kind = Optional[JobEventKind](JobEventKind.WaitingForCapacity)
    return QueueNote(
        code=QueueCode.WaitingForCapacity,
        detail=detail,
        event=kind^,
        host=None,
        attempt=False,
    )


def note(outcome: Outcome, current: QueueCode) -> Optional[QueueNote]:
    """What `outcome` records on a job that shows `current` now; `None` when it
    records nothing: a job pass 2 explains is told nothing is free (no room, or
    no whole host and none being emptied for it), or a refusal other than for
    capacity or quota (which `AcquireMemory.answered` never records)."""
    var tag = outcome.tag
    var explained = (
        current == QueueCode.QuotaBackoff
        or current == QueueCode.FailingOver
        or current == QueueCode.WaitingForMachine
    )
    if explained and (tag == _WAITING or (tag == _WHOLE_HOST and not outcome.host)):
        return None
    if tag == _WAITING:
        if outcome.capable:
            return Optional[QueueNote](
                _waiting("no open host that can run the job has room for it now", current)
            )
        return Optional[QueueNote](_waiting("no open host can run the job", current))
    if tag == _LAUNCHED:
        var kind = Optional[JobEventKind]()
        if QueueCode.WaitingForMachine != current:
            kind = Optional[JobEventKind](JobEventKind.WaitingForMachine)
        return Optional[QueueNote](
            QueueNote(
                code=QueueCode.WaitingForMachine,
                detail="machine "
                + outcome.machine
                + " was launched for the job; it waits for the machine to join",
                event=kind^,
                host=None,
                attempt=False,
            )
        )
    if tag == _WHOLE_HOST:
        var detail = String("no whole host is free")
        if outcome.host:
            detail = "host " + String(outcome.host.value()) + " is being emptied for the job"
        var kind = Optional[JobEventKind]()
        if QueueCode.WaitingForWholeHost != current:
            kind = Optional[JobEventKind](JobEventKind.WaitingForWholeHost)
        return Optional[QueueNote](
            QueueNote(
                code=QueueCode.WaitingForWholeHost,
                detail=detail,
                event=kind^,
                host=None,
                attempt=False,
            )
        )
    if tag == _REFUSED:
        return _refusal(outcome.refused.value())
    var host = outcome.host.value().copy()
    var name = String(host)
    if tag == _PLACED:
        return Optional[QueueNote](
            QueueNote(
                code=QueueCode.Placed,
                detail="placed on host " + name,
                event=Optional[JobEventKind](JobEventKind.Placed),
                host=Optional[HostId](host^),
                attempt=True,
            )
        )
    if tag == _REQUEUED:
        return Optional[QueueNote](
            QueueNote(
                code=QueueCode.WaitingForWholeHost,
                detail="the whole-host prepare on host "
                + name
                + " failed; the job is queued again",
                event=Optional[JobEventKind](JobEventKind.Requeued),
                host=Optional[HostId](host^),
                attempt=False,
            )
        )
    if tag == _HELD_REQUEUED:
        return Optional[QueueNote](
            _sent_back(
                host^,
                outcome.whole_host,
                "host " + name + " is held for maintenance and refused the start; the job is queued again",
            )
        )
    if tag == _CAPACITY_REQUEUED:
        return Optional[QueueNote](
            QueueNote(
                code=QueueCode.WaitingForCapacity,
                detail="host "
                + name
                + " had no room for the job when its start reached it; the job is queued again",
                event=Optional[JobEventKind](JobEventKind.Requeued),
                host=Optional[HostId](host^),
                attempt=False,
            )
        )
    if tag == _BUNDLE_PENDING_REQUEUED:
        return Optional[QueueNote](
            _sent_back(
                host^,
                outcome.whole_host,
                "host "
                + name
                + " is still fetching the job's bundle and refused the start; the job is queued again",
            )
        )
    return Optional[QueueNote](
        _sent_back(
            host^,
            outcome.whole_host,
            "the input provider of host "
            + name
            + " did not mount the job's input in time; the job is queued again",
        )
    )


def _sent_back(var host: HostId, whole_host: Bool, var detail: String) -> QueueNote:
    """The note of a start `host` refused that sent the job back to the queue,
    for a reason of the host's that `detail` gives: the job waits as it waited
    before it was placed (for a whole host when it books one, else for room),
    with a `REQUEUED` event naming the host; no attempt."""
    var code = QueueCode.WaitingForCapacity
    if whole_host:
        code = QueueCode.WaitingForWholeHost
    return QueueNote(
        code=code,
        detail=detail^,
        event=Optional[JobEventKind](JobEventKind.Requeued),
        host=Optional[HostId](host^),
        attempt=False,
    )


def notes(current: QueueCode, outcomes: List[Outcome]) -> List[QueueNote]:
    """The notes `outcomes`, in order, record on a job that shows `current`
    now: each outcome is decided against the code the notes before it left
    (`note`), so a sequence of outcomes in one pass reads as they came."""
    var code = current
    var out = List[QueueNote]()
    for outcome in outcomes:
        var noted = note(outcome, code)
        if noted:
            var taken = noted.take()
            code = taken.code
            out.append(taken^)
    return out^


def _refusal(refused: AcquireRefused) -> Optional[QueueNote]:
    """The note of `refused`, an attempt that always appends its event:
    `capacity` fails over, `quota` backs off; any other code records nothing."""
    var zone = String()
    if refused.zone:
        zone = " in zone " + refused.zone.value()
    var at = String(refused.provider) + " refused offer " + refused.offer + zone
    if refused.code == RefusalCode.Capacity:
        return Optional[QueueNote](
            QueueNote(
                code=QueueCode.FailingOver,
                detail=at + " for capacity; the next zone, offer or provider is asked",
                event=Optional[JobEventKind](JobEventKind.FailingOver),
                host=None,
                attempt=True,
            )
        )
    if refused.code == RefusalCode.Quota:
        var until = String()
        if refused.passed_over:
            until = "; it is passed over until " + String(refused.passed_over.value().until.millis()) + " ms"
        return Optional[QueueNote](
            QueueNote(
                code=QueueCode.QuotaBackoff,
                detail=at + " for quota" + until,
                event=Optional[JobEventKind](JobEventKind.QuotaBackoff),
                host=None,
                attempt=True,
            )
        )
    return None
