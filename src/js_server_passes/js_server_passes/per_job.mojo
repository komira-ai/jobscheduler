# =============================================================================
# per_job.mojo: the per-job half of a heartbeat (design sections 5.3, 5.7 and
# 6.2, and section 8, rows 25, 37 and 38): what a host that speaks the messages
# keyed by job id is told, and what its job listing commits.
#
# The port of crates/js-lease-server/src/per_job.rs: `JobReply`, `RowState`,
# `serve`, `commands_now`, `commands_over`, `carried_by_queue`, `stops_for`,
# `starts_for`, `exclusive_of` and the private `preparing`. The listing's
# commit is in `per_job_listing` and the commit of a result in
# `per_job_result`; `BeatContext` is in `start`.
#
# `serve` runs once per heartbeat of such a host, after the registry has
# accepted the beat, in this order:
#
# 1. The listing is committed (`commit_listing`): each listed job is compared
#    with the store, one transaction per step; a result moves the job to its
#    end (or back to the queue for its next attempt) and its allocation to
#    releasing, and is acknowledged. A listed job the store holds no live
#    allocation of on the host is judged by what the store records of it: its
#    end, its cancel, or the end of the host's attempt of it is a reason to
#    stop it; a job the store holds no record of is an orphan, named in the
#    reply's `unknown_jobs`, kept running and kept in the host's row. Either
#    way the host's listing is not clean.
# 2. Retired ids are answered (`answer_retired`).
# 3. Confirmed containers are freed: an allocation that is releasing, of a job
#    that has ended or whose attempt a retry ended, whose host no longer lists
#    the job, is freed. For an agent that sends no beat sequence its container
#    is freed only once two applied beats in a row leave it out: the count of
#    each such job is kept in the host's row (`JobReply.missing`).
# 4. The reply is built from what the store holds now: a stop for every job of
#    the host with a cancel intent that has not ended, every listed job that
#    ended, or whose attempt there a retry ended, without the host reporting
#    it, and every listed job with no live allocation on this host that the
#    store records a reason to stop or that is an orphan ended now
#    (`stops_for`); none but an operator's when more than half of the listing
#    is orphans (the guard of `orphans`); then a start for every placed job the
#    host does not list yet (`starts_for`). A job that books the whole host is
#    sent no stop while it is placed, and its start only once the host
#    reported ready and the job is starting; the reply names the allocation of
#    such a job (`JobReply.exclusive`). For a host that polls dispatch a start
#    and a stop that its dispatch queue carries are left out
#    (`commands_now`).
#
# Every change is committed before the reply that depends on it is built: a
# failed commit is an error, and the agent reports again.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - The sinks of live logs are the argument `logs` (a `LogGrants`; `NoLogs`
#   for a server with none), as `start_of` takes it: `BeatContext` has no
#   `logs` field.
# - The listing and the retired ids are two arguments, not a tuple, and
#   `RowState` holds owned maps.
# - The `tracing` warning of a placed job whose start is not sent is not
#   written; the job stays placed as in Rust.
# - The maps and sets are `js_jobs._ordered.OrderedMap` and `OrderedSet`, in
#   key order as Rust's `BTreeMap` and `BTreeSet`.
# =============================================================================

from js_jobs import (
    AllocationId,
    AllocationRecord,
    AllocationStep,
    DispatchKind,
    IdSource,
    JobId,
    JobRecord,
    JobState,
    JobStore,
    JobStoreError,
    Orphan,
)
from js_jobs._ordered import OrderedMap, OrderedSet
from js_jobs.store.hosts import LiveJob
from js_state import Store
from js_wire import (
    Command,
    HeldJob,
    JobResultAck,
    JobStartSpec,
    StopReason,
)

from .alloc import Freed, answer_retired, attempt_over, free_allocation
from .host_starts import StartSign
from .orphans import Judged, Listing, held, judge
from .per_job_listing import commit_listing, job_id_of
from .start import BeatContext, LogGrants, start_of


