# =============================================================================
# per_job_listing.mojo: how a heartbeat's job listing is read and committed
# (design sections 5.3, 5.7 and 6.2, step 1 of the per-job half).
#
# The port of the listing half of crates/js-lease-server/src/per_job.rs:
# `Reported`, the private `Listed`, `commit_listing`, `judge`, `unknown_of` and
# `listed_rows`.
#
# The listed jobs' allocations and records are read before the first commit,
# many keys to a read (`listed_rows`); a job the listing names again is read
# again for that entry, since the commit of its first entry may have moved it.
# Each listed job is judged by what the store holds of it for the host
# (`judge`): placed when the store holds a live allocation of it on the host
# (and, when a result is listed, the allocation the result names), in which
# case its listing is committed (`per_job_result.report`); otherwise a stop
# when the store records a reason, in this order: the job ended
# (`StopReason.Ended`), its client cancelled it (`StopReason.Cancelled`), an
# attempt of it on the host ended (`StopReason.Replaced`); otherwise unknown. A
# listed result of a job that is not placed is answered `Ack.Stale`.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy. `Listed` is the private tagged
#   struct `_Listed`.
# - `listed_rows` answers a `List[Optional[JobRows]]`; a `JobRows` carries its
#   error in its `error` field, which `judge` raises when it is reached.
# - The listing and the host's other reports are the arguments `listed`,
#   `context`; the maps are `js_jobs._ordered.OrderedMap`.
# =============================================================================

from js_jobs import (
    AllocationRecord,
    AllocationStep,
    IdSource,
    JobRecord,
    JobRows,
    JobStore,
    JobStoreError,
)
from js_jobs._ordered import OrderedMap, OrderedSet
from js_state import Store
from js_types import HostId, JobId
from js_wire import Ack, HeldJob, JobResultAck, StopReason

from .host_starts import StartSign
from .per_job_result import report
from .start import BeatContext


struct Reported(Copyable, Movable):
    """What `commit_listing` found."""

    # A verdict on each listed result this version can read, in listing order.
    var acks: List[JobResultAck]
    # The listed job ids the store holds no live allocation of on this host and
    # records a reason to stop, each with it.
    var stopped: OrderedMap[String, StopReason]
    # The listed job ids the store holds no record of, each with whether the
    # host listed its result.
    var unknown: OrderedMap[String, Bool]
    # What the committed listing showed of the host's starts, in listing order.
    var starts: List[StartSign]

    def __init__(out self):
        """Nothing found."""
        self.acks = List[JobResultAck]()
        self.stopped = OrderedMap[String, StopReason]()
        self.unknown = OrderedMap[String, Bool]()
        self.starts = List[StartSign]()


struct _Listed(Copyable, Movable):
    """What the store holds of a job a host lists, for that host: placed (a
    live allocation on the host), a stop for a reason, or unknown (no record
    that bears on the job on this host: an id that is no job id, a job the
    store does not hold, or one it holds that ran no attempt on the host and
    has neither ended nor been cancelled)."""

    comptime _PLACED: UInt8 = 0
    comptime _STOP: UInt8 = 1
    comptime _UNKNOWN: UInt8 = 2

    var tag: UInt8
    var job: Optional[JobRecord]
    var reason: Optional[StopReason]

    def __init__(
        out self,
        tag: UInt8,
        var job: Optional[JobRecord],
        reason: Optional[StopReason],
    ):
        self.tag = tag
        self.job = job^
        self.reason = reason

    @staticmethod
    def placed(var job: JobRecord) -> Self:
        return Self(Self._PLACED, Optional[JobRecord](job^), None)

    @staticmethod
    def stop(reason: StopReason) -> Self:
        return Self(Self._STOP, None, Optional[StopReason](reason))

    @staticmethod
    def unknown() -> Self:
        return Self(Self._UNKNOWN, None, None)


def job_id_of(text: String) -> Optional[JobId]:
    """The job id `text` spells, none when it is no job id."""
    try:
        return Optional[JobId](JobId.parse(text))
    except:
        return None


def listed_rows[
    S: Store, I: IdSource
](jobs: JobStore[S, I], listed: List[HeldJob]) raises JobStoreError -> List[
    Optional[JobRows]
]:
    """What the store holds of each job of `listed`, in listing order, for
    `judge`: none for an id that is no job id, else the job's allocation and
    record (`JobStore.rows_of_jobs`), all of them read in two reads whatever
    the listing's length.

    Raises the `JobStoreError` of a read."""
    var ids = List[Optional[JobId]]()
    var named = List[JobId]()
    for i in range(len(listed)):
        var id = job_id_of(listed[i].job_id)
        if id:
            named.append(id.value().copy())
        ids.append(id^)
    var rows = jobs.rows_of_jobs(named)
    var out = List[Optional[JobRows]]()
    var next = 0
    for i in range(len(ids)):
        if ids[i]:
            out.append(Optional[JobRows](rows[next].copy()))
            next += 1
        else:
            out.append(Optional[JobRows]())
    return out^


