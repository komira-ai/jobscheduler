# =============================================================================
# test_store_table_changes.mojo: the changes of the tables a pass over the
# queued jobs reads, read from the store's feed (`table_changes`): applied to
# the tables as they were read at a revision, they give the tables a read gives
# now; and the boundaries where the feed cannot tell, which answer nothing, and
# the rows that cannot be read, which fail as a read of the tables fails.
#
# The ported tests of crates/js-jobs/src/store/table_changes_tests.rs, under
# their Rust names, on a `_Core` over the in-memory fake (and, for the store
# that tells no head, over SQLite).
#
# Differences from the Rust code:
#   - The job store is a `_Core`, and each `JobStore` method the Rust test
#     calls is the free function of its topic module (`insert_queued`, `place`,
#     `request_cancel`, `free`, `claim_duty`, `put_mark`, `cordon_host`,
#     `queued`, `live_allocations`, `table_changes`).
#   - `Read.with` keeps the jobs in an `OrderedMap` and sorts the queued ones
#     by `queue_order`, as Rust's `BTreeMap` and `sort_by` do.
#   - The scratch directory of the SQLite store is `mkdtemp`.
# =============================================================================

from std.memory import ArcPointer
from std.tempfile import mkdtemp
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, Revision, Store, Txn
from js_state.sqlite import Options, SqliteStore
from js_types import HostId, JobId
from js_types.cordon import Asker

from js_jobs import keys
from js_jobs._ordered import OrderedMap
from js_jobs.codec.core import FORMAT
from js_jobs.codec.fixtures import (
    LATER_FORMAT,
    allocation,
    full_job,
    full_spec,
    shape,
    whole_host_spec,
)
from js_jobs.codec.job_row import encode_job
from js_jobs.ids import RandomIds
from js_jobs.record import JobSpec
from js_jobs.record_rows import AllocationRecord, JobRecord, MarkRecord
from js_jobs.states import EndReason
from js_jobs.store.core import MOST_TABLE_CHANGES, SCHEMA_VERSION, _Core
from js_jobs.store.cordons import cordon_host
from js_jobs.store.duties import claim_duty
from js_jobs.store.jobs import NewJob, get_job
from js_jobs.store.jobs_insert import insert_queued
from js_jobs.store.jobs_moves import free, place, request_cancel
from js_jobs.store.marks import put_mark
from js_jobs.store.queue import live_allocations, queue_order, queued
from js_jobs.store.table_changes import TableChanges, feed_head, table_changes

comptime Core = _Core[Fake, RandomIds]
comptime SECOND: UInt64 = 1_000_000_000


def _opened(clock: ManualClock) -> Core:
    """A core over the in-memory fake, which tells its head, on `clock`."""
    var fake = ArcPointer[Fake](Fake.with_flaw(clock, Flaw.NONE))
    return Core(fake^, RandomIds(), SCHEMA_VERSION)


def _id(text: String) raises -> JobId:
    return JobId.parse(text)


def _host(name: String) raises -> HostId:
    return HostId.new(name)


def _queue_spec(core: Core, name: String, var spec: JobSpec) raises -> JobId:
    """Records the queued job `name` with `spec`."""
    var new = NewJob(
        id=Optional[JobId](_id(name)),
        spec=spec^,
        priority=0,
        client=None,
    )
    return insert_queued(core, new).record.id.copy()


def _queue(core: Core, name: String) raises -> JobId:
    """Records the queued job `name`."""
    return _queue_spec(core, name, full_spec())


def _head(core: Core) raises -> Revision:
    """The head of the core's store, which the fake always tells."""
    var head = feed_head(core)
    assert_true(Bool(head), "the fake tells its head")
    return head.value()


def _told(core: Core, after: Revision) raises -> TableChanges:
    """The changes after `after`, which the feed can tell."""
    var changes = table_changes(core, after)
    assert_true(Bool(changes), "the feed tells the changes")
    return changes.value().copy()


def _commit(core: Core, var txn: Txn) raises:
    """Commits `txn` on the core's store."""
    var outcome = core.store[].txn(txn^)
    assert_true(outcome.is_ok(), "no conflict")


struct _Read(Copyable, Movable):
    """The queued jobs and the live allocations as read at one time."""

    var queued: List[JobRecord]
    var live: List[AllocationRecord]

    def __init__(
        out self, var queued: List[JobRecord], var live: List[AllocationRecord]
    ):
        self.queued = queued^
        self.live = live^

    def __eq__(self, other: Self) -> Bool:
        return self.queued == other.queued and self.live == other.live


