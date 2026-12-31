# =============================================================================
# seen.mojo: what a pass over the queued jobs saw (`Seen`), the job tables a
# pass read (`Tables`, `Kept`, `Applied`) and what a pass records on each
# queued job's queue status (`Noted`).
#
# The port of crates/js-sched-placer/src/jobs_seen.rs: `Seen` and `but_added`,
# `Tables` and `apply`, `Kept`, `Applied`, `noted_only`, `cordons_from` and
# `Watched`; and of jobs_noted.rs: `Noted`. `TablesFrom` is in pass_sinks.mojo.
# The methods of `SchedPlacer` that read and keep these (`place_jobs_if_changed`,
# `tables`, `note_inserted`, `taken`, `seen_now`, `pass_seen`) read the placer
# and are not here.
#
# A pass after a submit or a heartbeat is skipped when what it depends on is as
# the last pass found it (`Seen`), and the job tables are read again only after
# a write of the job store (`Kept`), brought up to date from the store's feed
# with the rows that changed (`Tables.apply`).
#
# Differences from Rust:
#
#   - `Seen.open` is an `OrderedMap` of owned offers; `hello` and `tainted` are
#     sorted lists of `HostId`; `Seen.__eq__` compares the offers with
#     `open_hosts_eq`.
#   - `Tables.apply` takes the marks and cordons the caller read again as
#     `Optional`s, as Rust does. The feed's `TableChanges` is taken by value;
#     `queue_order` is `js_jobs.queue_order` (an `Int`, negative for `is_lt`).
#   - `Kept.tables` is an `ArcPointer[Tables]`. `ArcPointer` has no strong
#     count, so `Kept.make_mut` always puts an own copy in place of the shared
#     tables, where `Arc::make_mut` copies only when another handle exists; a
#     pass that holds the tables keeps the old handle.
#   - `Watched` holds the wrapped metrics by value (a handle) and the flag
#     `failed` in a cell behind an `ArcPointer`; it is a `PassMetrics`.
#   - `Noted.notes` is public here (Rust keeps it private to `placed` and
#     `waiting`); `Noted` has no `Default` constructor beyond `Noted()`.
#   - The tests of `lock`, `lock_if_free` (Rust's mutex helpers) are not ported:
#     the placer's lock is a spin lock without poisoning.
# =============================================================================

from std.memory import ArcPointer

from js_jobs import (
    AllocationRecord,
    JobClass,
    JobRecord,
    MarkRecord,
    TableChanges,
    Written,
    queue_order,
)
from js_jobs._ordered import OrderedMap as JobMap
from js_sched.ordered import OrderedMap
from js_sched.queue_status import Outcome, notes
from js_state import Revision
from js_types import HostId, JobId, QueueCode, QueueNote, Timestamp
from js_types.cordon import Cordon
from js_whole import WholeNodeConfig

from .oldest import OldestQueued
from .pass_sinks import PassMetrics, TablesFrom, open_hosts_eq
from .room import OpenHost


def _same[T: Equatable & Copyable](a: Optional[T], b: Optional[T]) -> Bool:
    if not a and not b:
        return True
    if not a or not b:
        return False
    return a.value() == b.value()


def _present[T: Copyable](value: Optional[T]) -> Bool:
    if not value:
        return False
    return True


