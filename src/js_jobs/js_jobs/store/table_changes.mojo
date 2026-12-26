# =============================================================================
# table_changes.mojo: what changed in the tables a pass over the queued jobs
# reads (`table_changes`): the queued jobs, the live allocations, the marks and
# the cordons, read from the store's feed rather than from the tables, so a
# reader that holds the tables as they stood at one revision brings them up to
# date by the rows that changed since, and not by reading every queued job
# again.
#
# The port of crates/js-jobs/src/store/table_changes.rs. The feed's rows carry
# the values written, so a job or an allocation that changed is decoded from
# its last row there, as `queued` and `live_allocations` judge the row; for the
# marks and the cordons, a small table each, the answer only says that one
# changed. A row that cannot be decoded is not judged from the feed: the tables
# are then read in full, which fails only if it reads that row.
#
# Differences from the Rust code:
#   - Each `JobStore` method is a free function over the store's `_Core`
#     (`feed_head`, `table_changes`). `MOST_TABLE_CHANGES` lives in
#     `store/core.mojo` (the store's constants are there) and is imported here.
#   - `TableChanges.queued` and `.live` are `OrderedMap`s (Rust `BTreeMap`),
#     so `TableChanges` compares through its own `__eq__`.
#   - Rust's `Option<Option<JobRecord>>` of `queued_at` is `_Judged`: whether
#     the row could be judged, and the job when it is queued.
#   - `note` and `queued_at` take the `_Core`, because the decode of a job row
#     is counted (`decode_job_counted`) and a row a later build wrote is said
#     to the store's log.
#   - `changes_after` is over the `_Core` (Rust makes one copy for every kind
#     of store through `&dyn Store`; here the `_Core` is generic over the
#     store already).
# =============================================================================

from js_state import Change, Changes, Event, Revision, Store
from js_types import JobId

from .._eq import _opt_eq
from .._log import LogField, LogLevel
from .._ordered import OrderedMap
from ..error import JobStoreError
from ..ids import IdSource
from ..keys import ALLOCATION, CORDON, JOB, MARK, UNREAD_ALLOCATION, UNREAD_JOB
from ..keys import job as job_key
from ..record_rows import AllocationRecord, JobRecord
from ..states import AllocationStep, JobState
from ._io import decode_job_counted, head
from .core import MOST_TABLE_CHANGES, _Core
from .jobs import allocation_at

# How many rows of the feed one read of it asks for.
comptime PAGE: Int = 512


struct TableChanges(Copyable, Movable, Equatable):
    """The rows of the tables a pass over the queued jobs reads that changed
    after a revision, each as the last of its rows the feed gave
    (`table_changes`)."""

    # How far the feed was read: every change at or below it that is not told
    # here was told by an earlier answer, so the next call asks after it.
    var head: Revision
    # Each job whose row changed: a value with its record when the job is
    # queued; an empty value when it is not, when its row was deleted, or when
    # a later build wrote it (logged), which `queued` leaves out too.
    var queued: OrderedMap[JobId, Optional[JobRecord]]
    # Each job whose allocation's row changed: a value with the allocation when
    # it is live (booked or releasing), an empty value when it was freed or its
    # row deleted.
    var live: OrderedMap[JobId, Optional[AllocationRecord]]
    # Whether a mark's row was written, deleted or expired.
    var marks: Bool
    # Whether a cordon's row was written, deleted or lapsed.
    var cordons: Bool

    def __init__(out self, head: Revision):
        """Nothing changed yet, the feed read as far as `head`."""
        self.head = head
        self.queued = OrderedMap[JobId, Optional[JobRecord]]()
        self.live = OrderedMap[JobId, Optional[AllocationRecord]]()
        self.marks = False
        self.cordons = False

    def __eq__(self, other: Self) -> Bool:
        if self.head != other.head:
            return False
        if self.marks != other.marks or self.cordons != other.cordons:
            return False
        if len(self.queued) != len(other.queued):
            return False
        if len(self.live) != len(other.live):
            return False
        for i in range(len(self.queued)):
            if self.queued.key_at(i) != other.queued.key_at(i):
                return False
            if not _opt_eq(self.queued.value_at(i), other.queued.value_at(i)):
                return False
        for i in range(len(self.live)):
            if self.live.key_at(i) != other.live.key_at(i):
                return False
            if not _opt_eq(self.live.value_at(i), other.live.value_at(i)):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _Judged(Copyable, Movable):
    """What `_queued_at` made of a job row: whether the feed's row could be
    judged at all, and the job when it is queued."""

    # False for a row that does not parse or holds another job.
    var judged: Bool
    # The job, when the row holds a queued one.
    var job: Optional[JobRecord]

    def __init__(out self, judged: Bool, var job: Optional[JobRecord]):
        self.judged = judged
        self.job = job^