def _read_now(core: Core) raises -> _Read:
    return _Read(queued(core), live_allocations(core))


def _sorted_by_queue_order(var jobs: List[JobRecord]) -> List[JobRecord]:
    """`jobs` in queue order (an insertion sort: the lists are short)."""
    for i in range(1, len(jobs)):
        var at = i
        while at > 0 and queue_order(jobs[at], jobs[at - 1]) < 0:
            var held = jobs[at].copy()
            jobs[at] = jobs[at - 1].copy()
            jobs[at - 1] = held^
            at -= 1
    return jobs^


def _with(before: _Read, changes: TableChanges) -> _Read:
    """`before` with `changes` applied, as a reader of the tables applies them:
    each job and allocation told replaces its earlier record, or takes it
    out."""
    var queued_jobs = OrderedMap[JobId, JobRecord]()
    for i in range(len(before.queued)):
        _ = queued_jobs.insert(before.queued[i].id.copy(), before.queued[i].copy())
    for i in range(len(changes.queued)):
        var job = changes.queued.key_at(i)
        _ = queued_jobs.remove(job)
        var record = changes.queued.value_at(i)
        if record:
            _ = queued_jobs.insert(job^, record.value().copy())
    var live = OrderedMap[JobId, AllocationRecord]()
    for i in range(len(before.live)):
        _ = live.insert(before.live[i].job.copy(), before.live[i].copy())
    for i in range(len(changes.live)):
        var job = changes.live.key_at(i)
        _ = live.remove(job)
        var allocation = changes.live.value_at(i)
        if allocation:
            _ = live.insert(job^, allocation.value().copy())
    return _Read(_sorted_by_queue_order(queued_jobs.values()), live.values())


def test_the_changes_after_a_read_bring_it_to_the_tables_as_they_stand() raises:
    """Tables read just after a head was taken, brought up to date with the
    changes after it, are the tables a read gives now, through submits, a
    placement, a cancel, a free and a deleted job row; and only the jobs and
    allocations whose rows changed are told, the queued job no write touched
    among none of them. Catches changes that miss a job that left the queue (a
    pass would place it again), one that entered it, or a freed allocation (a
    pass would hold its room)."""
    var clock = ManualClock()
    var core = _opened(clock)
    var still = _queue(core, "still")
    var placed = _queue(core, "placed")
    var freed = _queue(core, "freed")
    _ = place(core, freed, _host("host-a"), shape())
    var after = _head(core)
    var read = _read_now(core)

    var fresh = _queue(core, "fresh")
    var cancelled = _queue(core, "cancelled")
    _ = request_cancel(core, cancelled)
    _ = place(core, placed, _host("host-b"), shape())
    _ = free(core, freed, EndReason.Exited)
    var gone = _queue(core, "gone")
    _commit(core, Txn().delete(keys.job(gone), Cond.any()))

    var changes = _told(core, after)
    assert_true(_with(read, changes) == _read_now(core))
    assert_true(changes.head == _head(core), "the feed was read to the head")
    var told = List[JobId]()
    told.append(cancelled.copy())
    told.append(fresh.copy())
    told.append(gone.copy())
    told.append(placed.copy())
    for i in range(len(told)):
        assert_true(changes.queued.contains(told[i]), told[i].as_str() + " is not told")
    assert_false(changes.queued.contains(still), "no write touched it")
    var queued_now = List[JobId]()
    for i in range(len(changes.queued)):
        if changes.queued.value_at(i):
            queued_now.append(changes.queued.key_at(i))
    assert_equal(len(queued_now), 1, "only the fresh job is queued")
    assert_true(queued_now[0] == fresh)
    var freed_told = changes.live.get(freed)
    assert_true(Bool(freed_told), "the free is told")
    assert_false(Bool(freed_told.value()), "the free is told as not live")
    var placed_told = changes.live.get(placed)
    assert_true(Bool(placed_told) and Bool(placed_told.value()), "the placement is told live")
    assert_false(changes.marks)
    assert_false(changes.cordons)


