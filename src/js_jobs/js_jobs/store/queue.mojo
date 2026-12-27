# =============================================================================
# queue.mojo: what the placement engine reads of the tables on a pass (design
# sections 5.3, step 5, and 6.2): the queued jobs in queue order (`queued`),
# every live allocation (`live_allocations`), and every job that has not ended
# (`unended`), which the server's metrics count by state.
#
# The port of crates/js-jobs/src/store/queue.rs.
#
# Differences from the Rust code:
#   - `JobStore::queued` and its siblings are free functions over a `_Core`
#     (the `JobStore` methods forward to them).
#   - `queue_order` answers -1, 0 or 1 where Rust answers an `Ordering`; the
#     sort is a stable merge sort over indexes (`std.sort` takes no stateful
#     comparator here), which gives the order Rust's `sort_by` gives.
#   - Rust's `keep: fn(JobState) -> bool` is a `Bool`, `queued_only`: keep the
#     jobs that are queued, or the jobs that have not ended.
#   - The warning for a row a later build wrote says its `key` and its `space`
#     (the space as Rust's `Debug` for `&str` writes it, in quotes).
#   - `allocation_at` (store.rs, private there) is `_allocation_at` here,
#     since `store/rows.mojo` may not exist when this module is written.
#   - Rust's `Span` is `IndexSpan` (store/index.mojo).
# =============================================================================

from js_state import Store

from .._log import LogField, LogLevel
from ..codec.alloc_row import decode_allocation
from ..codec.error import DecodeError
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import ACTIVE, ON_HOST, QUEUED, UNREAD_ALLOCATION, UNREAD_JOB
from ..keys import allocation as allocation_key
from ..keys import job as job_key
from ..queue_key import queue_key
from ..record_rows import AllocationRecord, JobRecord
from ..states import AllocationStep, JobState
from ._io import decode_job_counted
from .core import _Core
from .index import IndexSpan, indexed_rows


def queue_order(a: JobRecord, b: JobRecord) -> Int:
    """The queue order of two jobs: -1 when `a` goes first, 1 when `b` does, 0
    for the same job. The higher priority first; then, of one priority, the one
    whose class and age rank it first (`queue_key`: its submit by the store's
    clock, plus `CLASS_STEP_NS` for each rank its class is below the highest),
    so a job of a higher class goes ahead of a lower one submitted less than the
    steps between them before it; then the earlier submit; then the lower job
    id, so no two jobs tie. Two jobs of one class are in submit order. It is
    the order of `queue_order_at` at any time when no job is older than
    `MAX_AGE_NS`, and is the same at every time: the placer orders a queue
    holding an older job at each pass."""
    if a.priority != b.priority:
        if b.priority < a.priority:
            return -1
        return 1
    var key_a = queue_key(a)
    var key_b = queue_key(b)
    if key_a != key_b:
        if key_a < key_b:
            return -1
        return 1
    if a.submitted_at != b.submitted_at:
        if a.submitted_at < b.submitted_at:
            return -1
        return 1
    if a.id != b.id:
        if a.id < b.id:
            return -1
        return 1
    return 0


def _sorted_by_queue_order(var jobs: List[JobRecord]) -> List[JobRecord]:
    """`jobs` in `queue_order`, equal jobs in their given order (a stable
    bottom-up merge sort of the indexes, so no record moves until the end)."""
    var n = len(jobs)
    var order = List[Int]()
    for i in range(n):
        order.append(i)
    var scratch = List[Int]()
    for _ in range(n):
        scratch.append(0)
    var width = 1
    while width < n:
        var lo = 0
        while lo < n:
            var mid = min(lo + width, n)
            var hi = min(lo + 2 * width, n)
            var left = lo
            var right = mid
            var out = lo
            while left < mid and right < hi:
                if queue_order(jobs[order[right]], jobs[order[left]]) < 0:
                    scratch[out] = order[right]
                    right += 1
                else:
                    scratch[out] = order[left]
                    left += 1
                out += 1
            while left < mid:
                scratch[out] = order[left]
                left += 1
                out += 1
            while right < hi:
                scratch[out] = order[right]
                right += 1
                out += 1
            lo = hi
        for i in range(n):
            order[i] = scratch[i]
        width *= 2
    var sorted = List[JobRecord]()
    for i in range(n):
        sorted.append(jobs[order[i]].copy())
    return sorted^


