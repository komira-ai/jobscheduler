# =============================================================================
# jobs.mojo: the job and allocation rows of the job store: the types of a
# submit and of a page of jobs, the readers of a job row and an allocation row
# the other topics of the store use, the booking of a host summed from its
# allocation rows, and `get_job`, `get_allocation`, `list_jobs` and `booked_on`.
#
# The port of the reading half of crates/js-jobs/src/store.rs: `NewJob`,
# `Inserted`, `JobPage`, `Row`, `Beside`, `with_rows`, `schema_of`, `same_key`,
# `job_at`, `allocation_at`, `sum_booking`, `live_in`, `booking_of`,
# `booked_in`, `live_rows_in`, `queued_record`, `held`, and the methods
# `get_job`, `get_allocation`, `list_jobs`, `booked_on`, `read_job`, `job_row`,
# `read_allocation`, `allocation_row` and `fresh_allocation_id`. The writes of
# the file are in `jobs_insert.mojo` and `jobs_moves.mojo`.
#
# Differences from the Rust code:
#   - Each method is a free function over the `_Core` (CONVENTIONS.md, "The job
#     store"); `JobStore` forwards to it.
#   - A Rust tuple of a record and its version is a `Tuple[Record, Version]`;
#     `read_job` and `read_allocation` answer an `Optional` of one.
#   - `job_at` takes the core, because every decode of a job row bumps the
#     decode counter (`decode_job_counted`).
#   - `same_key` does not return the record: it raises `DecodeError.wrong_key`
#     when the key is not the record's own, and the caller keeps its record.
#   - `Beside`, Rust's `dyn Fn(&AllocationRecord) -> Vec<Row>`, is a trait; a
#     caller passes a struct holding what the closure captured. `NoRows` is
#     `|_| Vec::new()`.
#   - `list_jobs` takes `limit` as an `Int` (Rust's `NonZeroUsize`): a limit
#     below one is read as one.
#   - `schema_of` is here; the schema step of `JobStore::new` is the job
#     store's.
# =============================================================================

from js_state import (
    Cond,
    ResumeToken,
    ScanRange,
    Store,
    StoreTime,
    Txn,
    TxnRead,
    Version,
    Versioned,
)
from js_types import HostId, JobId

from .._eq import _list_eq, _opt_eq
from .._log import LogField, LogLevel
from .._ordered import OrderedMap, OrderedSet
from ..attempt import AttemptTrail
from ..class_ import JobClass
from ..codec.core import Carried
from ..codec.alloc_row import decode_allocation
from ..codec.error import DecodeError
from ..error import JobStoreError
from ..ids import AllocationId, ClientName, IdSource
from ..keys import (
    JOB,
    SCHEMA,
    UNREAD_ALLOCATION,
    allocation as allocation_key,
    indexed_row,
    job as job_key,
    on_host_prefix,
)
from ..queue import QueueTrail
from ..record import HostBooking, JobSpec
from ..record_rows import AllocationRecord, JobRecord
from ..states import AllocationStep, Exclusion, JobState
from ._io import (
    decode_job_counted,
    get_row,
    mint,
    scan_range,
    view_get,
    view_scan_prefix,
)
from .core import MAX_PAGE, MINT_TRIES, _Core
from .index import IndexSpan, indexed_rows
from .written import Step


@fieldwise_init
struct NewJob(Copyable, Movable, Equatable):
    """A job to record: its id if the client gave one, the job, its priority,
    and the client that submits it."""

    # The client's id, or nothing for the store to mint one.
    var id: Optional[JobId]
    # The job.
    var spec: JobSpec
    # Its priority.
    var priority: Int32
    # The client that submits it, recorded on a new job (`JobRecord.client`);
    # not compared with a stored job of the same id.
    var client: Optional[ClientName]

    def __eq__(self, other: Self) -> Bool:
        return (
            _opt_eq(self.id, other.id)
            and self.spec == other.spec
            and self.priority == other.priority
            and _opt_eq(self.client, other.client)
        )


@fieldwise_init
struct Inserted(Copyable, Movable, Equatable):
    """What `insert_queued` did."""

    # The job's record: the new one, or the one already stored, as it is now.
    var record: JobRecord
    # Whether this call recorded it.
    var created: Bool
    # The step this call's commit made, when it recorded the job.
    var step: Optional[Step]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.record == other.record
            and self.created == other.created
            and _opt_eq(self.step, other.step)
        )