struct JobReply(Copyable, Movable):
    """What a heartbeat's per-job half adds to the reply."""

    # The stops, then the starts.
    var commands: List[Command]
    # A verdict on each listed result this version can read.
    var job_acks: List[JobResultAck]
    # Every retired id the heartbeat listed, each answered.
    var retired_acks: List[String]
    # Whether every listed job is one the host holds a live allocation for; a
    # host whose listing is not clean takes no job.
    var clean: Bool
    # The allocation id of the whole-host job the host is to be prepared for
    # or to hold, when it has one (`exclusive_of`): the reply's `exclusive`.
    var exclusive: Optional[String]
    # For an agent that sends no beat sequence: each job whose confirmed
    # container this listing left out and did not free, with how many applied
    # beats in a row have left it out. Empty for an agent that sends one, whose
    # containers are freed at once.
    var missing: OrderedMap[JobId, UInt32]
    # The listed jobs the store holds no record of, in id order: the reply's
    # `unknown_jobs`.
    var unknown_jobs: List[String]
    # The host's orphans after this listing (`orphans.held`), which the host's
    # row keeps.
    var orphans: OrderedMap[String, Orphan]
    # What the listing decided beside the live allocations, which a reply built
    # again for the same listing keeps (`commands_now`).
    var judged: Judged
    # What the listing's committed results and moves showed of the host's
    # starts, in listing order, which its row's start streak takes.
    var starts: List[StartSign]

    def __init__(
        out self,
        var commands: List[Command],
        var job_acks: List[JobResultAck],
        var retired_acks: List[String],
        clean: Bool,
        var exclusive: Optional[String],
        var missing: OrderedMap[JobId, UInt32],
        var unknown_jobs: List[String],
        var orphans: OrderedMap[String, Orphan],
        var judged: Judged,
        var starts: List[StartSign],
    ):
        """A reply of all its parts."""
        self.commands = commands^
        self.job_acks = job_acks^
        self.retired_acks = retired_acks^
        self.clean = clean
        self.exclusive = exclusive^
        self.missing = missing^
        self.unknown_jobs = unknown_jobs^
        self.orphans = orphans^
        self.judged = judged^
        self.starts = starts^


struct RowState(Copyable, Movable):
    """What the host's row holds that a heartbeat's per-job half reads."""

    # None for an agent that sends a beat sequence, whose confirmed containers
    # are freed as soon as a listing leaves them out; for one that sends none,
    # the count the host's row kept of the applied beats in a row that left out
    # each, and a container is freed once two have.
    var missed: Optional[OrderedMap[JobId, UInt32]]
    # The host's orphans as its row holds them; none reads as none.
    var orphans: Optional[OrderedMap[String, Orphan]]

    def __init__(out self):
        """A row that holds neither count (Rust's `Default`)."""
        self.missed = None
        self.orphans = None

    def __init__(
        out self,
        var missed: Optional[OrderedMap[JobId, UInt32]],
        var orphans: Optional[OrderedMap[String, Orphan]],
    ):
        """A row that holds `missed` and `orphans`."""
        self.missed = missed^
        self.orphans = orphans^


def _held_names(
    listed: List[HeldJob], retired: List[String]
) -> OrderedSet[String]:
    """The ids the host listed or retired."""
    var names = OrderedSet[String]()
    for i in range(len(listed)):
        _ = names.insert(listed[i].job_id.copy())
    for i in range(len(retired)):
        _ = names.insert(retired[i].copy())
    return names^


def serve[
    S: Store, I: IdSource, L: LogGrants
](
    jobs: JobStore[S, I],
    context: BeatContext,
    listed: List[HeldJob],
    retired: List[String],
    room: Int,
    row: RowState,
    logs: L,
) raises JobStoreError -> JobReply:
    """The per-job half of a heartbeat of the host `context` names, listing
    `listed` and `retired`, with room for `room` commands and the host's row
    holding `row`: the listing and the retired ids committed, confirmed
    containers freed, the listed jobs the host holds no live allocation for
    judged (`orphans`), then the stops and starts that follow from the store.

    Raises the first `JobStoreError` of a read or a commit; what was committed
    before it stays, and the agent reports again."""
    var reported = commit_listing(jobs, context, listed)
    for i in range(len(retired)):
        var id = job_id_of(retired[i])
        if id:
            answer_retired(jobs, context.host, id.value())
    var named = _held_names(listed, retired)
    var missing = OrderedMap[JobId, UInt32]()
    var live = jobs.live_on(context.host)
    var freed = OrderedSet[String]()
    for i in range(len(live)):
        ref entry = live[i]
        ref allocation = entry.allocation
        var over = True
        if entry.job:
            over = attempt_over(entry.job.value())
        var gone = not named.contains(allocation.job.as_str())
        if allocation.step != AllocationStep.Releasing or not over or not gone:
            continue
        var seen = False
        var count = UInt32(0)
        if row.missed:
            seen = True
            var known = row.missed.value().get(allocation.job)
            if known:
                count = known.value()
        if seen and count == 0:
            _ = missing.insert(allocation.job.copy(), UInt32(1))
        else:
            _ = free_allocation(jobs, allocation.job, Freed.HostConfirmed)
            _ = freed.insert(allocation.job.as_str())
    # The reply is built over the live allocations read here, less those just
    # freed: nothing since has written another job's allocation or record.
    var kept = List[LiveJob]()
    for i in range(len(live)):
        if not freed.contains(live[i].allocation.job.as_str()):
            kept.append(live[i].copy())
    var before = OrderedMap[String, Orphan]()
    if row.orphans:
        before = row.orphans.value().copy()
    var found = held(jobs, before, reported.unknown)
    var judged = judge(
        context.host,
        context.metrics,
        context.limits,
        Listing(len(listed), reported.stopped.copy()),
        found.orphans,
        before,
        found.at,
    )
    var built = commands_over(
        jobs, context, kept, listed, retired, judged, room, logs
    )
    var unknown_jobs = reported.unknown.keys()
    return JobReply(
        built[0].copy(),
        reported.acks.copy(),
        retired.copy(),
        len(reported.unknown) == 0 and len(reported.stopped) == 0,
        built[1].copy(),
        missing^,
        unknown_jobs^,
        found.orphans.copy(),
        judged^,
        reported.starts.copy(),
    )


