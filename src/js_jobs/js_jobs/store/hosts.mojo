# =============================================================================
# hosts.mojo: what one host holds, and the end of a job whose host says it is
# gone, for the server that serves the host's heartbeats (design sections
# 5.3, 5.7 and 6.2).
#
# The port of crates/js-jobs/src/store/hosts.rs.
#
# Differences from the Rust code:
#   - The `impl JobStore` methods are free functions over the store core
#     (CONVENTIONS.md, "The job store").
#   - `Result<(Option<AllocationRecord>, Option<JobRecord>), JobStoreError>`
#     (`JobRows`) is a struct holding either the two rows or the error of the
#     first row that cannot be read; `Vec<(AllocationRecord, Option<JobRecord>)>`
#     is a list of `LiveJob`; the pair `(JobRecord, AllocationRecord)` is a
#     `Tuple`.
#   - Rust's `decoded` takes the row reader as a function pointer; here it is
#     the two functions `_decoded_job` and `_decoded_allocation`.
#   - `BTreeSet<String>` and `BTreeMap<String, Versioned>` are `OrderedSet` and
#     `OrderedMap`.
#   - `end_and_free` passes `NoRows` (store/jobs.mojo) as the `beside` that
#     gives no rows.
#   - `job_at` and `allocation_at` of store.rs are private copies here
#     (`_job_at`, `_allocation_at`).
#   - `Span` is `IndexSpan` (store/index.mojo).
#   - The local that Rust names `ended`, which shadows the function of that
#     name, is `closed`.
# =============================================================================

from js_state import Cond, Store, StoreTime, Txn, Versioned
from js_types import HostId

from .._ordered import OrderedMap, OrderedSet
from ..codec.alloc_row import decode_allocation
from ..codec.error import DecodeError
from ..error import JobStoreError
from ..ids import IdSource, JobId
from ..keys import (
    UNREAD_ALLOCATION as keys_UNREAD_ALLOCATION,
    allocation as keys_allocation,
    job as keys_job,
    on_host_prefix as keys_on_host_prefix,
)
from ..record_rows import AllocationRecord, JobRecord
from ..result import JobEnd
from ..result_ops import ended
from ..states import AllocationStep, EndReason, may_move
from ._io import commit, decode_job_counted, now
from .callbacks import due_callback
from .core import _Core
from .dispatch import queue_stop, told_by_host
from .index import IndexSpan, indexed_rows, put_allocation, put_job, rows_at
from .jobs import Beside, NoRows, allocation_row, job_row, with_rows


struct JobRows(Copyable, Movable):
    """What the store holds of one job (`rows_of_jobs`): its allocation (a freed
    one included) and its record, each nothing where the job has no such row, as
    `get_allocation` and `get_job` give them; or the error of the first of the
    two rows that cannot be read, the allocation's before the job's. Rust's
    `Result<(Option<AllocationRecord>, Option<JobRecord>), JobStoreError>`."""

    # The error of the first row that cannot be read, when one cannot.
    var error: Optional[JobStoreError]
    # The job's allocation row (none when `error` is set or the job has none).
    var allocation: Optional[AllocationRecord]
    # The job's record (none when `error` is set or the job has none).
    var job: Optional[JobRecord]

    def __init__(
        out self,
        var allocation: Optional[AllocationRecord],
        var job: Optional[JobRecord],
    ):
        """The rows of a job whose rows were read."""
        self.error = Optional[JobStoreError]()
        self.allocation = allocation^
        self.job = job^

    def __init__(out self, var error: JobStoreError):
        """The answer for a job one of whose rows cannot be read."""
        self.error = Optional[JobStoreError](error^)
        self.allocation = Optional[AllocationRecord]()
        self.job = Optional[JobRecord]()

    def is_ok(self) -> Bool:
        """Whether both rows were read."""
        return not self.error


struct LiveJob(Copyable, Movable):
    """A live allocation of a host with its job's record, or nothing for a job
    whose row was deleted at its retention end (`live_on`)."""

    # The live (booked or releasing) allocation.
    var allocation: AllocationRecord
    # Its job's record, if the job's row still exists.
    var job: Optional[JobRecord]

    def __init__(
        out self, var allocation: AllocationRecord, var job: Optional[JobRecord]
    ):
        """A live allocation and its job."""
        self.allocation = allocation^
        self.job = job^