def _current(
    allocation: AllocationRecord, host: HostId, held: HeldJob
) -> Bool:
    """Whether `allocation` is a live allocation on `host` and, when `held`
    lists a result, the one the result names."""
    var named = True
    if held.result:
        named = held.result.value().allocation_id == String(
            allocation.allocation_id
        )
    return (
        allocation.host == host
        and allocation.step != AllocationStep.Freed
        and named
    )


def _judge(
    host: HostId, held: HeldJob, rows: Optional[JobRows]
) raises JobStoreError -> _Listed:
    """What the store holds of the job `held` names, for `host`: placed when
    the store holds a live allocation of it on `host` (and, when a result is
    listed, the allocation the result names). Otherwise a stop when the store
    records a reason, in this order: the job ended, its client cancelled it, an
    attempt of it on `host` ended, so the job was sent back to the queue or
    placed again and the host runs an old copy. Otherwise unknown. No
    allocation is made for the job in any case.

    Only records the store holds stop a job: a store that is empty, older than
    the host's work or another farm's holds no end, cancel or attempt of a job
    it never placed, so its jobs read as unknown, never as stopped.

    Raises the error of a row of the job that cannot be read, when `rows` holds
    one."""
    if not rows:
        return _Listed.unknown()
    ref found = rows.value()
    # The allocation was read first: a job read after it is as new as the
    # allocation or newer, so an allocation that moved on is explained by the
    # job's end or its ended attempt here.
    if found.error:
        raise found.error.value().copy()
    if not found.job:
        return _Listed.unknown()
    ref job = found.job.value()
    if found.allocation and _current(found.allocation.value(), host, held):
        return _Listed.placed(job.copy())
    if job.state.is_ended():
        return _Listed.stop(StopReason.Ended)
    if job.cancel_requested:
        return _Listed.stop(StopReason.Cancelled)
    if job.attempt.hosts().contains(host):
        return _Listed.stop(StopReason.Replaced)
    return _Listed.unknown()


def unknown_of[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], host: HostId, listed: List[HeldJob]
) raises JobStoreError -> OrderedMap[String, Bool]:
    """The listed jobs of `listed` the store holds no record of for `host`,
    each with whether the host listed its result, read and never committed:
    what a reply to a beat the row did not apply names, and guards, as the beat
    that applied the listing did.

    Raises the first `JobStoreError` of a read."""
    var unknown = OrderedMap[String, Bool]()
    var all = listed_rows(jobs, listed)
    for i in range(len(listed)):
        var found = _judge(host, listed[i], all[i].copy())
        if found.tag == _Listed._UNKNOWN:
            _ = unknown.insert(listed[i].job_id.copy(), Bool(listed[i].result))
    return unknown^


def commit_listing[
    S: Store, I: IdSource
](
    jobs: JobStore[S, I], context: BeatContext, listed: List[HeldJob]
) raises JobStoreError -> Reported:
    """Commits what the host lists of each job (step 1 of the per-job half) and
    answers each result: `Ack.Accepted` for an end this call committed,
    `Ack.Duplicate` for a job already ended, `Ack.Stale` for a job the store
    holds no live allocation of on this host (or of another allocation) and for
    an end the job's state cannot take. A result whose outcome this version
    does not know is left unanswered and changes nothing. A listed job with no
    live allocation on the host is set apart as `_judge` reads it.

    Raises the first `JobStoreError` of a read or a commit; what was committed
    before it stays."""
    var reported = Reported()
    var judged = OrderedSet[String]()
    var all = listed_rows(jobs, listed)
    for i in range(len(listed)):
        ref held = listed[i]
        var rows = all[i].copy()
        if not judged.insert(held.job_id.copy()):
            var one = List[HeldJob]()
            one.append(held.copy())
            var again = listed_rows(jobs, one)
            rows = again[0].copy()
        var stale = Optional[Ack]()
        if held.result:
            stale = Optional[Ack](Ack.Stale)
        var found = _judge(context.host, held, rows)
        var ack = Optional[Ack]()
        if found.tag == _Listed._PLACED:
            ack = report(
                jobs,
                context,
                found.job.take(),
                held,
                reported.starts,
            )
        elif found.tag == _Listed._STOP:
            _ = reported.stopped.insert(held.job_id.copy(), found.reason.value())
            ack = stale
        else:
            _ = reported.unknown.insert(
                held.job_id.copy(), Bool(held.result)
            )
            ack = stale
        if ack:
            reported.acks.append(JobResultAck(held.job_id.copy(), ack.value()))
    return reported^