def commands_now[
    S: Store, I: IdSource, L: LogGrants
](
    jobs: JobStore[S, I],
    context: BeatContext,
    listed: List[HeldJob],
    retired: List[String],
    judged: Judged,
    room: Int,
    logs: L,
) raises JobStoreError -> Tuple[List[Command], Optional[String]]:
    """Step 4 of the module header alone: the stops and starts, at most `room`
    of them, and the allocation of the whole-host job, that follow from what
    the store holds now for the host that listed `listed` and `retired`, and
    from what its listing decided (`judged`: the stops of listed jobs it holds
    no live allocation for, and the guard). It reads and commits nothing else,
    so a heartbeat whose reply is held builds it again, once a placement wakes
    it, over the listing it already committed and what that decided.

    For a host that polls dispatch (`BeatContext.polls_dispatch`) a start is
    left out when the host's dispatch queue carries a start of its allocation,
    and a stop when the queue carries a stop of its job's live allocation: the
    poll hands those out. Everything else stays. A host that does not poll is
    sent every start and stop.

    Raises the `JobStoreError` of the read of the host's allocations and, for a
    host that polls, of its dispatch queue."""
    var live = jobs.live_on(context.host)
    return commands_over(jobs, context, live, listed, retired, judged, room, logs)


def commands_over[
    S: Store, I: IdSource, L: LogGrants
](
    jobs: JobStore[S, I],
    context: BeatContext,
    live: List[LiveJob],
    listed: List[HeldJob],
    retired: List[String],
    judged: Judged,
    room: Int,
    logs: L,
) raises JobStoreError -> Tuple[List[Command], Optional[String]]:
    """`commands_now` over `live`, the host's live allocations as the caller
    read them, which `serve` reads once for its step 3 and its reply.

    Raises the `JobStoreError` of the read of the host's dispatch queue, for a
    host that polls."""
    var named = _held_names(listed, retired)
    var queued = carried_by_queue(jobs, context)
    var exclusive = exclusive_of(live)
    var stopped_by_queue = OrderedSet[String]()
    for i in range(len(live)):
        if queued[1].contains(live[i].allocation.allocation_id):
            _ = stopped_by_queue.insert(live[i].allocation.job.as_str())
    var stops = stops_for(live, listed, judged)
    var commands = List[Command]()
    for i in range(len(stops)):
        if stopped_by_queue.contains(stops.key_at(i)):
            continue
        commands.append(
            Command.job_stop(stops.key_at(i), Optional[StopReason](stops.value_at(i)))
        )
    var starts = starts_for(live, named, queued[0], context, logs)
    for i in range(len(starts)):
        commands.append(Command.job_start(starts[i].copy()))
    var out = List[Command]()
    for i in range(len(commands)):
        if i >= room:
            break
        out.append(commands[i].copy())
    return (out^, exclusive^)


def carried_by_queue[
    S: Store, I: IdSource
](jobs: JobStore[S, I], context: BeatContext) raises JobStoreError -> Tuple[
    OrderedSet[AllocationId], OrderedSet[AllocationId]
]:
    """The allocations the dispatch queue of the host of `context` carries a
    start of, and a stop of: both empty for a host that does not poll dispatch,
    which reads nothing.

    Raises the `JobStoreError` of the read of the queue."""
    var starts = OrderedSet[AllocationId]()
    var stops = OrderedSet[AllocationId]()
    if not context.polls_dispatch:
        return (starts^, stops^)
    var queue = jobs.dispatch_queue(context.host)
    for i in range(len(queue)):
        if queue[i].kind == DispatchKind.Start:
            _ = starts.insert(queue[i].allocation_id)
        if queue[i].kind == DispatchKind.Stop:
            _ = stops.insert(queue[i].allocation_id)
    return (starts^, stops^)