def _allocation_at(
    key: String, value: List[UInt8]
) raises JobStoreError -> AllocationRecord:
    """The allocation the row `key` holds (Rust's `allocation_at` of store.rs;
    a private copy, so this module does not wait for the topic that ports it)."""
    try:
        var allocation = decode_allocation(value)
        if key != keys_allocation(allocation.job):
            raise DecodeError.wrong_key()
        return allocation^
    except why:
        raise JobStoreError.row(key, why^)


def _job_at[
    S: Store, I: IdSource
](
    core: _Core[S, I], key: String, value: List[UInt8]
) raises JobStoreError -> JobRecord:
    """The job the row `key` holds (Rust's `job_at` of store.rs; a private copy
    that counts the decode as every decode of a job row is)."""
    try:
        var job = decode_job_counted(core, value)
        if key != keys_job(job.id):
            raise DecodeError.wrong_key()
        return job^
    except why:
        raise JobStoreError.row(key, why^)


def _rows_by_key[
    S: Store, I: IdSource
](
    core: _Core[S, I], wanted: OrderedSet[String]
) raises JobStoreError -> OrderedMap[String, Versioned]:
    """The rows of `wanted` that exist, by key, `SWEEP_BATCH` keys to a read."""
    var found = rows_at(core, wanted.keys())
    var rows = OrderedMap[String, Versioned]()
    for i in range(len(found)):
        _ = rows.insert(found[i].key, found[i].row.copy())
    return rows^


def _decoded_job[
    S: Store, I: IdSource
](
    core: _Core[S, I], rows: OrderedMap[String, Versioned], key: String
) raises JobStoreError -> Optional[JobRecord]:
    """The job record `rows` holds under `key`; nothing when `rows` has no row
    there."""
    var row = rows.get(key)
    if not row:
        return Optional[JobRecord]()
    return Optional[JobRecord](_job_at(core, key, row.value().value))


def _decoded_allocation(
    rows: OrderedMap[String, Versioned], key: String
) raises JobStoreError -> Optional[AllocationRecord]:
    """The allocation record `rows` holds under `key`; nothing when `rows` has
    no row there."""
    var row = rows.get(key)
    if not row:
        return Optional[AllocationRecord]()
    return Optional[AllocationRecord](_allocation_at(key, row.value().value))