@fieldwise_init
struct JobPage(Copyable, Movable, Equatable):
    """A page of `list_jobs`."""

    # The jobs of the page that pass the filter, in key order.
    var jobs: List[JobRecord]
    # The keys of the page's rows a later build wrote, left out (and logged).
    var skipped: List[String]
    # Where the next page begins; nothing on the last page.
    var resume: Optional[ResumeToken]

    def __eq__(self, other: Self) -> Bool:
        return (
            _list_eq(self.jobs, other.jobs)
            and _list_eq(self.skipped, other.skipped)
            and _opt_eq(self.resume, other.resume)
        )


@fieldwise_init
struct Row(Copyable, Movable, Equatable):
    """One row a caller writes beside a free, or one row read: its key and its
    value."""

    # The row's key.
    var key: String
    # The row's value.
    var value: List[UInt8]

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value


trait Beside:
    """What gives the rows written beside a free (`free_with`,
    `end_and_free_with`), from the allocation as it is freed."""

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """The rows to write with the free of `allocation`."""
        ...


struct NoRows(Beside, Copyable, Movable):
    """The `Beside` that writes no row."""

    def __init__(out self):
        """A giver of no rows."""
        pass

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """No rows."""
        return List[Row]()


def with_rows(var txn: Txn, rows: List[Row]) -> Txn:
    """`txn` with a put of each of `rows`, whatever its key holds. For the
    store."""
    for i in range(len(rows)):
        txn = txn^.put(rows[i].key.copy(), rows[i].value.copy(), Cond.any())
    return txn^


def schema_of(row: Optional[Versioned]) raises JobStoreError -> UInt32:
    """The schema version a `meta/jobs/schema` row holds: `Corrupt` with
    `Missing` when there is no row, with `BadLength` when it is not four
    bytes."""
    if not row:
        raise JobStoreError.corrupt(String(SCHEMA), DecodeError.missing(0))
    ref value = row.value().value
    if len(value) != 4:
        raise JobStoreError.corrupt(String(SCHEMA), DecodeError.bad_length(0))
    return (
        (UInt32(value[0]) << 24)
        | (UInt32(value[1]) << 16)
        | (UInt32(value[2]) << 8)
        | UInt32(value[3])
    )


def same_key(key: String, own: String) raises DecodeError:
    """Raises `DecodeError.wrong_key` unless the row `key` is `own`, the key
    the record read from it names itself by. For the store."""
    if key != own:
        raise DecodeError.wrong_key()


def job_at[
    S: Store, I: IdSource
](core: _Core[S, I], key: String, value: List[UInt8]) raises JobStoreError -> JobRecord:
    """The job the row `key` holds: a row under another job's key is
    `Corrupt` with `WrongKey`, one a later build wrote `UnknownRow`. For the
    store."""
    try:
        var job = decode_job_counted(core, value)
        same_key(key, job_key(job.id))
        return job^
    except why:
        raise JobStoreError.row(key, why)


def allocation_at(
    key: String, value: List[UInt8]
) raises JobStoreError -> AllocationRecord:
    """The allocation the row `key` holds, as `job_at` reads a job. For the
    store."""
    try:
        var allocation = decode_allocation(value)
        same_key(key, allocation_key(allocation.job))
        return allocation^
    except why:
        raise JobStoreError.row(key, why)


def live_in(
    host: HostId, rows: List[Row]
) raises JobStoreError -> List[AllocationRecord]:
    """The allocations of `rows` (allocation rows, key and value) that are
    live on `host`: not freed, and booked on `host` and not another host. A row
    that cannot be read is an error. For the store."""
    var live = List[AllocationRecord]()
    for i in range(len(rows)):
        var allocation = allocation_at(rows[i].key, rows[i].value)
        if allocation.host == host and not (
            allocation.step == AllocationStep.Freed
        ):
            live.append(allocation^)
    return live^


def booking_of(
    host: HostId, live: List[AllocationRecord]
) raises JobStoreError -> HostBooking:
    """What `live`, the live allocations of `host`, book, summed:
    `BookingOverflow` when a count overflows. For the store."""
    var total = HostBooking.default()
    for i in range(len(live)):
        var next = total.plus(live[i].booked)
        if not next:
            raise JobStoreError.booking_overflow(host.copy())
        total = next.value()
    return total