def queued[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> List[JobRecord]:
    """Every queued job, in queue order (`queue_order`). It reads the rows of
    the queued jobs, through their `queued` entries, and the rows this build
    cannot read; the row is judged, not the entry, so a row an entry names that
    is no longer queued is left out. A row a later build wrote is left out and
    logged, as `list_jobs` leaves it out. Raises `Corrupt` when a row it reads
    does not parse, and `Store`."""
    var found = _jobs_under(core, String(QUEUED), True)
    return _sorted_by_queue_order(found^)


def unended[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> List[JobRecord]:
    """Every job that has not ended (queued, placed, starting or running), in
    job id order. It reads the rows of those jobs, through their `active`
    entries, and the rows this build cannot read, and no row of an ended job:
    what it costs grows with the work in hand, not with the history the store
    keeps. The row is judged, not the entry, and a row a later build wrote is
    left out and logged, as for `queued`. Raises `Corrupt` when a row it reads
    does not parse, and `Store`."""
    return _jobs_under(core, String(ACTIVE), False)


def _jobs_under[
    S: Store, I: IdSource
](
    core: _Core[S, I], space: String, queued_only: Bool
) raises JobStoreError -> List[JobRecord]:
    """The jobs whose rows the entries under `space` and the rows this build
    cannot read point at, in the order of their entries, each kept when it is
    queued (`queued_only`) or when its state has not ended."""
    var jobs = List[JobRecord]()
    var spans = List[IndexSpan]()
    spans.append(IndexSpan.all(space))
    spans.append(IndexSpan.all(String(UNREAD_JOB)))
    var rows = indexed_rows(core, spans)
    for i in range(len(rows)):
        var key = rows[i].key.copy()
        try:
            var job = decode_job_counted(core, rows[i].row.value)
            if key != job_key(job.id):
                raise DecodeError.wrong_key()
            var keep = job.state == JobState.Queued
            if not queued_only:
                keep = not job.state.is_ended()
            if keep:
                jobs.append(job^)
        except e:
            if not e.is_newer():
                raise JobStoreError.corrupt(key, e)
            var fields = List[LogField]()
            fields.append(LogField("key", key))
            fields.append(LogField("space", '"' + space + '"'))
            core.say_fields(
                LogLevel.Warn,
                "a job row a later build wrote is left out of the read",
                fields,
            )
    return jobs^


def _allocation_at(
    key: String, value: List[UInt8]
) raises JobStoreError -> AllocationRecord:
    """The allocation the row `key` holds (store.rs `allocation_at`): a decode
    failure is `JobStoreError.row` (`UnknownRow` for a later build's row,
    `Corrupt` otherwise); a row under another job's key is `WrongKey`."""
    try:
        var allocation = decode_allocation(value)
        if key != allocation_key(allocation.job):
            raise DecodeError.wrong_key()
        return allocation^
    except e:
        raise JobStoreError.row(key, e)


def live_allocations[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> List[AllocationRecord]:
    """Every live (booked or releasing) allocation, of every host, in job id
    order. It reads the rows of the live allocations, through their on-host
    entries, and the allocation rows this build cannot read; no freed row.
    Raises `UnknownRow` or `Corrupt` when an allocation row cannot be read (a
    booking that cannot be counted is not taken as none), and `Store`."""
    var live = List[AllocationRecord]()
    var spans = List[IndexSpan]()
    spans.append(IndexSpan.all(String(ON_HOST)))
    spans.append(IndexSpan.all(String(UNREAD_ALLOCATION)))
    var rows = indexed_rows(core, spans)
    for i in range(len(rows)):
        var allocation = _allocation_at(rows[i].key, rows[i].row.value)
        if not (allocation.step == AllocationStep.Freed):
            live.append(allocation^)
    return live^
