# =============================================================================
# alloc_history.mojo: the usage history row of a freed allocation (design
# section 6.2), written beside the commit that frees.
#
# The port of the history half of crates/js-lease-server/src/job_alloc.rs:
# `history`, `attempt_times`, `profile_of`, `used_of`, `series_of`,
# `memory_series_of`, `booked_of`, `ended_reason`, `outcome`, `freed_end`,
# `recorded_end`, `outcome_reason` and `millis`.
#
# `history` builds the `EndedRow` of an allocation freed for a reason, from the
# job the caller read before its commit (none for a job whose row was deleted
# at its retention end), and gives the two rows `js_usage.ended_writes` makes
# of it: named by the job id (or, for a job id with a letter the history's ids
# do not take, by the allocation id), on its host, with what it booked, its
# queue wait, its run time, the reason it was freed, what it was measured to
# use, its CPU and memory series, the name of its class, its attempt when it
# is not the first, when the attempt started, the prediction its placement
# kept and how the attempt ended.
#
# Differences from the Rust code:
# - Rust passes the rows as a closure to `free_with` and `end_and_free_with`;
#   here the closure is the `Beside` struct `HistoryBeside`.
# - A `Duration` is a `UInt64` of nanoseconds; `millis` divides it by a
#   million. The CPU per second of `used_of` is computed in 128 bits, as the
#   Rust does, and saturates at the largest `UInt64`.
# - `ended_reason` and `used_of` and the other helpers are public, for the
#   tests that hold them to Rust's.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    AttemptOutcome,
    Beside,
    Booked,
    EndReason,
    JobRecord,
    JobState,
    ResultReason,
    Row,
)
from js_placer import class_name
from js_state import StoreTime
from js_types import CpuSeries, HostId, MemorySeries
from js_usage import (
    AllocationId,
    Booked as UsageBooked,
    DrainOutcome,
    EndedReason,
    EndedRow,
    JobOutcome,
    OutcomeReason,
    OutcomeState,
    ProfileKey,
    Used,
    ended_writes,
)


comptime _NS_PER_MS: UInt64 = 1_000_000


def millis(ns: UInt64) -> UInt64:
    """`ns` nanoseconds in whole milliseconds."""
    return ns // _NS_PER_MS


struct AttemptTimes(Copyable, Movable):
    """When the current attempt of a job started, ended and became placeable."""

    # When the attempt started, if it did.
    var started_at: Optional[StoreTime]
    # When the attempt ended, if it has.
    var ended_at: Optional[StoreTime]
    # When the attempt became placeable.
    var queued_at: StoreTime

    def __init__(
        out self,
        started_at: Optional[StoreTime],
        ended_at: Optional[StoreTime],
        queued_at: StoreTime,
    ):
        """The times of an attempt."""
        self.started_at = started_at.copy()
        self.ended_at = ended_at.copy()
        self.queued_at = queued_at


def attempt_times(job: JobRecord) -> AttemptTimes:
    """When the current attempt of `job` (the one a freed allocation of it
    booked for) started, ended and became placeable: from its entry in the
    job's history once it has ended there, since a retry clears them from the
    job when it queues the next attempt; else the job's own start and end, and
    its submit for a first attempt or the end of the backoff for a later one."""
    var number = job.attempt.number()
    var history = job.attempt.history()
    var queued = job.submitted_at
    var wait = job.attempt.retry_not_before()
    if wait:
        queued = wait.value()
    if len(history) > 0 and history[len(history) - 1].number == number:
        ref closed = history[len(history) - 1]
        return AttemptTimes(
            closed.started_at.copy(),
            Optional[StoreTime](closed.ended_at),
            closed.queued_at,
        )
    return AttemptTimes(job.started_at.copy(), job.ended_at.copy(), queued)


def profile_of(job: JobRecord) -> Optional[ProfileKey]:
    """The history key of `job`'s row: the name of its class (`class_name`),
    the same for every run of what it builds and never its id or image digest.
    Empty for a name that is no profile key (a `size-class` label that starts
    with `.`, `_` or `-`, or a history key with a capital, a space, a slash, a
    colon or over 128 bytes): the row's `class_` keeps it."""
    try:
        return Optional[ProfileKey](ProfileKey.parse(class_name(job)))
    except:
        return Optional[ProfileKey]()


