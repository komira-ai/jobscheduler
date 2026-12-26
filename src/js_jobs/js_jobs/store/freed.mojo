# =============================================================================
# freed.mojo: the runs of the freed allocations: what a server teaches the
# history of its job sizes from. A page walks the freed entries
# (`idx/alloc/freed/<at>/<id>`) newest free first (`freed_page`, in reverse, so
# its first page holds the runs freed last) or oldest free first
# (`freed_page_oldest_first`), and reads the allocation rows and then the job
# rows its entries point at `SWEEP_BATCH` keys to a read (`Store.get_many`),
# never a row at a time.
#
# The port of crates/js-jobs/src/store/freed.rs.
#
# Differences from the Rust code:
#   - `Vec<(JobRecord, Booked)>` is a `List[FreedRun]`, `FreedRun` being a
#     struct of the two.
#   - `NonZeroUsize` limits are `Int`s; a limit under 1 is read as 1.
#   - `BTreeMap<JobId, Booked>` is an `OrderedMap`.
#   - The warning of `readable` is said through the core's log sink
#     (`key=<row key>` after the message, as tracing writes it).
#   - `readable` is two functions, one for an allocation row and one for a job
#     row (no function value is passed).
# =============================================================================

from js_state import ResumeToken, ScanRange, Store
from js_types import JobId

from .._eq import _list_eq, _opt_eq
from .._log import LogField, LogLevel
from .._ordered import OrderedMap
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import FREED
from ..keys import job as job_key
from ..record import Booked
from ..record_rows import AllocationRecord, JobRecord
from ..result import SWEEP_BATCH
from ..states import AllocationStep
from ._io import get_many, scan_range
from .core import MAX_PAGE, _Core
from .index import rows_of
from .jobs import allocation_at, job_at

# What the log says of a row a later build wrote.
comptime _LEFT_OUT: StaticString = "a row a later build wrote is left out of the freed runs"


@fieldwise_init
struct FreedRun(Copyable, Equatable, Movable):
    """One run of a freed page: a job that ended with a result and what its
    freed allocation booked."""

    # The job, as its row holds it.
    var job: JobRecord
    # What its freed allocation booked.
    var booked: Booked

    def __eq__(self, other: Self) -> Bool:
        return self.job == other.job and self.booked == other.booked


struct FreedPage(Copyable, Equatable, Movable):
    """A page of the runs of the freed allocations, newest or oldest free first
    (`freed_page`, `freed_page_oldest_first`)."""

    # Each job of the page that ended with a result, with what its freed
    # allocation booked, in the order of the job ids (a reader that needs them
    # in another order sorts them).
    var runs: List[FreedRun]
    # How many freed entries the page walked: a page can hold fewer runs, since
    # an entry's job row may be gone (a job's row is kept for less time than its
    # freed allocation's).
    var entries: Int
    # Where the next page begins, toward older frees (newer ones for
    # `freed_page_oldest_first`); empty after the last.
    var resume: Optional[ResumeToken]

    def __init__(
        out self,
        var runs: List[FreedRun],
        entries: Int,
        var resume: Optional[ResumeToken],
    ):
        self.runs = runs^
        self.entries = entries
        self.resume = resume^

    def __eq__(self, other: Self) -> Bool:
        return (
            _list_eq(self.runs, other.runs)
            and self.entries == other.entries
            and _opt_eq(self.resume, other.resume)
        )


def freed_page[
    S: Store, I: IdSource
](
    core: _Core[S, I], resume: Optional[ResumeToken], limit: Int
) raises JobStoreError -> FreedPage:
    """A page of at most `limit` (and at most `MAX_PAGE`) freed entries, newest
    free first, from the newest or from `resume`, with the run each points at:
    its job, when its row is still held and has a result, with what its
    allocation booked. An entry whose allocation or job row is gone, or is not
    freed, is passed over, and a row a later build wrote is passed over and
    logged. It reads one page of entries and then the allocation and the job
    rows `SWEEP_BATCH` keys to a read. Raises `JobStoreError.corrupt` when a row
    does not parse, and `JobStoreError.store`."""
    var scan = ScanRange.new(String(FREED), min(max(limit, 1), MAX_PAGE)).reverse()
    return _freed_page_of(core, scan^, resume)


