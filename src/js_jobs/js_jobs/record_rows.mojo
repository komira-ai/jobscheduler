# =============================================================================
# record_rows.mojo: the rows of the job tables as the store's callers read and
# write them: the job (`JobRecord`), the allocation (`AllocationRecord`), the
# mark of a queued whole-host job (`MarkRecord`) and the message to a host's
# agent (`DispatchMessage`).
#
# The port of the row structs of crates/js-jobs/src/record.rs (`JobRecord`,
# `AllocationRecord`, `MarkRecord` and its `new`, `DispatchMessage` and its
# `new` and `is_due`) and of `HOST_JOB_TAINT`. The specs, bookings and
# capacities they hold are in record.mojo, the files in files.mojo and the
# small enums in states.mojo.
#
# Differences from the Rust code:
# - A struct has the fields of the Rust struct in the same order, so a caller
#   builds one with keyword arguments in field order. `JobRecord.class_` is
#   Rust's `class` (a keyword in Mojo).
# - `BTreeMap<HostId, Exclusion>` is an `OrderedMap[HostId, Exclusion]`,
#   compared with `map_eq`.
# - The `carried` fields are public (`pub(crate)` in Rust), for the codec.
# - Rust's `StoreTime` durations are nanoseconds; no field here is one.
# - `JobStartSpec` has no `__eq__`; two dispatch messages hold the same start
#   when the texts it encodes to are equal (`job_start_spec_eq`).
# - `DispatchKind` is the js-jobs type of states.mojo, not the wire's.
# =============================================================================

from js_state import StoreTime
from js_types import HostId, JobId, Prediction
from js_wire import JobStartSpec

from ._eq import _list_eq, _opt_eq
from ._ordered import OrderedMap, map_eq
from ._wire_eq import job_start_spec_eq
from .attempt import AttemptTrail
from .class_ import JobClass
from .codec.core import Carried
from .ids import AllocationId, ClientName
from .queue import QueueTrail
from .record import Booked, JobSpec
from .result import JobResult
from .states import (
    AllocationStep,
    DispatchKind,
    EndReason,
    Exclusion,
    JobState,
    LostCause,
    SizedFrom,
)

# The reason of the taint a host-isolation job's placement puts on its host.
comptime HOST_JOB_TAINT: StaticString = "host-job"


@fieldwise_init
struct JobRecord(Copyable, Equatable, Movable):
    """A job's row (design section 10.1)."""

    # The job's id.
    var id: JobId
    # The job as submitted.
    var spec: JobSpec
    # The placement priority, higher first. Not part of the idempotency
    # comparison.
    var priority: Int32
    # Where the job is.
    var state: JobState
    # When it was recorded, by the store's clock.
    var submitted_at: StoreTime
    # When it was last placed.
    var placed_at: Optional[StoreTime]
    # When it began running.
    var started_at: Optional[StoreTime]
    # When it ended.
    var ended_at: Optional[StoreTime]
    # The host it is placed on, once placed.
    var host: Optional[HostId]
    # Whether the client asked to cancel it. Kept after the job ends, however
    # it ends.
    var cancel_requested: Bool
    # When the client first asked to cancel it.
    var cancel_requested_at: Optional[StoreTime]
    # What the job left for its client to read, set when it ends: nothing until
    # then, and for a job that was lost or failed to start.
    var result: Optional[JobResult]
    # The agent's code for a start it refused (`JobEnd.refused`), set when the
    # job ends so; nothing otherwise.
    var start_failure_detail: Optional[String]
    # Why the job was lost, when its end recorded a cause; nothing otherwise.
    var lost_cause: Optional[LostCause]
    # When the job's record may be deleted: set when it ends, to the end plus
    # the store's retention window, and raised at boot; nothing until it ends.
    var retention_ends: Optional[StoreTime]
    # The earliest instant a time limit may end the job while it waits to be
    # placed or to start: written at boot to at least the boot plus
    # `BOOT_GRACE_NS`, so an outage fails no job that waited through it;
    # nothing on a row no boot raised (and on every row an older build wrote).
    var deadline_floor: Optional[StoreTime]
    # The client that submitted the job, as the server named it from the token
    # it presented. Not part of the idempotency comparison: a retry of the same
    # job by another client answers the stored record, which keeps the first.
    # Nothing on a row written before clients were named, and for a job
    # recorded with no client.
    var client: Optional[ClientName]
    # How many whole-host prepares of this job failed (design section 5.4),
    # kept when the job goes back to queued, so the count survives a restart. 0
    # on a row that never had one.
    var failed_prepares: UInt32
    # The hosts the job is kept off, each with until when: those its failed
    # prepares bar, and those that refused its start for a cause of the host.
    # Kept while the job is queued, so the bars survive the deletion of its
    # mark. Empty on none.
    var prepare_bars: OrderedMap[HostId, Exclusion]
    # The host of each start of the job that a held host refused (`host-held`)
    # and that sent it back to the queue, in order. Empty on none.
    var held_refusals: List[HostId]
    # As `held_refusals`, for a host that refused it for capacity
    # (`no-capacity`).
    var capacity_refusals: List[HostId]
    # As `held_refusals`, for a host whose input provider did not mount a
    # source of the job within its agent's wait (`input-unavailable:
    # provider-wait`).
    var input_refusals: List[HostId]
    # Why it waits, its placement attempts and its newest events
    # (`docs/design/queue-status.md`).
    var queue: QueueTrail
    # Its current attempt, the attempts that ended and when the next may be
    # placed.
    var attempt: AttemptTrail
    # The least memory later attempts book after a kill at its own limit.
    var retry_memory_bytes: Optional[UInt64]
    # Its priority class, from its submitter's client; the default on rows
    # recorded before classes.
    var class_: JobClass
    # Fields a later build wrote, kept for the next write of the row.
    var carried: Carried

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.spec == other.spec
            and self.priority == other.priority
            and self.state == other.state
            and self.submitted_at == other.submitted_at
            and _opt_eq(self.placed_at, other.placed_at)
            and _opt_eq(self.started_at, other.started_at)
            and _opt_eq(self.ended_at, other.ended_at)
            and _opt_eq(self.host, other.host)
            and self.cancel_requested == other.cancel_requested
            and _opt_eq(self.cancel_requested_at, other.cancel_requested_at)
            and _opt_eq(self.result, other.result)
            and _opt_eq(self.start_failure_detail, other.start_failure_detail)
            and _opt_eq(self.lost_cause, other.lost_cause)
            and _opt_eq(self.retention_ends, other.retention_ends)
            and _opt_eq(self.deadline_floor, other.deadline_floor)
            and _opt_eq(self.client, other.client)
            and self.failed_prepares == other.failed_prepares
            and map_eq(self.prepare_bars, other.prepare_bars)
            and _list_eq(self.held_refusals, other.held_refusals)
            and _list_eq(self.capacity_refusals, other.capacity_refusals)
            and _list_eq(self.input_refusals, other.input_refusals)
            and self.queue == other.queue
            and self.attempt == other.attempt
            and _opt_eq(self.retry_memory_bytes, other.retry_memory_bytes)
            and self.class_ == other.class_
            and self.carried == other.carried
        )


