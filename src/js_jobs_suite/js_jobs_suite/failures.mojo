# =============================================================================
# failures.mojo: a failed read, and the schema row raced or unreadable at open:
# each answers the store's error and writes nothing.
#
# The port of crates/js-jobs/src/suite/failures.rs.
#
# Differences from the Rust code:
# - Rust's table of boxed closures (`Operation`) is the function `_operate`,
#   which runs the operation the table's index names; the names and the read
#   counts are two lists in the same order.
# - The second check wraps the backend's store in a bare `Interfere` (no
#   `Shared` slot, as a restart is not made), and the racing schema write is
#   `Hook.put`.
# - `fail_read_after(usize::MAX)` is `fail_read_after(Int.MAX)`.
# - The job store's `Result<u32, JobStoreError>` of the open is a pair of
#   optionals, the version it read and the error it answered.
# - A `Duration` is `UInt64` nanoseconds.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.keys import SCHEMA
from js_jobs.record import Booked
from js_jobs._ordered import OrderedMap
from js_jobs.states import EndReason, Exclusion, JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob, NoRows
from js_jobs.store.whole import Placement
from js_jobs.store.whole_prepare import FailedPrepare
from js_state import ResumeToken, StoreTime, Versioned
from js_state_conformance import Backend
from js_types import HostId, JobId

from .common_marks import now
from .common_whole import injected
from .fixtures import exited, full_spec, host, job_id, share, whole_host_spec
from .harness import Rig, rig as make_rig
from .hooks import Hook
from .interfere import Interfere
from .say import check, expect_opt_eq
from .shared import Shared

comptime _OPERATIONS = 17


def _what(which: Int) -> String:
    """The name of operation `which`, as the table of Rust names it."""
    if which == 0:
        return "an insert"
    if which == 1:
        return "a placement"
    if which == 2:
        return "a move"
    if which == 3:
        return "an end"
    if which == 4:
        return "a requeue"
    if which == 5:
        return "a cancel"
    if which == 6:
        return "a placement that drops a mark"
    if which == 7:
        return "a failed prepare"
    if which == 8:
        return "a restart of a prepare"
    if which == 9:
        return "a release"
    if which == 10:
        return "a free"
    if which == 11:
        return "a job read"
    if which == 12:
        return "an allocation read"
    if which == 13:
        return "a list"
    if which == 14:
        return "a filtered list"
    if which == 15:
        return "a sum of bookings"
    return "an open"


def _reads(which: Int) -> Int:
    """How many reads operation `which` makes before it commits."""
    if which == 0 or which == 2 or which >= 10:
        return 1
    if which == 5 or which == 6 or which == 7:
        return 3
    return 2


def _operate[
    B: Backend
](
    rig: Rig[B],
    which: Int,
    queued: JobId,
    placed: JobId,
    running: JobId,
    cancelling: JobId,
    whole: JobId,
    deadline: StoreTime,
) raises JobStoreError:
    """Runs operation `which` of the table, its answer dropped."""
    if which == 0:
        _ = rig.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](job_id("fr-new")),
                spec=full_spec(),
                priority=0,
                client=None,
            )
        )
    elif which == 1:
        _ = rig.jobs.place(queued, host("host-a"), share())
    elif which == 2:
        _ = rig.jobs.transition(placed, JobState.Placed, JobState.Starting)
    elif which == 3:
        _ = rig.jobs.end_job(running, exited(1))
    elif which == 4:
        _ = rig.jobs.requeue_failed_prepare(whole)
    elif which == 5:
        _ = rig.jobs.request_cancel(queued)
    elif which == 6:
        _ = rig.jobs.place_with(
            queued, host("host-a"), share(), Placement()
        )
    elif which == 7:
        var failed = FailedPrepare(
            1, OrderedMap[HostId, Exclusion](), False, None
        )
        var beside = NoRows()
        _ = rig.jobs.fail_prepare_with(whole, failed, beside)
    elif which == 8:
        _ = rig.jobs.restart_prepare(whole, deadline)
    elif which == 9:
        _ = rig.jobs.mark_releasing(cancelling)
    elif which == 10:
        _ = rig.jobs.free(running, EndReason.Exited)
    elif which == 11:
        _ = rig.jobs.get_job(queued)
    elif which == 12:
        _ = rig.jobs.get_allocation(placed)
    elif which == 13:
        _ = rig.jobs.list_jobs(
            Optional[JobState](), Optional[ResumeToken](), 1
        )
    elif which == 14:
        _ = rig.jobs.list_jobs(
            Optional[JobState](JobState.Queued), Optional[ResumeToken](), 1
        )
    elif which == 15:
        _ = rig.jobs.booked_on(host("host-a"))
    else:
        _ = JobStore[Interfere[Shared[B.S]], RandomIds].new(
            rig.store.copy(), RandomIds()
        )