def freed_page_oldest_first[
    S: Store, I: IdSource
](
    core: _Core[S, I], resume: Optional[ResumeToken], limit: Int
) raises JobStoreError -> FreedPage:
    """`freed_page`, oldest free first: from the oldest or from `resume`, toward
    newer frees. What a teaching of the whole history reads, so that it can
    teach each page as it is read, in the order the runs were freed."""
    var scan = ScanRange.new(String(FREED), min(max(limit, 1), MAX_PAGE))
    return _freed_page_of(core, scan^, resume)


def _freed_page_of[
    S: Store, I: IdSource
](
    core: _Core[S, I], var scan: ScanRange, resume: Optional[ResumeToken]
) raises JobStoreError -> FreedPage:
    """The page `scan` walks of the freed entries, from `resume` when given."""
    if resume:
        scan = scan.resume(resume.value())
    var page = scan_range(core, scan)
    var entries = len(page.rows)
    var booked = OrderedMap[JobId, Booked]()
    var entry_keys = List[String]()
    for i in range(len(page.rows)):
        entry_keys.append(page.rows[i].key.copy())
    var allocations = rows_of(core, entry_keys)
    for i in range(len(allocations)):
        var key = allocations[i].key.copy()
        var allocation = _readable_allocation(core, key, allocations[i].row.value)
        if allocation is not None and allocation.value().step == AllocationStep.Freed:
            var freed = allocation.take()
            _ = booked.insert(freed.job.copy(), freed.booked)
    var job_keys = List[String]()
    var ids = booked.keys()
    for i in range(len(ids)):
        job_keys.append(job_key(ids[i]))
    var runs = List[FreedRun]()
    var at = 0
    while at < len(job_keys):
        var end = min(at + SWEEP_BATCH, len(job_keys))
        var batch = List[String]()
        for i in range(at, end):
            batch.append(job_keys[i].copy())
        var rows = get_many(core, batch^)
        for i in range(len(rows)):
            var key = rows[i].key.copy()
            var job = _readable_job(core, key, rows[i].row.value)
            if job is not None and job.value().result is not None:
                var share = booked.get(job.value().id)
                if share:
                    runs.append(FreedRun(job.take(), share.value()))
        at = end
    return FreedPage(runs^, entries, page.resume.copy())


def _left_out[S: Store, I: IdSource](core: _Core[S, I], key: String):
    """Logs the row `key` a later build wrote, passed over."""
    var fields = List[LogField]()
    fields.append(LogField(String("key"), key.copy()))
    core.say_fields(LogLevel.Warn, String(_LEFT_OUT), fields)


def _readable_allocation[
    S: Store, I: IdSource
](
    core: _Core[S, I], key: String, value: List[UInt8]
) raises JobStoreError -> Optional[AllocationRecord]:
    """The allocation record of the row `key`, or nothing for a row a later
    build wrote, which is logged and passed over; any other error is the
    read's."""
    try:
        return Optional[AllocationRecord](allocation_at(key, value))
    except e:
        if e.is_unknown_row():
            _left_out(core, key)
            return Optional[AllocationRecord]()
        raise e^


def _readable_job[
    S: Store, I: IdSource
](
    core: _Core[S, I], key: String, value: List[UInt8]
) raises JobStoreError -> Optional[JobRecord]:
    """The job record of the row `key`, or nothing for a row a later build
    wrote, which is logged and passed over; any other error is the read's."""
    try:
        return Optional[JobRecord](job_at(core, key, value))
    except e:
        if e.is_unknown_row():
            _left_out(core, key)
            return Optional[JobRecord]()
        raise e^
