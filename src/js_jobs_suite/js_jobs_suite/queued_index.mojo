# =============================================================================
# queued_index.mojo: the checks of the queued entries (`keys.QUEUED`) between
# this build and an earlier one, and of the count of the job store's writes
# (`JobStore.written`).
#
# The port of crates/js-jobs/src/suite/queued_index.rs: its four checks
# (`a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open`,
# `a_queued_job_stays_under_the_active_space_an_earlier_build_reads`,
# `every_write_moves_the_written_mark_and_no_read_does`,
# `another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head`)
# and its `queue_of`, here `_queue_ids`.
#
# Differences from the Rust code:
# - `queue_of` answers the ids as text, and a list of ids is compared as a
#   list of text.
# - The race of the third check (a second writer rewrites the job row after the
#   call read it) is `Hook.put("job/wr-raced", row)`, as HOOKS.md maps
#   suite/queued_index.rs:175.
# - `JobStore::new(Arc::clone(&rig.store), RandomIds)` is
#   `JobStore[..].new(rig.store.copy(), RandomIds())` of the same type as the
#   rig's job store.
# - A `Result` that Rust compares with `is_err()` is the error the call
#   raised, compared with nothing.
# =============================================================================

from js_state import Cond, Outcome, Store, Txn
from js_state_conformance import Backend
from js_types import JobId

from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource, RandomIds
from js_jobs.states import EndReason, JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob
from js_jobs.store.written import Written

from .fixtures import exited, full_spec, host, job_id, share
from .harness import Rig, rig
from .hooks import Hook
from .interfere import Interfere
from .say import check, expect_eq, expect_ne
from .shared import Shared


def _queue_ids[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String) raises -> List[String]:
    """The ids of the queue `jobs` reads, in order."""
    try:
        var queued = jobs.queued()
        var ids = List[String]()
        for i in range(len(queued)):
            ids.append(queued[i].id.as_str())
        return ids^
    except e:
        raise Error(name + ": the queue reads: " + String(e))


def _commit[
    B: Backend
](r: Rig[B], name: String, var txn: Txn, why: String) raises:
    """Commits `txn` on the wrapped store, past the interference; it must
    commit (`.expect("reachable").expect(why)`)."""
    var inner = r.store[].inner()
    var outcome = Optional[Outcome]()
    try:
        outcome = Optional[Outcome](inner[].txn(txn^))
    except e:
        raise Error(name + ": reachable: " + String(e))
    if not outcome.value().is_ok():
        raise Error(name + ": " + why)


def _opened[
    B: Backend
](r: Rig[B], name: String) raises -> JobStore[
    Interfere[Shared[B.S]], RandomIds
]:
    """A job store opened over the rig's wrapped store."""
    try:
        return JobStore[Interfere[Shared[B.S]], RandomIds].new(
            r.store.copy(), RandomIds()
        )
    except e:
        raise Error(name + ": the job store opens: " + String(e))


def _entries_agree[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String) raises -> Bool:
    """Whether the index entries stored are the ones the rows call for."""
    try:
        return jobs.index_entries() == jobs.index_by_scan()
    except e:
        raise Error(name + ": reads: " + String(e))


def a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open[
    B: Backend
](backend: B) raises:
    """A store an earlier build wrote has no queued entries, and one an
    earlier build wrote to after this one may keep a queued entry of a job it
    placed or cancelled: a job store that opens it reads its whole queue, and
    none of the jobs that left it. Before the open, the queue is read through
    the entries alone, with each row judged: no queued job with no entry is
    found, and the job an entry still names, placed since, is left out."""
    var name = String(
        "a_store_an_earlier_build_wrote_reads_its_whole_queue_after_an_open"
    )
    var r = rig(backend)
    var first = r.queue("eb-first")
    r.tick()
    var second = r.queue("eb-second")
    r.tick()
    var left = r.queue("eb-left")
    # As an earlier build leaves the tables: the queued entries are gone, and
    # the job it placed after this build queued it keeps its queued entry.
    var earlier = Txn()
    earlier = earlier^.delete(
        "idx/job/queued/" + first.as_str(), Cond.any()
    )
    earlier = earlier^.delete(
        "idx/job/queued/" + second.as_str(), Cond.any()
    )
    _commit(r, name, earlier^, "unconditional deletes commit")
    try:
        _ = r.jobs.place(left, host("host-a"), share())
    except e:
        raise Error(name + ": a queued job is placed: " + String(e))
    _commit(
        r,
        name,
        Txn().put(
            "idx/job/queued/" + left.as_str(), List[UInt8](), Cond.any()
        ),
        "an unconditional put commits",
    )
    check(
        len(_queue_ids(r.jobs, name)) == 0,
        name,
        "before an open, a job with no queued entry was found, or a placed"
        " one read",
    )
    var opened = _opened(r, name)
    var want = List[String]()
    want.append(first.as_str())
    want.append(second.as_str())
    check(
        _queue_ids(opened, name) == want,
        name,
        "after an open, the queue is not every queued job in order",
    )
    check(
        _entries_agree(opened, name),
        name,
        "the open left the entries unlike the rows",
    )
    check(
        r.raw("idx/job/queued/" + left.as_str()) is None,
        name,
        "the open kept the queued entry of a placed job",
    )