def live_on[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> List[LiveJob]:
    """The live (booked and releasing) allocations on `host`, in job id order,
    each with its job's record, or nothing for a job whose row was deleted at
    its retention end (its allocation is kept as history and may still be
    releasing). It reads the rows of the host's on-host entries and the
    allocation rows this build cannot read, as `booked_on` does, and then the
    live ones' jobs, `SWEEP_BATCH` keys to a read (`Store.get_many`), so a
    host's live jobs cost one read and not one each. Raises `unknown_row` or
    `corrupt` when a row cannot be read (a live allocation that cannot be read
    is not taken as none); the allocations are read first, so an unreadable
    allocation row is the error before an unreadable job row; `store`."""
    var live = List[AllocationRecord]()
    var spans = List[IndexSpan]()
    spans.append(IndexSpan.all(keys_on_host_prefix(host)))
    spans.append(IndexSpan.all(String(keys_UNREAD_ALLOCATION)))
    var found = indexed_rows(core, spans)
    for i in range(len(found)):
        var allocation = _allocation_at(found[i].key, found[i].row.value)
        if allocation.host == host and allocation.step != AllocationStep.Freed:
            live.append(allocation^)
    var wanted = OrderedSet[String]()
    for i in range(len(live)):
        _ = wanted.insert(keys_job(live[i].job))
    var jobs = _rows_by_key(core, wanted)
    var out = List[LiveJob]()
    for i in range(len(live)):
        var job = _decoded_job(core, jobs, keys_job(live[i].job))
        out.append(LiveJob(live[i].copy(), job^))
    return out^


def rows_of_jobs[
    S: Store, I: IdSource
](core: _Core[S, I], ids: List[JobId]) raises JobStoreError -> List[JobRows]:
    """The allocation and the record of each job of `ids`, in the order of `ids`
    (an id named twice is answered twice from one read), as `get_allocation`
    and then `get_job` read them one job at a time, at a cost that does not
    grow with the jobs: every allocation row is read first, then every job row,
    each `SWEEP_BATCH` keys to a read (`Store.get_many`), so a job read here is
    as new as its allocation or newer. A row that cannot be read is the error
    of its job alone (`JobRows`), which a caller meets where it would have read
    that job by itself. Raises `store` when a read fails."""
    var allocation_keys = OrderedSet[String]()
    for i in range(len(ids)):
        _ = allocation_keys.insert(keys_allocation(ids[i]))
    var allocations = _rows_by_key(core, allocation_keys)
    var job_keys = OrderedSet[String]()
    for i in range(len(ids)):
        _ = job_keys.insert(keys_job(ids[i]))
    var jobs = _rows_by_key(core, job_keys)
    var out = List[JobRows]()
    for i in range(len(ids)):
        try:
            var allocation = _decoded_allocation(
                allocations, keys_allocation(ids[i])
            )
            var job = _decoded_job(core, jobs, keys_job(ids[i]))
            out.append(JobRows(allocation^, job^))
        except error:
            out.append(JobRows(error^))
    return out^


def end_and_free[
    S: Store, I: IdSource
](
    core: _Core[S, I], id: JobId, var end: JobEnd, reason: EndReason
) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
    """Ends the job `id` as `end` says and frees its allocation with `reason`, in
    one transaction (design section 5.3, the cancel of a job whose host answers
    that it never held it, and section 8, row 38): the job takes its end as
    `end_job` writes it, and its booked or releasing allocation becomes freed as
    `free` frees it, so the job and its allocation never disagree and the host
    is not left booked. A job that has already ended keeps its first end and
    only its allocation is freed; an allocation already freed keeps its first
    reason; when both are so, nothing is written. An end this call makes
    changes the host's dispatch queue as `end_job`'s does. Raises `not_found`,
    `no_allocation`; `illegal_transition` when the job's state cannot end that
    way; `stale` when either row changed before the commit, or a server handed
    out the job's start in between; as for any read and write."""
    var none = NoRows()
    return end_and_free_with(core, id, end^, reason, none)


def end_and_free_with[
    S: Store, I: IdSource, B: Beside
](
    core: _Core[S, I],
    id: JobId,
    var end: JobEnd,
    reason: EndReason,
    mut beside: B,
) raises JobStoreError -> Tuple[JobRecord, AllocationRecord]:
    """`end_and_free`, with the rows `beside` gives for the freed allocation
    written in the same transaction when this call frees it, each as `(key,
    value)` whatever the key holds, as `free_with` writes them. For an
    allocation already freed `beside` is not called. Errors as `end_and_free`."""
    var job_read = job_row(core, id)
    var job = job_read[0].copy()
    var job_version = job_read[1].copy()
    var allocation_read = allocation_row(core, id)
    var allocation = allocation_read[0].copy()
    var allocation_version = allocation_read[1].copy()
    var at = now(core)
    var txn = Txn()
    var fresh = not job.state.is_ended()
    if fresh:
        var stop = not told_by_host(end)
        txn = queue_stop(
            core,
            txn^,
            job,
            Optional[AllocationRecord](allocation.copy()),
            stop,
            at,
        )
        var to = end.state()
        if not may_move(job.state, to):
            raise JobStoreError.illegal_transition(id.copy(), job.state, to)
        var before = job.copy()
        var closed = ended(job^, end^, at, core.retention)
        txn = put_job(
            txn^,
            Optional[JobRecord](before^),
            closed,
            Cond.version(job_version),
        )
        txn = due_callback(core, txn^, closed, at)
        job = closed^
    if allocation.step != AllocationStep.Freed:
        var freed = allocation.copy()
        freed.step = AllocationStep.Freed
        freed.freed_at = Optional[StoreTime](at)
        freed.end_reason = Optional[EndReason](reason)
        txn = put_allocation(
            txn^,
            Optional[AllocationRecord](allocation^),
            freed,
            Cond.version(allocation_version),
        )
        txn = with_rows(txn^, beside.rows(freed.copy()))
        allocation = freed^
    if len(txn.ops) != 0:
        _ = commit(core, id, txn^)
    core.told_end(fresh, job)
    return Tuple[JobRecord, AllocationRecord](job^, allocation^)