@fieldwise_init
struct AllocationRecord(Copyable, Equatable, Movable):
    """An allocation's row: the booking of one placement of one job (design
    sections 3.2, 6.2)."""

    # The job it books for; the row's key is the job's.
    var job: JobId
    # This placement's id.
    var allocation_id: AllocationId
    # The host.
    var host: HostId
    # What it books.
    var booked: Booked
    # The host ports the job declared, sorted ascending, each once. They are
    # booked with the allocation and held until it is freed; a row written
    # before this field holds none.
    var host_ports: List[UInt16]
    # Where it is.
    var step: AllocationStep
    # When it was made, by the store's clock.
    var created_at: StoreTime
    # When it was freed.
    var freed_at: Optional[StoreTime]
    # Why it was freed.
    var end_reason: Optional[EndReason]
    # For a whole-host placement: when the agent must have reported the host
    # ready (design section 5.4). Nothing: no deadline.
    var prepare_deadline: Optional[StoreTime]
    # The placement's wall limit in seconds when shorter than the job's own.
    # Nothing: the job's own.
    var wall_limit_secs: Optional[UInt64]
    # Which history sized the job's booking. Nothing: the job named both its
    # CPU and its memory, or the row predates the field.
    var sized_from: Optional[SizedFrom]
    # What placement predicted of the job and its host. Nothing: the placer
    # predicted nothing, or the row predates the field.
    var prediction: Optional[Prediction]
    # Fields a later build wrote, kept for the next write of the row.
    var carried: Carried

    def __eq__(self, other: Self) -> Bool:
        return (
            self.job == other.job
            and self.allocation_id == other.allocation_id
            and self.host == other.host
            and self.booked == other.booked
            and self.host_ports == other.host_ports
            and self.step == other.step
            and self.created_at == other.created_at
            and _opt_eq(self.freed_at, other.freed_at)
            and _opt_eq(self.end_reason, other.end_reason)
            and _opt_eq(self.prepare_deadline, other.prepare_deadline)
            and _opt_eq(self.wall_limit_secs, other.wall_limit_secs)
            and _opt_eq(self.sized_from, other.sized_from)
            and _opt_eq(self.prediction, other.prediction)
            and self.carried == other.carried
        )