def _hosts_eq(a: List[HostId], b: List[HostId]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct Seen(Copyable, Movable, Equatable):
    """What one pass over the queued jobs depended on besides the clock and pass
    2, as it stood when the pass began."""

    var tables: UInt64
    """How many changes of what the job tables hold the placer had counted."""
    var reshaped: UInt64
    """How many of those were other than a job newly queued."""
    var engine: UInt64
    """How many changes the engine had been told of from outside the passes."""
    var open: OrderedMap[HostId, OpenHost]
    """The hosts open to jobs, each with what it offers."""
    var hello: List[HostId]
    """The hosts that said hello: a sorted set."""
    var tainted: List[HostId]
    """The hosts a taint closes: a sorted set."""
    var whole: Optional[WholeNodeConfig]
    """The pool's whole-node settings."""

    def __init__(
        out self,
        tables: UInt64,
        reshaped: UInt64,
        engine: UInt64,
        var open: OrderedMap[HostId, OpenHost],
        var hello: List[HostId],
        var tainted: List[HostId],
        var whole: Optional[WholeNodeConfig],
    ):
        """What a pass saw."""
        self.tables = tables
        self.reshaped = reshaped
        self.engine = engine
        self.open = open^
        self.hello = hello^
        self.tainted = tainted^
        self.whole = whole^

    def but_added(self, now: Seen) -> Bool:
        """Whether `now` is what this found but for jobs newly queued since:
        every change of the job tables counted since was a job queued, and the
        rest is the same."""
        var added = self.copy()
        added.tables = now.tables
        return added == now

    def __eq__(self, other: Self) -> Bool:
        return (
            self.tables == other.tables
            and self.reshaped == other.reshaped
            and self.engine == other.engine
            and open_hosts_eq(self.open, other.open)
            and _hosts_eq(self.hello, other.hello)
            and _hosts_eq(self.tainted, other.tainted)
            and _same(self.whole, other.whole)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Applied(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What bringing the job tables up to date changed (`Tables.apply`)."""

    var added: Bool
    """A job not queued in them before is queued now."""
    var reshaped: Bool
    """Something else changed: a queued job changed (other than in its queue
    status) or went, an allocation, a mark or a cordon changed."""

    def __init__(out self):
        """Nothing changed."""
        self.added = False
        self.reshaped = False

    def __eq__(self, other: Self) -> Bool:
        return self.added == other.added and self.reshaped == other.reshaped

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the two flags."""
        writer.write("Applied { added: ", self.added, ", reshaped: ", self.reshaped, " }")


def noted_only(was: JobRecord, now: JobRecord) -> Bool:
    """Whether the queued job's record `now` is `was` but for its queue status:
    what a pass writes on a job it did not place (`JobStore.note_queue`), which
    no placement reads."""
    var unnoted = was.copy()
    unnoted.queue = now.queue.copy()
    return unnoted == now


def cordons_from(cordons: JobMap[HostId, Cordon[UInt64]], now: Timestamp) -> OrderedMap[HostId, Timestamp]:
    """When each of `cordons` lapses, each with the time it had left at `now`."""
    var out = OrderedMap[HostId, Timestamp]()
    for i in range(len(cordons)):
        out.insert(cordons.key_at(i), now.plus(cordons.value_at(i).until))
    return out^


def _marks_eq(a: List[MarkRecord], b: List[MarkRecord]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct Tables(Copyable, Movable):
    """The job tables as one pass read them."""

    var live: List[AllocationRecord]
    """Every live allocation (`JobStore.live_allocations`), in job id order."""
    var queued: List[JobRecord]
    """Every queued job, in queue order (`JobStore.queued`)."""
    var marks: List[MarkRecord]
    """Every mark (`JobStore.marks`)."""
    var cordons: OrderedMap[HostId, Timestamp]
    """When each cordon the job store holds lapses, on the placer's clock: the
    time it had left when the tables were read, from then (`JobStore.cordons`).
    A cordon lapses by the clock with no write, so a pass judges each against
    its own time."""

    def __init__(out self):
        """Empty tables."""
        self.live = List[AllocationRecord]()
        self.queued = List[JobRecord]()
        self.marks = List[MarkRecord]()
        self.cordons = OrderedMap[HostId, Timestamp]()

    def apply(
        mut self,
        changes: TableChanges,
        var marks: Optional[List[MarkRecord]],
        var cordons: Optional[OrderedMap[HostId, Timestamp]],
    ) -> Applied:
        """Brings the tables up to date with `changes`, which the store's feed
        told since they were read, and with `marks` and `cordons` read again
        when the feed said one of theirs changed: each job and allocation told
        takes the place of its earlier record, in queue order and in job id
        order, or goes. Whether what they hold changed, and whether it changed
        other than by jobs newly queued (`Applied`). A queued job whose record
        changed in its queue status alone changes nothing a pass places by: it
        is kept, and not counted."""
        var was = OrderedMap[JobId, JobRecord]()
        var rest = List[JobRecord]()
        for job in self.queued:
            if changes.queued.contains(job.id):
                was.insert(job.id.copy(), job.copy())
            else:
                rest.append(job.copy())
        self.queued = rest^
        var applied = Applied()
        for i in range(len(changes.queued)):
            var id = changes.queued.key_at(i)
            var record = changes.queued.value_at(i)
            var before = was.get(id)
            var had = _present(before)
            var has = _present(record)
            if not had and has:
                applied.added = True
            elif had != has:
                applied.reshaped = True
            elif had and not noted_only(before.value(), record.value()):
                applied.reshaped = True
            if record:
                var at = _queue_point(self.queued, record.value())
                self.queued.insert(at, record.take())
        var held = OrderedMap[JobId, AllocationRecord]()
        var live = List[AllocationRecord]()
        for allocation in self.live:
            if changes.live.contains(allocation.job):
                held.insert(allocation.job.copy(), allocation.copy())
            else:
                live.append(allocation.copy())
        self.live = live^
        for i in range(len(changes.live)):
            var id = changes.live.key_at(i)
            var allocation = changes.live.value_at(i)
            if not _same(held.get(id), allocation):
                applied.reshaped = True
            if allocation:
                var at = _live_point(self.live, allocation.value())
                self.live.insert(at, allocation.take())
        if marks:
            var read = marks.take()
            if not _marks_eq(self.marks, read):
                applied.reshaped = True
            self.marks = read^
        # A cordon's lapse is read as the time it had left, so two reads never
        # hold the same times: one read again counts as a change.
        if cordons:
            applied.reshaped = True
            self.cordons = cordons.take()
        return applied


def _queue_point(queued: List[JobRecord], record: JobRecord) -> Int:
    """The first index of `queued` whose job does not go before `record` in the
    queue's order (`partition_point`)."""
    var lo = 0
    var hi = len(queued)
    while lo < hi:
        var mid = (lo + hi) // 2
        if queue_order(queued[mid], record) < 0:
            lo = mid + 1
        else:
            hi = mid
    return lo


def _live_point(live: List[AllocationRecord], allocation: AllocationRecord) -> Int:
    """The first index of `live` whose job is not before `allocation`'s."""
    var lo = 0
    var hi = len(live)
    while lo < hi:
        var mid = (lo + hi) // 2
        if live[mid].job < allocation.job:
            lo = mid + 1
        else:
            hi = mid
    return lo


struct Kept(Copyable, Movable):
    """The job tables a pass read, with where the job store's writes stood
    before the read."""

    var at: Written
    """Where the job store's writes stood before the read, or after the last job
    a submit recorded and added to them."""
    var head: Optional[Revision]
    """The store's head the tables follow: every commit at or below it is in
    them, so the changes after it bring them up to date
    (`JobStore.table_changes`); nothing for a store that tells no head, whose
    tables are read in full after each write."""
    var tables: ArcPointer[Tables]
    """The tables, shared with a pass that holds them."""
    var added: Bool
    """Whether a job a submit recorded was added since a pass last took them."""

    def __init__(out self, var at: Written, head: Optional[Revision], var tables: Tables, added: Bool):
        """Tables read at `at`."""
        self.at = at^
        self.head = head
        self.tables = ArcPointer[Tables](tables^)
        self.added = added

    def make_mut(mut self):
        """Puts an own copy of the tables in place of the shared ones, so a
        change reaches no pass that holds the old handle."""
        self.tables = ArcPointer[Tables](self.tables[].copy())


struct _Flag(Movable):
    var failed: Bool

    def __init__(out self):
        self.failed = False


struct Watched[M: PassMetrics](PassMetrics, Copyable, Movable):
    """The `PassMetrics` of a pass, passed on, with whether a write of the pass
    failed."""

    var metrics: Self.M
    """The metrics wrapped."""
    var _flag: ArcPointer[_Flag]

    def __init__(out self, var metrics: Self.M):
        """Wraps `metrics`, with no write failed."""
        self.metrics = metrics^
        self._flag = ArcPointer[_Flag](_Flag())

    def failed(self) -> Bool:
        """Whether a write of the pass failed."""
        return self._flag[].failed

    def job_placed(self, waited_ns: UInt64):
        """Passes the placement on."""
        self.metrics.job_placed(waited_ns)

    def job_placed_as(self, waited_ns: UInt64, class_: JobClass):
        """Passes the placement and its class on."""
        self.metrics.job_placed_as(waited_ns, class_)

    def store_write_failed(self):
        """Notes the failed write and passes it on."""
        self._flag[].failed = True
        self.metrics.store_write_failed()

    def jobs_examined(self, count: Int):
        """Passes the count on."""
        self.metrics.jobs_examined(count)

    def refused(self, host: HostId, reason: String):
        """Passes the refusal on."""
        self.metrics.refused(host, reason)

    def queue_status_written(self):
        """Passes the write on."""
        self.metrics.queue_status_written()

    def oldest_queued(self, oldest: OldestQueued):
        """Passes the oldest job on."""
        self.metrics.oldest_queued(oldest)


struct Noted(Copyable, Movable):
    """What a pass records on each queued job's queue status
    (`docs/design/queue-status.md`): the code each showed when the pass read it,
    and what pass 2 told of each since the last pass."""

    var codes: OrderedMap[JobId, QueueCode]
    """The code each job showed when the pass read it."""
    var outcomes: OrderedMap[JobId, List[Outcome]]
    """What pass 2 told of each job since the last pass."""
    var taken: OrderedMap[JobId, List[Outcome]]
    """What pass 2 told of each job whose notes were taken this pass, until its
    write lands."""

    def __init__(out self):
        """No code, nothing told."""
        self.codes = OrderedMap[JobId, QueueCode]()
        self.outcomes = OrderedMap[JobId, List[Outcome]]()
        self.taken = OrderedMap[JobId, List[Outcome]]()

    def notes(mut self, job: JobId, last: Optional[Outcome]) -> List[QueueNote]:
        """The notes of `job`: what pass 2 told of it, then `last`, the pass's
        own outcome."""
        var current = QueueCode.Unspecified
        var code = self.codes.get(job)
        if code:
            current = code.value()
        var told = List[Outcome]()
        var removed = self.outcomes.remove(job)
        if removed:
            told = removed.take()
        var all = told.copy()
        self.taken.insert(job.copy(), told^)
        if last:
            all.append(last.value().copy())
        return notes(current, all)

    def unwritten(mut self, job: JobId):
        """What pass 2 told of `job`, whose write with its notes did not land,
        given back: to this pass, for the job's queue status write after a
        placement that failed."""
        var told = List[Outcome]()
        var removed = self.taken.remove(job)
        if removed:
            told = removed.take()
        self.outcomes.insert(job.copy(), told^)

    def placed(mut self, job: JobId, host: HostId) -> List[QueueNote]:
        """The notes of `job`, placed on `host`, for its placement's commit."""
        return self.notes(job, Optional[Outcome](Outcome.Placed(host.copy())))

    def waiting(mut self, job: JobId, wait: Optional[Outcome]) -> List[QueueNote]:
        """The notes of the queued `job` the pass did not place, which waits as
        `wait` says (none for a job the pass does not walk)."""
        return self.notes(job, wait.copy())