def test_marks_and_cordons_are_told_and_other_rows_are_passed_over() raises:
    """A mark written or a cordon placed is told, each by itself, and one that
    lapses with the store's clock is told too; and rows of no table a pass
    reads (a node row, a duty's row) are passed over: the answer tells nothing
    changed, read to the head. Catches a pass that keeps a mark or a cordon
    past its change, and one that reads the tables again for every heartbeat's
    node row."""
    var clock = ManualClock()
    var core = _opened(clock)
    var after = _head(core)
    _commit(core, Txn().put(keys.node(_host("host-a")), String("row"), Cond.any()))
    _ = claim_duty(core, "job-pass", 5 * SECOND)
    var quiet = _told(core, after)
    assert_true(quiet == TableChanges(_head(core)))
    assert_true(_told(core, quiet.head) == quiet, "nothing after the head itself")

    var whole = _queue_spec(core, "whole", whole_host_spec())
    after = _head(core)
    var at = core.store[].now()
    _ = put_mark(core, MarkRecord.new(whole^, _host("host-a"), at, at))
    var marked = _told(core, after)
    assert_true(marked.marks)
    assert_false(marked.cordons)

    after = _head(core)
    var lease = 60 * SECOND
    _ = cordon_host(core, _host("host-b"), lease, Asker.Unnamed())
    var cordoned = _told(core, after)
    assert_false(cordoned.marks)
    assert_true(cordoned.cordons)

    after = _head(core)
    clock.advance_ns(lease + SECOND)
    _ = core.store[].reap_expired()
    var lapsed = _told(core, after)
    assert_false(lapsed.marks)
    assert_true(lapsed.cordons)


def _headless() raises -> _Core[SqliteStore[ManualClock], RandomIds]:
    """A core over a SQLite store, which tells no head."""
    var dir = mkdtemp()
    try:
        var store = SqliteStore[ManualClock].open(
            dir + "/state.db", ManualClock(), Options.default()
        )
        return _Core[SqliteStore[ManualClock], RandomIds](
            ArcPointer[SqliteStore[ManualClock]](store^),
            RandomIds(),
            SCHEMA_VERSION,
        )
    except e:
        raise Error(String(e))


def test_the_changes_are_not_told_where_the_feed_cannot_tell_them() raises:
    """The boundaries where the feed cannot tell, each answering nothing, so the
    tables are read in full: a store that tells no head; a feed trimmed past the
    revision asked after; more than `MOST_TABLE_CHANGES` rows since; an entry
    of the rows this build cannot read; and a job or allocation key that names
    no job. Catches changes that pass over what they cannot judge, leaving
    tables that differ from the store's."""
    var headless = _headless()
    assert_false(Bool(feed_head(headless)), "no head")
    assert_false(Bool(table_changes(headless, Revision.ZERO)), "no head")

    var clock = ManualClock()
    var core = _opened(clock)
    _ = _queue(core, "early")
    var early = _head(core)
    _ = _queue(core, "late")
    _ = core.store[].trim_feed(_head(core))
    assert_false(Bool(table_changes(core, early)), "trimmed past it")

    var after = _head(core)
    var many = Txn()
    for n in range(MOST_TABLE_CHANGES + 1):
        many = many^.put("test/" + String(n), String("1"), Cond.any())
    _commit(core, many^)
    assert_false(Bool(table_changes(core, after)), "too many rows")

    var keys_unreadable = List[String]()
    keys_unreadable.append(String(keys.UNREAD_JOB) + "x")
    keys_unreadable.append(String(keys.UNREAD_ALLOCATION) + "x")
    keys_unreadable.append(String(keys.JOB) + "not/an-id")
    keys_unreadable.append(String(keys.ALLOCATION) + "not/an-id")
    for i in range(len(keys_unreadable)):
        var before = _head(core)
        _commit(core, Txn().put(keys_unreadable[i].copy(), String("1"), Cond.any()))
        assert_false(Bool(table_changes(core, before)), keys_unreadable[i])


def test_a_feed_short_of_the_head_is_read_on_by_the_next_call() raises:
    """A feed that stops short of the store's head (a commit below it still to
    land) is read as far as it goes, and the next call, after the head the first
    answered, reads on and tells what came after. Catches a call that answers
    the store's head while a row below it is still to come, which would never be
    told."""
    var clock = ManualClock()
    var core = _opened(clock)
    var after = _head(core)
    var pending = core.store[].prepare(
        Txn().put("test/pending", String("1"), Cond.any())
    )
    var later = _queue(core, "later")
    var short = _told(core, after)
    assert_true(short.head == after, "nothing above the pending commit is read")
    assert_equal(len(short.queued), 0)
    assert_true(core.store[].finish(pending^).is_ok(), "commits")
    var on = _told(core, short.head)
    var told = on.queued.get(later)
    assert_true(Bool(told) and Bool(told.value()), "the job is told queued")
    assert_true(on.head == _head(core))


def _put_then_changes(
    core: Core, key: String, var value: List[UInt8]
) raises -> Optional[TableChanges]:
    """Commits a put of `value` under `key` and answers the changes after the
    head just before it."""
    var after = _head(core)
    _commit(core, Txn().put(key.copy(), value^, Cond.any()))
    return table_changes(core, after)