def a_failed_read_changes_nothing[B: Backend](backend: B) raises:
    """Every operation, with each of its reads failing in turn: it answers the
    store's error, and every row and the commit counters read back as before,
    so nothing was written after a failed read (the second read of a two-row
    operation included). Catches an operation that writes on after a read of
    its own failed."""
    var name = String("a_failed_read_changes_nothing")
    var rig = make_rig(backend)
    var queued = rig.queue("fr-queued")
    var placed = rig.placed("fr-placed")
    var running = rig.running("fr-running")
    var cancelling = rig.running("fr-cancelling")
    try:
        _ = rig.jobs.request_cancel(cancelling)
    except e:
        raise Error("an intent: " + String(e))
    var whole = rig.queue_spec("fr-whole", whole_host_spec())
    try:
        _ = rig.jobs.place(whole, host("host-w"), Booked.whole_host())
    except e:
        raise Error("placed: " + String(e))
    rig.tick()
    var deadline = now(rig)

    for which in range(_OPERATIONS):
        for read_ in range(_reads(which)):
            var before = rig.snapshot()
            rig.store[].fail_read_after(read_)
            var answered = Optional[JobStoreError]()
            try:
                _operate(
                    rig,
                    which,
                    queued,
                    placed,
                    running,
                    cancelling,
                    whole,
                    deadline,
                )
            except e:
                answered = Optional[JobStoreError](e.copy())
            expect_opt_eq(
                answered,
                Optional[JobStoreError](injected()),
                name,
                _what(which)
                + " with read "
                + String(read_)
                + " failing answered otherwise",
            )
            check(
                rig.snapshot() == before,
                name,
                _what(which)
                + " with read "
                + String(read_)
                + " failing changed the store",
            )


def opening_after_another_store_wrote_the_schema_reads_its_row[
    B: Backend
](backend: B) raises:
    """A store that writes the schema row between this one's read and its
    commit is the one whose version is read; a failed read after that lost
    commit is the store's error, and the only schema row is the other store's.
    Catches an open that keeps its own schema version after losing the race,
    and one that writes over the other store's row."""
    var name = String(
        "opening_after_another_store_wrote_the_schema_reads_its_row"
    )
    var seven = List[UInt8]()
    seven.append(0)
    seven.append(0)
    seven.append(0)
    seven.append(7)
    for turn in range(2):
        var fail_the_readback = turn == 1
        var store = ArcPointer[Interfere[B.S]](
            Interfere[B.S](backend.open(ManualClock()))
        )
        store[].before_next(Hook.put(String(SCHEMA), seven.copy()))
        # The open's reads before its commit pass: the schema row, and one
        # key of each of the job, allocation and index tables (whether the
        # store holds a row to pass over); its next, after the lost commit,
        # fails or not.
        if fail_the_readback:
            store[].fail_read_after(4)
        else:
            store[].fail_read_after(Int.MAX)
        var version = Optional[UInt32]()
        var answered = Optional[JobStoreError]()
        try:
            var jobs = JobStore[Interfere[B.S], RandomIds].new(
                store.copy(), RandomIds()
            )
            version = Optional[UInt32](jobs.stored_schema())
        except e:
            answered = Optional[JobStoreError](e.copy())
        var what = String(
            "the open did not read the other store's schema row"
        )
        if fail_the_readback:
            expect_opt_eq(
                answered, Optional[JobStoreError](injected()), name, what
            )
            check(version is None, name, what)
        else:
            check(answered is None, name, what + " (it answered an error)")
            check(
                version is not None and version.value() == 7,
                name,
                what,
            )
        var row: Optional[Versioned]
        try:
            row = store[].get(String(SCHEMA))
        except e:
            raise Error("reads: " + String(e))
        check(
            row is not None and row.value().value == seven,
            name,
            "the open wrote over the other store's schema row",
        )