def used_of(job: JobRecord) -> Optional[Used]:
    """What `job` was measured to use, from the usage its host reported with
    its result: its peak memory, and the CPU it used per second of its run
    (from its start to its end), as both the highest and the mean CPU (a job's
    host reports one total, not one per minute; a run of no time used none).
    Empty for a job with no result, or whose host reported no usage."""
    if not job.result:
        return Optional[Used]()
    ref result = job.result.value()
    if not result.usage:
        return Optional[Used]()
    ref usage = result.usage.value()
    var ran_us = UInt64(0)
    if result.timing.started_at:
        ran_us = (
            result.timing.ended_at.since(result.timing.started_at.value())
            // 1000
        )
    var cpu_milli = UInt64(0)
    if ran_us != 0:
        var cpu_us = UInt128(usage.cpu_time_ns // 1000)
        var per_second = (cpu_us * 1000) // UInt128(ran_us)
        if per_second > UInt128(UInt64.MAX):
            cpu_milli = UInt64.MAX
        else:
            cpu_milli = UInt64(per_second)
    return Optional[Used](
        Used(
            cpu_milli=cpu_milli,
            memory_bytes=usage.peak_memory_bytes,
            cpu_mean_milli=cpu_milli,
        )
    )


def series_of(job: JobRecord) -> Optional[CpuSeries]:
    """The CPU series `job`'s host reported with its result, as the usage
    history keeps it; empty for a job with no result and for one whose host
    reported none. It is kept as reported, whether or not the host also
    reported a usage and whatever total CPU it comes to."""
    if not job.result:
        return Optional[CpuSeries]()
    return job.result.value().cpu_series.copy()


def memory_series_of(job: JobRecord) -> Optional[MemorySeries]:
    """The memory series `job`'s host reported with its result, as the usage
    history keeps it; empty for a job with no result and for one whose host
    reported none. It is kept as reported, as the CPU series is, whatever peak
    memory the usage gives."""
    if not job.result:
        return Optional[MemorySeries]()
    return job.result.value().memory_series.copy()


def booked_of(booked: Booked) -> UsageBooked:
    """What `booked` comes to in the usage history."""
    if booked.is_whole_host():
        return UsageBooked(whole_host=True, cpu_milli=0, memory_bytes=0)
    return UsageBooked(
        whole_host=False,
        cpu_milli=booked.cpu_millis,
        memory_bytes=booked.memory_bytes,
    )


def ended_reason(reason: Optional[EndReason]) -> EndedReason:
    """The usage history's reason for an allocation freed for `reason`: an end
    the job came to on its host is a release, a wall limit is a stop at it, an
    absent host is a loss, and a job that never got to run failed to start."""
    if not reason:
        return EndedReason.Released
    var why = reason.value()
    if why == EndReason.WallLimit:
        return EndedReason.StoppedAtWallLimit
    if why == EndReason.HostAbsent:
        return EndedReason.Lost
    if (
        why == EndReason.FailedPrepare
        or why == EndReason.StartTimeout
        or why == EndReason.Refused
    ):
        return EndedReason.FailedToStart
    return EndedReason.Released


def outcome_reason(reason: ResultReason) -> OutcomeReason:
    """The usage history's name of a result's reason."""
    if reason == ResultReason.Exit:
        return OutcomeReason.Exit
    if reason == ResultReason.WallLimit:
        return OutcomeReason.WallLimit
    if reason == ResultReason.Memory:
        return OutcomeReason.Memory
    if reason == ResultReason.Cancelled:
        return OutcomeReason.Cancelled
    if reason == ResultReason.InputFailed:
        return OutcomeReason.InputFailed
    return OutcomeReason.HostMemory


def freed_end(reason: EndReason) -> Optional[JobOutcome]:
    """The end an allocation's free for `reason` says its attempt came to: a
    failed start, a stop at the wall limit or for memory, a cancel or a lost
    host; empty for an exit, which only the job's result tells apart
    (succeeded or failed)."""
    if (
        reason == EndReason.FailedPrepare
        or reason == EndReason.StartTimeout
        or reason == EndReason.Refused
    ):
        return Optional[JobOutcome](
            JobOutcome(
                state=OutcomeState.FailedToStart, reason=Optional[OutcomeReason]()
            )
        )
    if reason == EndReason.WallLimit:
        return Optional[JobOutcome](
            JobOutcome(
                state=OutcomeState.Failed,
                reason=Optional[OutcomeReason](OutcomeReason.WallLimit),
            )
        )
    if reason == EndReason.Memory:
        return Optional[JobOutcome](
            JobOutcome(
                state=OutcomeState.Failed,
                reason=Optional[OutcomeReason](OutcomeReason.Memory),
            )
        )
    if reason == EndReason.Cancelled:
        return Optional[JobOutcome](
            JobOutcome(
                state=OutcomeState.Cancelled,
                reason=Optional[OutcomeReason](OutcomeReason.Cancelled),
            )
        )
    if reason == EndReason.HostAbsent:
        return Optional[JobOutcome](
            JobOutcome(state=OutcomeState.Lost, reason=Optional[OutcomeReason]())
        )
    return Optional[JobOutcome]()


def _attempt_state(outcome: AttemptOutcome) -> OutcomeState:
    """The outcome state of an attempt's recorded outcome."""
    if outcome == AttemptOutcome.Succeeded:
        return OutcomeState.Succeeded
    if outcome == AttemptOutcome.Failed:
        return OutcomeState.Failed
    if outcome == AttemptOutcome.HostLost:
        return OutcomeState.Lost
    if outcome == AttemptOutcome.StartFailed:
        return OutcomeState.FailedToStart
    return OutcomeState.Cancelled


def recorded_end(job: JobRecord) -> Optional[JobOutcome]:
    """How `job`'s current attempt ended, as its record says: the entry its
    history closed for the attempt (an attempt a retry followed keeps its end
    there, not on the job), else the job's own end and its result's reason.
    Empty while the attempt has not ended (a job about to be ended lost or
    cancelled in the commit that frees its allocation)."""
    var number = job.attempt.number()
    var history = job.attempt.history()
    if len(history) > 0 and history[len(history) - 1].number == number:
        ref closed = history[len(history) - 1]
        var why = Optional[OutcomeReason]()
        if closed.end.reason:
            why = Optional[OutcomeReason](outcome_reason(closed.end.reason.value()))
        return Optional[JobOutcome](
            JobOutcome(state=_attempt_state(closed.end.outcome), reason=why)
        )
    var state: OutcomeState
    if job.state == JobState.Succeeded:
        state = OutcomeState.Succeeded
    elif job.state == JobState.Failed:
        state = OutcomeState.Failed
    elif job.state == JobState.Cancelled:
        state = OutcomeState.Cancelled
    elif job.state == JobState.Lost:
        state = OutcomeState.Lost
    elif job.state.is_failed_to_start():
        state = OutcomeState.FailedToStart
    else:
        return Optional[JobOutcome]()
    var reason = Optional[OutcomeReason]()
    if job.result:
        reason = Optional[OutcomeReason](outcome_reason(job.result.value().reason))
    return Optional[JobOutcome](JobOutcome(state=state, reason=reason))


def outcome(job: Optional[JobRecord], reason: Optional[EndReason]) -> Optional[JobOutcome]:
    """How the attempt that an allocation freed for `reason` booked for ended,
    for its usage history row: a booking freed because its start failed (a
    whole-host prepare that failed, a start that timed out or was refused)
    failed to start, whatever the job does next; otherwise the end the job's
    record gives the attempt (`recorded_end`); otherwise the end the free's
    reason says (`freed_end`). Empty when none of these tells (an exit of a job
    whose row is gone, a free with no reason).

    `job` is the record the caller read before its commit, as every other
    field of the row is. A free that also ends the job (lost for an absent
    host, cancelled) passes it before that end, so the free's reason tells the
    end; when another writer ended the job between that read and the commit,
    which keeps that writer's end, the row tells the free's reason, as its
    `ended_reason` does, not that end."""
    var freed = Optional[JobOutcome]()
    if reason:
        freed = freed_end(reason.value())
    if freed and freed.value().state == OutcomeState.FailedToStart:
        return freed^
    if job:
        var recorded = recorded_end(job.value())
        if recorded:
            return recorded^
    return freed^


def history(job: Optional[JobRecord], freed: AllocationRecord) -> List[Row]:
    """The usage history rows of `freed`, the allocation of `job` (empty for a
    job whose row was deleted at its retention end), as `ended_writes` gives
    them: named by the job id (or, for a job id with a letter the history's
    ids do not take, by the allocation id), on its host, with what it booked;
    queued from when its attempt became placeable (the job's submit for the
    first) to this placement, run from the attempt's start to its end
    (`attempt_times`: zero for an attempt that never ran, unknown for a job
    whose row is gone), ended at the free, for the reason it was freed, with
    what it was measured to use (`used_of`), its CPU series (`series_of`) and
    its memory series (`memory_series_of`), with the name of its class as it is
    (`class_name`: a full build target's name kept byte for byte), under that
    name as its profile when it is a profile key (`profile_of`), and with the
    job's attempt when it is not the first: the allocation is the job's
    current attempt's, since the next attempt is placed only once it is freed.
    The row also carries when the attempt started, the prediction the
    allocation kept from its placement, and how the attempt ended
    (`outcome`)."""
    var end = freed.created_at
    if freed.freed_at:
        end = freed.freed_at.value()
    var id = Optional[AllocationId]()
    try:
        id = Optional[AllocationId](AllocationId.parse(freed.job.as_str()))
    except:
        try:
            id = Optional[AllocationId](
                AllocationId.parse(String(freed.allocation_id))
            )
        except:
            pass
    var rows = List[Row]()
    if id:
        rows = _history_rows(job, freed, id.take(), end)
    return rows^


def _history_rows(
    job: Optional[JobRecord],
    freed: AllocationRecord,
    var id: AllocationId,
    end: StoreTime,
) -> List[Row]:
    """The rows of `history` for the allocation `freed` of `job`, named `id`
    and freed at `end`."""
    var rows = List[Row]()
    var queued_ms = Optional[UInt64]()
    var run_ms = Optional[UInt64]()
    var profile = Optional[ProfileKey]()
    var used = Optional[Used]()
    var cpu_series = Optional[CpuSeries]()
    var memory_series = Optional[MemorySeries]()
    var class_ = Optional[String]()
    var attempt = Optional[UInt32]()
    var started_ms = Optional[UInt64]()
    if job:
        ref record = job.value()
        var times = attempt_times(record)
        queued_ms = Optional[UInt64](
            millis(freed.created_at.since(times.queued_at))
        )
        var ended = end
        if times.ended_at:
            ended = times.ended_at.value()
        var began = ended
        if times.started_at:
            began = times.started_at.value()
        run_ms = Optional[UInt64](millis(ended.since(began)))
        profile = profile_of(record)
        used = used_of(record)
        cpu_series = series_of(record)
        memory_series = memory_series_of(record)
        class_ = Optional[String](class_name(record))
        if record.attempt.number() > 1:
            attempt = Optional[UInt32](record.attempt.number())
        if times.started_at:
            started_ms = Optional[UInt64](millis(times.started_at.value().ns))
    var row = EndedRow(
        id=id^,
        profile=profile^,
        host=Optional[HostId](freed.host.copy()),
        booked=Optional[UsageBooked](booked_of(freed.booked)),
        queued_ms=queued_ms^,
        run_ms=run_ms^,
        ended_reason=ended_reason(freed.end_reason),
        drain_outcome=DrainOutcome.None_,
        give_up_outcome=Optional[UInt32](),
        estimated_end=Optional[UInt64](),
        actual_end=millis(end.ns),
        error_ms=Optional[Int64](),
        used=used^,
        cpu_series=cpu_series^,
        class_=class_^,
        attempt=attempt^,
        memory_series=memory_series^,
        started_ms=started_ms^,
        prediction=freed.prediction.copy(),
        end=outcome(job, freed.end_reason),
    )
    var writes = ended_writes(row)
    for i in range(len(writes)):
        rows.append(Row(key=writes[i].key.copy(), value=writes[i].value.copy()))
    return rows^


struct HistoryBeside(Beside, Copyable, Movable):
    """The `Beside` that writes the usage history rows of a free: what Rust
    passes `free_with` and `end_and_free_with` as a closure over the job the
    caller read."""

    # The job the caller read before its commit; empty for a job whose row is
    # gone.
    var job: Optional[JobRecord]

    def __init__(out self, var job: Optional[JobRecord]):
        """The giver of the history rows of an allocation freed with `job`."""
        self.job = job^

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """The usage history rows of `allocation`, freed."""
        return history(self.job, allocation)