def sum_booking(host: HostId, rows: List[Row]) raises JobStoreError -> HostBooking:
    """What the allocation rows `rows` (key and value) book on `host`,
    summed: those that are live there. For the store."""
    return booking_of(host, live_in(host, rows))


def live_rows_in[
    R: TxnRead
](mut read: R, host: HostId) raises JobStoreError -> List[Row]:
    """The allocation rows (key and value) `read` shows live on `host`: the
    rows of the host's on-host entries and the allocation rows this build
    cannot read. For the store."""
    var entries = view_scan_prefix(read, on_host_prefix(host))
    var unread = view_scan_prefix(read, String(UNREAD_ALLOCATION))
    for i in range(len(unread)):
        entries.append(unread[i].copy())
    var rows = OrderedSet[String]()
    for i in range(len(entries)):
        var row = indexed_row(entries[i].key)
        if row:
            _ = rows.insert(row.value())
    var found = List[Row]()
    for i in range(len(rows)):
        var key = rows.key_at(i)
        var got = view_get(read, key)
        if got:
            found.append(Row(key=key^, value=got.value().value.copy()))
    return found^


def booked_in[
    R: TxnRead
](mut read: R, host: HostId) raises JobStoreError -> HostBooking:
    """What the live allocations on `host` book, summed, as the reads of
    `read` show them: the rows of the host's on-host entries and the
    allocation rows this build cannot read. For the store."""
    return sum_booking(host, live_rows_in(read, host))


def queued_record(
    var id: JobId,
    var spec: JobSpec,
    priority: Int32,
    class_: JobClass,
    var client: Optional[ClientName],
    submitted_at: StoreTime,
) -> JobRecord:
    """The record of the job `id` as it is queued, submitted at
    `submitted_at`. For the store."""
    return JobRecord(
        id=id^,
        spec=spec^,
        priority=priority,
        state=JobState.Queued,
        submitted_at=submitted_at,
        placed_at=None,
        started_at=None,
        ended_at=None,
        host=None,
        cancel_requested=False,
        cancel_requested_at=None,
        result=None,
        start_failure_detail=None,
        lost_cause=None,
        retention_ends=None,
        deadline_floor=None,
        client=client^,
        failed_prepares=0,
        prepare_bars=OrderedMap[HostId, Exclusion](),
        held_refusals=List[HostId](),
        capacity_refusals=List[HostId](),
        input_refusals=List[HostId](),
        queue=QueueTrail(),
        attempt=AttemptTrail(),
        retry_memory_bytes=None,
        class_=class_,
        carried=Carried(),
    )


def held(
    var record: JobRecord, id: JobId, spec: JobSpec
) raises JobStoreError -> Inserted:
    """The answer to a submit of `spec` under `id` that the stored job
    `record` holds: the record, recording nothing, when it is the same job,
    else `JobIdConflict`. For the store."""
    if not record.spec.same_job_as(spec):
        raise JobStoreError.job_id_conflict(id.copy())
    return Inserted(record=record^, created=False, step=None)


# -- rows -----------------------------------------------------------------------------