def preparing(allocation: AllocationRecord, job: JobRecord) -> Bool:
    """Whether `job`, placed on `allocation`, is a whole-host job still
    preparing: the host holds no container for it, so it is sent no stop and no
    start, and a cancel of it waits for the host to leave `preparing`."""
    return allocation.booked.is_whole_host() and job.state == JobState.Placed


def stops_for(
    live: List[LiveJob], listed: List[HeldJob], judged: Judged
) -> OrderedMap[String, StopReason]:
    """The jobs a host is told to stop, in id order, each with its reason:
    every job of `live` (the host's live allocations) with a cancel intent that
    has not ended (a whole-host job that is still preparing excepted:
    `StopReason.Cancelled`), every listed job whose attempt on the host is over
    (`attempt_over`) without the host listing its result (`StopReason.Ended`
    for a job that ended, `StopReason.Replaced` for one a retry sent back to
    the queue), and every job of `judged.stops` (listed jobs the host holds no
    live allocation for, judged by `orphans.judge`). Under the guard
    (`judged.guarded`) the live allocations stop nothing: only `judged.stops`,
    which the guard left with an operator's stops alone. It is resent on every
    heartbeat until the host stops listing the job or answers with its retired
    id. This is the one stop rule: a cancel, a start timeout or a wall limit
    that the store records reaches the host through it."""
    # Whether the host lists the job without its result; the later of two
    # entries for one job stands.
    var unreported = OrderedMap[String, Bool]()
    for i in range(len(listed)):
        _ = unreported.insert(listed[i].job_id.copy(), not Bool(listed[i].result))
    var stops = OrderedMap[String, StopReason]()
    if not judged.guarded:
        for i in range(len(live)):
            ref entry = live[i]
            if not entry.job:
                continue
            ref job = entry.job.value()
            var ended = job.state.is_ended()
            var silent = unreported.get(job.id.as_str())
            var unlisted = Bool(silent) and silent.value()
            var cancelled = (
                job.cancel_requested
                and not ended
                and not preparing(entry.allocation, job)
            )
            if cancelled:
                _ = stops.insert(job.id.as_str(), StopReason.Cancelled)
            elif attempt_over(job) and unlisted:
                if ended:
                    _ = stops.insert(job.id.as_str(), StopReason.Ended)
                else:
                    _ = stops.insert(job.id.as_str(), StopReason.Replaced)
    for i in range(len(judged.stops)):
        _ = stops.insert(judged.stops.key_at(i), judged.stops.value_at(i))
    return stops^


def starts_for[
    L: LogGrants
](
    live: List[LiveJob],
    held: OrderedSet[String],
    queued: OrderedSet[AllocationId],
    context: BeatContext,
    logs: L,
) -> List[JobStartSpec]:
    """The starts a host is sent: one for each job of `live` with a booked
    allocation and no cancel intent that is not in `held` (listed or retired by
    the host) and whose allocation is not in `queued` (the dispatch queue
    hands its start out), resent on every heartbeat until the host lists it. A
    job that shares the host is sent its start while it is placed; a job that
    books the whole host, once the host reported ready and moved it to
    starting. A start the wire cannot carry is not sent; the start timeout ends
    its job."""
    var specs = List[JobStartSpec]()
    for i in range(len(live)):
        ref entry = live[i]
        if not entry.job:
            continue
        ref job = entry.job.value()
        ref allocation = entry.allocation
        var due = JobState.Placed
        if allocation.booked.is_whole_host():
            due = JobState.Starting
        var wanted = (
            allocation.step == AllocationStep.Booked
            and job.state == due
            and not job.cancel_requested
            and not held.contains(job.id.as_str())
            and not queued.contains(allocation.allocation_id)
        )
        if not wanted:
            continue
        try:
            specs.append(start_of(job, allocation, context, logs))
        except:
            pass
    return specs^


def exclusive_of(live: List[LiveJob]) -> Optional[String]:
    """The allocation id of the whole-host job `live` holds a host for, which
    the host is to prepare for or keep: a booked allocation of the whole host
    whose job is placed (and has no cancel intent: a cancelled job's host is
    let go), starting or running. None for a host with no such job. A host
    holds at most one."""
    for i in range(len(live)):
        ref entry = live[i]
        if not entry.job:
            continue
        ref job = entry.job.value()
        var whole = entry.allocation.booked.is_whole_host()
        var waiting = job.state == JobState.Placed and not job.cancel_requested
        var holding = (
            job.state == JobState.Starting or job.state == JobState.Running
        )
        if (
            whole
            and (waiting or holding)
            and entry.allocation.step == AllocationStep.Booked
        ):
            return Optional[String](String(entry.allocation.allocation_id))
    return None