def test_the_rows_are_judged_as_a_read_of_the_tables_judges_them() raises:
    """The rows the feed gives are judged as a read of the tables judges them,
    or not at all: a job row a later build wrote is told as not queued (a read
    leaves it out), and a job row that does not parse or that holds another job,
    or an allocation row a later build wrote or that does not parse, makes the
    answer empty, so the tables are read in full, which fails only if it reads
    that row; a deleted allocation row is told as not live. Catches changes that
    place a job a read would leave out, that pass over an allocation that cannot
    be counted (a pass would take its room as free), and a pass failed by a row
    no read of the tables would read."""
    var clock = ManualClock()
    var core = _opened(clock)
    var later = _id("later")
    var newer = _put_then_changes(core, keys.job(later), [LATER_FORMAT])
    assert_true(Bool(newer), "the feed tells it")
    var newer_job = newer.value().queued.get(later)
    assert_true(Bool(newer_job), "the row is told")
    assert_false(Bool(newer_job.value()), "a later build's row")

    var other_id = _queue(core, "other")
    var other = get_job(core, other_id)
    assert_true(Bool(other))
    var allocation = keys.allocation(_id("allocated"))
    assert_false(Bool(_put_then_changes(core, keys.job(_id("broken")), [FORMAT, UInt8(0)])), "broken")
    assert_false(
        Bool(
            _put_then_changes(
                core, keys.job(_id("elsewhere")), encode_job(other.value())
            )
        ),
        "elsewhere",
    )
    assert_false(Bool(_put_then_changes(core, allocation, [LATER_FORMAT])), "newer allocation")
    assert_false(Bool(_put_then_changes(core, allocation, [FORMAT, UInt8(0)])), "broken allocation")

    var after = _head(core)
    _commit(core, Txn().delete(allocation.copy(), Cond.any()))
    var deleted = _told(core, after)
    var gone = deleted.live.get(_id("allocated"))
    assert_true(Bool(gone), "the delete is told")
    assert_false(Bool(gone.value()), "a deleted allocation row is not live")


def test_changes_are_equal_only_when_every_part_is() raises:
    """Two answers are equal when their head, flags and entries (keys, order and
    values) all are, and differ when any one does. Catches an equality that
    leaves a part out, which would let a check pass on an answer that tells
    the wrong jobs."""
    var base = TableChanges(Revision(5))
    assert_true(base == TableChanges(Revision(5)))
    assert_false(base == TableChanges(Revision(6)))
    var marked = TableChanges(Revision(5))
    marked.marks = True
    assert_false(base == marked)
    var cordoned = TableChanges(Revision(5))
    cordoned.cordons = True
    assert_false(base == cordoned)

    var a = _id("job-a")
    var b = _id("job-b")
    var gone_a = TableChanges(Revision(5))
    _ = gone_a.queued.insert(a.copy(), Optional[JobRecord]())
    assert_false(base == gone_a)
    assert_true(gone_a == gone_a.copy())
    var gone_b = TableChanges(Revision(5))
    _ = gone_b.queued.insert(b.copy(), Optional[JobRecord]())
    assert_false(gone_a == gone_b)
    var queued_a = TableChanges(Revision(5))
    _ = queued_a.queued.insert(a.copy(), Optional[JobRecord](full_job()))
    assert_false(gone_a == queued_a)

    var freed_a = TableChanges(Revision(5))
    _ = freed_a.live.insert(a.copy(), Optional[AllocationRecord]())
    assert_false(base == freed_a)
    assert_true(freed_a == freed_a.copy())
    var freed_b = TableChanges(Revision(5))
    _ = freed_b.live.insert(b.copy(), Optional[AllocationRecord]())
    assert_false(freed_a == freed_b)
    var live_a = TableChanges(Revision(5))
    _ = live_a.live.insert(a.copy(), Optional[AllocationRecord](allocation(shape())))
    assert_false(freed_a == live_a)


def main() raises:
    test_the_changes_after_a_read_bring_it_to_the_tables_as_they_stand()
    test_marks_and_cordons_are_told_and_other_rows_are_passed_over()
    test_the_changes_are_not_told_where_the_feed_cannot_tell_them()
    test_changes_are_equal_only_when_every_part_is()
    test_a_feed_short_of_the_head_is_read_on_by_the_next_call()
    test_the_rows_are_judged_as_a_read_of_the_tables_judges_them()
    print("test_store_table_changes.mojo: PASS")