def read_job[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[
    Tuple[JobRecord, Version]
]:
    """The job `id` and the version of its row, if there is one. For the
    store."""
    var key = job_key(id)
    var row = get_row(core, key)
    if not row:
        return None
    var record = job_at(core, key, row.value().value)
    return Optional[Tuple[JobRecord, Version]](
        Tuple[JobRecord, Version](record^, row.value().version.copy())
    )


def job_row[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Tuple[JobRecord, Version]:
    """The job `id` and its row's version; `NotFound` when there is none. For
    the store."""
    var read = read_job(core, id)
    if not read:
        raise JobStoreError.not_found(id.copy())
    return read.value().copy()


def read_allocation[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[
    Tuple[AllocationRecord, Version]
]:
    """The allocation of the job `id` and the version of its row, if it has
    one (freed ones included). For the store."""
    var key = allocation_key(id)
    var row = get_row(core, key)
    if not row:
        return None
    var record = allocation_at(key, row.value().value)
    return Optional[Tuple[AllocationRecord, Version]](
        Tuple[AllocationRecord, Version](record^, row.value().version.copy())
    )


def allocation_row[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Tuple[
    AllocationRecord, Version
]:
    """The allocation of the job `id` and its row's version; `NoAllocation`
    when it has none. For the store."""
    var read = read_allocation(core, id)
    if not read:
        raise JobStoreError.no_allocation(id.copy())
    return read.value().copy()


def fresh_allocation_id[
    S: Store, I: IdSource
](core: _Core[S, I], earlier: Optional[AllocationId]) raises JobStoreError -> AllocationId:
    """An allocation id for a placement, other than `earlier`, the id of the
    freed allocation the placement replaces: a source that repeats it is drawn
    again, at most `MINT_TRIES` times, then `IdSpaceExhausted`. For the
    store."""
    for _ in range(MINT_TRIES):
        var drawn = AllocationId.from_bits(mint(core))
        if not earlier or not (drawn == earlier.value()):
            return drawn
    raise JobStoreError.id_space_exhausted(MINT_TRIES)


# -- reads of the job store -----------------------------------------------------------------


def get_job[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[JobRecord]:
    """The job `id`, if there is one.

    Raises `UnknownRow` when a later build wrote its row, `Corrupt` when it
    does not parse, `Store`."""
    var read = read_job(core, id)
    if not read:
        return None
    return Optional[JobRecord](read.value()[0].copy())


def get_allocation[
    S: Store, I: IdSource
](core: _Core[S, I], id: JobId) raises JobStoreError -> Optional[AllocationRecord]:
    """The allocation of the job `id`, if it has one (freed ones included).
    Errors as `get_job`."""
    var read = read_allocation(core, id)
    if not read:
        return None
    return Optional[AllocationRecord](read.value()[0].copy())


def list_jobs[
    S: Store, I: IdSource
](
    core: _Core[S, I],
    state: Optional[JobState],
    resume: Optional[ResumeToken],
    limit: Int,
) raises JobStoreError -> JobPage:
    """A page of jobs in id order, at most `limit` rows of the table (and at
    most `MAX_PAGE`), from the start or from `resume`, keeping those in `state`
    when one is given. Filtering happens within the page, so a page can hold
    fewer jobs than the limit, or none, and still have a next page. A row a
    later build wrote is left out, logged and named in `JobPage.skipped`.

    Raises `Corrupt` when a row does not parse, `Store`."""
    var wanted = limit
    if wanted < 1:
        wanted = 1
    if wanted > MAX_PAGE:
        wanted = MAX_PAGE
    var scan = ScanRange.new(String(JOB), wanted)
    if resume:
        scan = scan.resume(resume.value())
    var page = scan_range(core, scan)
    var jobs = List[JobRecord]()
    var skipped = List[String]()
    for i in range(len(page.rows)):
        ref entry = page.rows[i]
        try:
            var job = decode_job_counted(core, entry.row.value)
            same_key(entry.key, job_key(job.id))
            if not state or state.value() == job.state:
                jobs.append(job^)
        except why:
            if why.is_newer():
                var fields = List[LogField]()
                fields.append(LogField(name="key", value=entry.key.copy()))
                core.say_fields(
                    LogLevel.Warn,
                    "a job row a later build wrote is left out of the list",
                    fields,
                )
                skipped.append(entry.key.copy())
            else:
                raise JobStoreError.corrupt(entry.key.copy(), why)
    return JobPage(jobs=jobs^, skipped=skipped^, resume=page.resume.copy())


def booked_on[
    S: Store, I: IdSource
](core: _Core[S, I], host: HostId) raises JobStoreError -> HostBooking:
    """What the live (booked and releasing) allocations on `host` book,
    summed. It reads the rows of the host's on-host entries and the allocation
    rows this build cannot read.

    Raises `UnknownRow` or `Corrupt` when an allocation row cannot be read (a
    booking that cannot be counted is not taken as none), `BookingOverflow`,
    `Store`."""
    var spans = List[IndexSpan]()
    spans.append(IndexSpan.all(on_host_prefix(host)))
    spans.append(IndexSpan.all(String(UNREAD_ALLOCATION)))
    var entries = indexed_rows(core, spans)
    var rows = List[Row]()
    for i in range(len(entries)):
        rows.append(
            Row(key=entries[i].key.copy(), value=entries[i].row.value.copy())
        )
    return sum_booking(host, rows)