def _queued_at[
    S: Store, I: IdSource
](core: _Core[S, I], key: String, value: List[UInt8]) -> _Judged:
    """The job the row `key` holds when it is queued, judged as `queued`
    judges it (judged, with no job, for a job that is not queued): a row a
    later build wrote is left out and logged. Not judged for a row that does
    not parse or holds another job."""
    try:
        var job = decode_job_counted(core, value)
        if key != job_key(job.id):
            return _Judged(False, Optional[JobRecord]())
        if job.state == JobState.Queued:
            return _Judged(True, Optional[JobRecord](job^))
        return _Judged(True, Optional[JobRecord]())
    except why:
        if why.is_newer():
            var fields = List[LogField]()
            fields.append(LogField(name="key", value=key.copy()))
            core.say_fields(
                LogLevel.Warn,
                "a job row a later build wrote is left out of the queue",
                fields,
            )
            return _Judged(True, Optional[JobRecord]())
        return _Judged(False, Optional[JobRecord]())


def _id_after(key: String, prefix: StaticString) -> Optional[JobId]:
    """The job id the rest of `key` after `prefix` names, if it names one."""
    try:
        return Optional[JobId](
            JobId.parse(String(key[byte = prefix.byte_length() :]))
        )
    except:
        return Optional[JobId]()


def note[
    S: Store, I: IdSource
](core: _Core[S, I], mut changes: TableChanges, change: Change) -> Bool:
    """Notes `change`, a row of the feed, over what earlier rows noted: whether
    it could be judged from the feed. One cannot when it is an entry of the
    rows this build cannot read, a job or allocation key that names no job, a
    job row that does not parse or holds another job, or an allocation row
    that does not parse or that a later build wrote. A row of no table the
    pass reads is judged, and changes nothing. For the store."""
    var key = change.key.copy()
    if key.startswith(UNREAD_JOB) or key.startswith(UNREAD_ALLOCATION):
        return False
    if key.startswith(JOB):
        var id = _id_after(key, JOB)
        if not id:
            return False
        var job = Optional[JobRecord]()
        if change.event.is_put():
            var judged = _queued_at(core, key, change.event.value())
            if not judged.judged:
                return False
            job = judged.job.copy()
        _ = changes.queued.insert(id.value().copy(), job^)
        return True
    if key.startswith(ALLOCATION):
        var id = _id_after(key, ALLOCATION)
        if not id:
            return False
        var live = Optional[AllocationRecord]()
        if change.event.is_put():
            try:
                var allocation = allocation_at(key, change.event.value())
                if allocation.step != AllocationStep.Freed:
                    live = Optional[AllocationRecord](allocation^)
            except:
                return False
        _ = changes.live.insert(id.value().copy(), live^)
        return True
    if key.startswith(MARK):
        changes.marks = True
        return True
    if key.startswith(CORDON):
        changes.cordons = True
        return True
    return True


def feed_head[
    S: Store, I: IdSource
](core: _Core[S, I]) raises JobStoreError -> Optional[Revision]:
    """The store's committed head (`Store.head`): a reader that reads the
    tables in full after taking it reads every commit at or below it, so it
    follows the tables from it with `table_changes`. Empty for a store that
    does not tell its head.

    Raises `Store` when the head cannot be read."""
    return head(core)


def table_changes[
    S: Store, I: IdSource
](core: _Core[S, I], after: Revision) raises JobStoreError -> Optional[
    TableChanges
]:
    """The rows of the queued jobs, the live allocations, the marks and the
    cordons that changed after `after`, read from the store's feed up to the
    head the store tells when the call begins (or up to where the feed stops
    short of it, a commit still to land): each job and allocation as its last
    row there gives it, so tables read at `after` with these applied are the
    tables at `TableChanges.head`. Rows of every other key (the hosts' node
    rows, the duties, the dispatch messages, the index entries) are passed
    over.

    Empty when the feed cannot tell, and the tables are then to be read in
    full: the store tells no head, the feed was trimmed past `after` or cannot
    be read, more than `MOST_TABLE_CHANGES` rows came since, or a row is an
    entry of the rows this build cannot read, names no job, or cannot be
    decoded (the read in full then fails only if it reads that row).

    Raises `Store` when the head cannot be read."""
    var tip = head(core)
    if not tip:
        return Optional[TableChanges]()
    var target = tip.value()
    var changes = TableChanges(after)
    var read = 0
    while changes.head < target:
        var page = Optional[Changes]()
        try:
            page = Optional[Changes](core.store[].changes(changes.head, PAGE))
        except:
            return Optional[TableChanges]()
        ref rows = page.value().rows
        read += len(rows)
        if read > MOST_TABLE_CHANGES:
            return Optional[TableChanges]()
        for i in range(len(rows)):
            if not note(core, changes, rows[i]):
                return Optional[TableChanges]()
        # A feed that stops short of the head (a commit below it still to
        # land) is read on from where it stopped by the next call.
        var cursor = page.value().cursor
        if cursor <= changes.head:
            break
        changes.head = cursor
    return Optional[TableChanges](changes^)