@fieldwise_init
struct MarkRecord(Copyable, Equatable, Movable):
    """The mark of a queued whole-host job (design section 5.4): the host it
    holds while that host drains, and what the fields say. It is the row
    `mark/<id>`, one per job, written with the store's `put_mark`; the
    failed-prepare count belongs to the job's row."""

    # The job that holds the mark; the row's key is the job's.
    var job: JobId
    # The held host.
    var host: HostId
    # When the mark was made.
    var made: StoreTime
    # When the host is expected to be drained at the latest (reaching it gives
    # nothing up); raised at boot to at least the boot plus `BOOT_GRACE_NS`.
    var deadline: StoreTime
    # The end of the host's tail when the mark was made: when the job is
    # expected to start there. Nothing: not known.
    var tail_end: Optional[StoreTime]
    # The hosts the job may not mark, each with what keeps it off and until
    # when.
    var exclusions: OrderedMap[HostId, Exclusion]
    # Until when the mark waits for its host's hello, on the store's clock,
    # written once; nothing: no pass waited (an earlier build's row).
    var hello_by: Optional[StoreTime]
    # Fields a later build wrote, kept for the next write of the row.
    var carried: Carried

    @staticmethod
    def new(
        job: JobId, host: HostId, made: StoreTime, deadline: StoreTime
    ) -> MarkRecord:
        """The mark of `job` on `host`, made at `made`, due at `deadline`, with
        nothing else set."""
        return MarkRecord(
            job=job.copy(),
            host=host.copy(),
            made=made,
            deadline=deadline,
            tail_end=Optional[StoreTime](),
            exclusions=OrderedMap[HostId, Exclusion](),
            hello_by=Optional[StoreTime](),
            carried=Carried(),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.job == other.job
            and self.host == other.host
            and self.made == other.made
            and self.deadline == other.deadline
            and _opt_eq(self.tail_end, other.tail_end)
            and map_eq(self.exclusions, other.exclusions)
            and _opt_eq(self.hello_by, other.hello_by)
            and self.carried == other.carried
        )


@fieldwise_init
struct DispatchMessage(Copyable, Equatable, Movable):
    """A message to a host's agent, the row `dispatch/<host>/<seq>`
    (`docs/design/multi-instance.md` section 0.2): a start, which the
    transaction that books the host writes, or a stop, which a transaction that
    ends the job or asks for its cancel writes. Any server hands it out to the
    host's agent (the store's `claim_dispatch`) and deletes it when the agent
    acknowledges it (`ack_dispatch`); a start is deleted with its job's end, and
    every message of a job with the job's row at its retention end."""

    # Start or stop.
    var kind: DispatchKind
    # The job.
    var job: JobId
    # The allocation the message is for: the placement it starts or stops.
    var allocation_id: AllocationId
    # The host whose agent takes the message.
    var host: HostId
    # The store's time the message was queued at; with the host, the allocation
    # and the kind, it makes the row's key.
    var queued_at: StoreTime
    # For a start, the body the agent starts the job from, when the placement
    # was given one; its job id, allocation id and placement time are the
    # placement's own. Nothing for a stop and for a start queued without one.
    var start: Optional[JobStartSpec]
    # The server that last handed the message out, as it named itself; nothing
    # until one has.
    var claimed_by: Optional[String]
    # Until when, on the store's clock, the last hand-out holds the message: no
    # server hands it out again while the clock reads at or before it. Nothing
    # until one has.
    var claim_until: Optional[StoreTime]
    # Fields a later build wrote, kept for the next write of the row.
    var carried: Carried

    @staticmethod
    def new(
        kind: DispatchKind, allocation: AllocationRecord, queued_at: StoreTime
    ) -> DispatchMessage:
        """A message of `kind` for `allocation`, queued at `queued_at`, with no
        start body and never handed out."""
        return DispatchMessage(
            kind=kind,
            job=allocation.job.copy(),
            allocation_id=allocation.allocation_id,
            host=allocation.host.copy(),
            queued_at=queued_at,
            start=Optional[JobStartSpec](),
            claimed_by=Optional[String](),
            claim_until=Optional[StoreTime](),
            carried=Carried(),
        )

    def is_due(self, now: StoreTime) -> Bool:
        """Whether a server may hand the message out when the store's clock
        reads `now`: it was never handed out, or its last hand-out's hold ended
        before `now` (at the instant it ends the message is not yet due)."""
        if self.claim_until:
            return self.claim_until.value() < now
        return True

    def __eq__(self, other: Self) -> Bool:
        var start_same = False
        if self.start is not None and other.start is not None:
            start_same = job_start_spec_eq(self.start.value(), other.start.value())
        else:
            start_same = self.start is None and other.start is None
        return (
            self.kind == other.kind
            and self.job == other.job
            and self.allocation_id == other.allocation_id
            and self.host == other.host
            and self.queued_at == other.queued_at
            and start_same
            and _opt_eq(self.claimed_by, other.claimed_by)
            and _opt_eq(self.claim_until, other.claim_until)
            and self.carried == other.carried
        )