def _entries_are[
    B: Backend
](
    r: Rig[B],
    name: String,
    id: JobId,
    label: String,
    active: Bool,
    queued: Bool,
    what: String,
) raises:
    """Checks that the entries agree with the rows, and that the job `id` has
    an active entry exactly when `active` and a queued entry exactly when
    `queued`."""
    var has_active = r.raw("idx/job/active/" + id.as_str()) is not None
    var has_queued = r.raw("idx/job/queued/" + id.as_str()) is not None
    check(
        _entries_agree(r.jobs, name),
        name,
        label + ": the entries are not the rows'",
    )
    check(has_active == active and has_queued == queued, name, what)


def a_queued_job_stays_under_the_active_space_an_earlier_build_reads[
    B: Backend
](backend: B) raises:
    """An earlier build reads the queue through the active entries and leaves a
    space it does not name as it is: a queued job this build writes is under
    the active space too, and each write that moves it on (placed, ended,
    cancelled while queued) moves both of its entries."""
    var name = String(
        "a_queued_job_stays_under_the_active_space_an_earlier_build_reads"
    )
    var r = rig(backend)
    var id = r.queue("ab-job")
    var cancelled_job = r.queue("ab-cancelled")
    _entries_are(r, name, id, "queued", True, True, "a queued job")
    try:
        _ = r.jobs.place(id, host("host-a"), share())
    except e:
        raise Error(name + ": placed: " + String(e))
    _entries_are(r, name, id, "placed", True, False, "a placed job")
    try:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        raise Error(name + ": starting: " + String(e))
    try:
        _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
    except e:
        raise Error(name + ": running: " + String(e))
    _entries_are(r, name, id, "running", True, False, "a running job")
    try:
        _ = r.jobs.end_job(id, exited(0))
    except e:
        raise Error(name + ": ended: " + String(e))
    _entries_are(r, name, id, "ended", False, False, "an ended job")
    try:
        _ = r.jobs.request_cancel(cancelled_job)
    except e:
        raise Error(name + ": cancelled: " + String(e))
    _entries_are(
        r,
        name,
        cancelled_job,
        "cancelled",
        False,
        False,
        "a job cancelled while queued",
    )


def _written[B: Backend](r: Rig[B], name: String) raises -> Written:
    """Where the writes of the rig's job store stand."""
    try:
        return r.jobs.written()
    except e:
        raise Error(name + ": reads: " + String(e))


def _moved[
    B: Backend
](r: Rig[B], name: String, mut last: Written, label: String) raises:
    """Checks that the mark moved since `last`, and takes it as the new
    `last`."""
    var now = _written(r, name)
    expect_ne(now, last, name, label + " did not move the mark")
    last = now^


def _transition_error[
    B: Backend
](
    r: Rig[B], id: JobId, expected: JobState, next: JobState
) -> Optional[JobStoreError]:
    """The error `transition` answers; nothing when it moves the job."""
    try:
        _ = r.jobs.transition(id, expected, next)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _place_error[
    B: Backend
](r: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error `place` on `host-a` answers; nothing when it places."""
    try:
        _ = r.jobs.place(id, host("host-a"), share())
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _reads[B: Backend](r: Rig[B], name: String, id: JobId) raises:
    """Reads the job, its allocation, the queue, the live allocations, the
    marks and what `host-a` books."""
    try:
        _ = r.jobs.get_job(id)
        _ = r.jobs.get_allocation(id)
        _ = r.jobs.queued()
        _ = r.jobs.live_allocations()
        _ = r.jobs.marks()
        _ = r.jobs.booked_on(host("host-a"))
    except e:
        raise Error(name + ": reads: " + String(e))


def every_write_moves_the_written_mark_and_no_read_does[
    B: Backend
](backend: B) raises:
    """Every write of the job store moves where its writes stand, whatever the
    store answered (a commit, a conflict, a failure), the index backfill's
    among them; no read does; and two job stores over the same store never
    read the same, so one's reading cannot stand for the other's tables."""
    var name = String("every_write_moves_the_written_mark_and_no_read_does")
    var r = rig(backend)
    var last = _written(r, name)
    var id = r.queue("wr-job")
    _moved(r, name, last, "an insert")
    try:
        _ = r.jobs.place(id, host("host-a"), share())
    except e:
        raise Error(name + ": placed: " + String(e))
    _moved(r, name, last, "a placement")
    check(
        _transition_error(r, id, JobState.Queued, JobState.Placed) is not None,
        name,
        "a move from a state the job left",
    )
    var unmoved = _written(r, name)
    try:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        raise Error(name + ": starting: " + String(e))
    expect_ne(_written(r, name), unmoved, name, "a transition")
    var before = _written(r, name)
    r.store[].fail_next()
    check(
        _transition_error(r, id, JobState.Starting, JobState.Running)
        is not None,
        name,
        "the commit was to fail",
    )
    expect_ne(_written(r, name), before, name, "a failed commit")
    try:
        _ = r.jobs.transition(id, JobState.Starting, JobState.Running)
    except e:
        raise Error(name + ": running: " + String(e))
    try:
        _ = r.jobs.end_job(id, exited(0))
    except e:
        raise Error(name + ": ended: " + String(e))
    try:
        _ = r.jobs.free(id, EndReason.Exited)
    except e:
        raise Error(name + ": freed: " + String(e))
    # A second writer rewrites the job row after the call read it: the commit
    # conflicts.
    var raced = r.queue("wr-raced")
    var row = r.raw("job/wr-raced").value().value.copy()
    r.store[].before_next(Hook.put("job/wr-raced", row^))
    before = _written(r, name)
    check(
        _place_error(r, raced) is not None,
        name,
        "a placement over a changed row was not stale",
    )
    expect_ne(_written(r, name), before, name, "a conflicted commit")
    # An entry the tables do not call for, put past the job store: the
    # backfill deletes it.
    _commit(
        r,
        name,
        Txn().put("idx/job/queued/wr-gone", List[UInt8](), Cond.any()),
        "an unconditional put commits",
    )
    before = _written(r, name)
    var removed = 0
    try:
        removed = r.jobs.backfill_indexes().removed
    except e:
        raise Error(name + ": the backfill runs: " + String(e))
    expect_eq(removed, 1, name, "the backfill left the stray entry")
    expect_ne(_written(r, name), before, name, "a backfill that wrote")
    var read_ = _written(r, name)
    _reads(r, name, id)
    expect_eq(_written(r, name), read_, name, "a read moved the mark")
    var other = _opened(r, name)
    var fresh = _opened(r, name)
    expect_ne(
        _stores_written(other, name),
        _stores_written(fresh, name),
        name,
        "two job stores read the same",
    )


def _stores_written[
    S: Store, I: IdSource
](jobs: JobStore[S, I], name: String) raises -> Written:
    """Where the writes of `jobs` stand."""
    try:
        return jobs.written()
    except e:
        raise Error(name + ": reads: " + String(e))


def another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head[
    B: Backend
](backend: B) raises:
    """A write by another job store over the same store moves where the first
    one's writes stand, as far as the store tells its head, so a caller that
    cached what it read from the first sees the other server's change; a store
    that tells no head (one only this process writes) leaves the mark where it
    was. A read by the other moves nothing."""
    var name = String(
        "another_job_stores_write_moves_the_written_mark_where_the_store_tells_its_head"
    )
    var r = rig(backend)
    var other = r.other()
    var tells_head = False
    try:
        tells_head = r.store[].head() is not None
    except e:
        raise Error(name + ": reads: " + String(e))
    var before = _written(r, name)
    try:
        _ = other.queued()
    except e:
        raise Error(name + ": reads: " + String(e))
    expect_eq(
        _written(r, name),
        before,
        name,
        "another job store's read moved the mark",
    )
    try:
        _ = other.insert_queued(
            NewJob(
                id=Optional[JobId](job_id("wr-other")),
                spec=full_spec(),
                priority=0,
                client=None,
            )
        )
    except e:
        raise Error(name + ": another job store records a job: " + String(e))
    var after = _written(r, name)
    expect_eq(
        after != before,
        tells_head,
        name,
        "another job store's write and the store's head disagree on the mark",
    )
