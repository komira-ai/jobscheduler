# =============================================================================
# test_store_status.mojo: the queue status a store write applies:
# `note_queue` on a queued job, and the notes a placement and a requeue carry
# into their own transactions.
#
# The port of crates/js-jobs/src/store/status_tests.rs (its five tests).
#
# Differences from the Rust tests:
# - The second writer of `note_queue_is_not_found_or_stale_as_any_write` is a
#   `Hook.request_cancel` (HOOKS.md), armed with `before_next`.
# - A result that Rust compares whole (`Ok(None)`, `Err(..)`) is read as the
#   optional or the `JobStoreError` the call answered or raised.
# - `fail_prepare_with` is given a `Beside` that gives no row (`NoRows`).
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.record import Booked
from js_jobs.record_rows import JobRecord
from js_jobs.states import JobState, StartFailure
from js_jobs.queue import JobEvent
from js_jobs.store.jobs import NoRows
from js_jobs.store.whole import Placement
from js_jobs.store.whole_prepare import FailedPrepare
from js_jobs._ordered import OrderedMap
from js_state import Flaw, StoreTime
from js_state_conformance import Backend, FakeBackend
from js_types import HostId, JobEventKind, JobId, QueueCode, QueueNote

from js_jobs_suite.fixtures import host, job_id, secs, share, whole_host_spec
from js_jobs_suite.harness import Rig, rig
from js_jobs_suite.hooks import Hook
from js_jobs.states import Exclusion


def _waiting(detail: String, event: Optional[JobEventKind]) -> QueueNote:
    """A note that the job waits for capacity."""
    return QueueNote(
        QueueCode.WaitingForCapacity, detail, event.copy(), Optional[HostId](), False
    )


def _placed_note(on: String) -> QueueNote:
    """The note of a placement on `on`."""
    return QueueNote(
        QueueCode.Placed,
        String("placed on host ") + on,
        Optional[JobEventKind](JobEventKind.Placed),
        Optional[HostId](host(on)),
        True,
    )


def _one(note: QueueNote) -> List[QueueNote]:
    """A list of the one note."""
    var notes = List[QueueNote]()
    notes.append(note.copy())
    return notes^


def _txns[B: Backend](r: Rig[B]) -> UInt64:
    """The transactions the store has committed."""
    return r.store[].commit_stats().txns


def _job[B: Backend](r: Rig[B], id: JobId) raises -> JobRecord:
    """The job `id`, which the store holds."""
    var job = r.jobs.get_job(id)
    if job is None:
        raise Error("kept")
    return job.take()


def _note_error[
    B: Backend
](r: Rig[B], id: JobId, notes: List[QueueNote]) -> Optional[JobStoreError]:
    """The error `note_queue(id, notes)` raised; none when it did not."""
    try:
        _ = r.jobs.note_queue(id, notes)
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e.copy())


def test_note_queue_applies_the_notes_in_order_at_the_stores_time() raises:
    """The notes are applied in order at the store's time, in one write: the
    code's `since` is the store's clock, the attempt is counted, and each event
    is kept with that time. Catches a note applied at another time than the
    store's, a count that skips the attempt, and notes written one by one."""
    var r = rig(FakeBackend(Flaw.NONE))
    var id = r.queue("noted")
    r.clock.advance_ns(secs(42))
    var now = r.store[].now()
    var refused = QueueNote(
        QueueCode.FailingOver,
        "refused",
        Optional[JobEventKind](JobEventKind.FailingOver),
        Optional[HostId](),
        True,
    )
    var notes = List[QueueNote]()
    notes.append(_waiting("room", Optional[JobEventKind](JobEventKind.WaitingForCapacity)))
    notes.append(refused^)
    var commits = _txns(r)
    var written = r.jobs.note_queue(id, notes)
    if _txns(r) != commits + 1:
        raise Error("one transaction")
    var job = _job(r, id)
    if written is None or not (written.value() == job):
        raise Error("the job written is not the job kept")
    if job.queue.code() != QueueCode.FailingOver:
        raise Error("the code is not the last note's")
    var since = job.queue.since()
    if since is None or not (since.value() == now):
        raise Error("the code's `since` is not the store's clock")
    if job.queue.attempts() != 1:
        raise Error("the attempt was not counted once")
    var events = job.queue.events()
    if len(events) != 2:
        raise Error("the events are not the two notes'")
    if not (
        events[0].kind == JobEventKind.WaitingForCapacity
        and events[0].at == now
        and events[1].kind == JobEventKind.FailingOver
        and events[1].at == now
    ):
        raise Error("the events are not kept in order at the store's time")


def test_notes_that_change_nothing_write_nothing() raises:
    """Notes that change nothing write nothing, so a job that waits for a long
    time is written once when it starts waiting, not on every pass. Catches a
    note that rewrites an unchanged status on every pass."""
    var r = rig(FakeBackend(Flaw.NONE))
    var id = r.queue("steady")
    _ = r.jobs.note_queue(
        id,
        _one(_waiting("room", Optional[JobEventKind](JobEventKind.WaitingForCapacity))),
    )
    var commits = _txns(r)
    r.tick()
    var same = r.jobs.note_queue(id, _one(_waiting("room", Optional[JobEventKind]())))
    if same is not None:
        raise Error("a note that changes nothing wrote")
    var none = r.jobs.note_queue(id, List[QueueNote]())
    if none is not None:
        raise Error("no note wrote")
    if _txns(r) != commits:
        raise Error("nothing was written")


def test_a_job_that_is_not_queued_takes_no_note() raises:
    """A job that is not queued (placed, or ended) takes no note: the write is
    skipped. Catches a note written over a placed job's status."""
    var r = rig(FakeBackend(Flaw.NONE))
    var id = r.placed("gone-on")
    var before = r.jobs.get_job(id)
    var note = _waiting("room", Optional[JobEventKind](JobEventKind.WaitingForCapacity))
    var written = r.jobs.note_queue(id, _one(note))
    if written is not None:
        raise Error("a placed job took a note")
    var after = r.jobs.get_job(id)
    if not (
        before is not None and after is not None and before.value() == after.value()
    ):
        raise Error("a skipped note changed the job")


def test_note_queue_is_not_found_or_stale_as_any_write() raises:
    """A job that does not exist is not found; a row changed between the read
    and the commit makes the write stale, and the other writer's change stands.
    Catches a note over a missing job that answers none, and one that writes
    over a change it did not read."""
    var r = rig(FakeBackend(Flaw.NONE))
    var missing = job_id("missing")
    var note = _waiting("room", Optional[JobEventKind](JobEventKind.WaitingForCapacity))
    var gone = _note_error(r, missing, _one(note))
    if gone is None or not (gone.value() == JobStoreError.not_found(missing)):
        raise Error("a missing job was not not-found")
    var id = r.queue("raced")
    r.store[].before_next(Hook.request_cancel(id))
    var raced = _note_error(r, id, _one(note))
    if raced is None or not (raced.value() == JobStoreError.stale(id)):
        raise Error("a note over a changed job was not stale")
    var job = _job(r, id)
    if job.queue.code() != QueueCode.Unspecified:
        raise Error("the note was written over the other writer's change")


def test_a_placement_applies_its_notes_in_its_own_transaction() raises:
    """A placement applies its notes in its own transaction: the placed job
    shows `PLACED` from the placement's time, with the attempt and the placed
    event naming the host. Catches a placement whose notes are written in a
    transaction of their own, or at another time."""
    var r = rig(FakeBackend(Flaw.NONE))
    var id = r.queue("placed")
    _ = r.jobs.note_queue(
        id,
        _one(_waiting("room", Optional[JobEventKind](JobEventKind.WaitingForCapacity))),
    )
    r.tick()
    var placement = Placement()
    placement.queue = _one(_placed_note("host-a"))
    var placed = r.jobs.place_with(id, host("host-a"), share(), placement^)[0].copy()
    if placed.placed_at is None:
        raise Error("placed")
    var at = placed.placed_at.value()
    if placed.queue.code() != QueueCode.Placed:
        raise Error("the placed job does not show PLACED")
    var since = placed.queue.since()
    if since is None or not (since.value() == at):
        raise Error("PLACED does not start at the placement's time")
    if placed.queue.attempts() != 1:
        raise Error("the placement was not counted as an attempt")
    var events = placed.queue.events()
    var last = events[len(events) - 1].copy()
    var want = JobEvent(
        at, JobEventKind.Placed, "placed on host host-a", Optional[HostId](host("host-a"))
    )
    if not (last == want):
        raise Error("the last event is not the placed event naming the host")
    var stored = r.jobs.get_job(id)
    if stored is None or not (stored.value() == placed):
        raise Error("the stored job is not the placed one")


def test_a_requeue_applies_its_note_and_a_terminal_failure_keeps_the_trail() raises:
    """A requeued whole-host job takes its note in the requeue's transaction;
    a terminal failed prepare, which the engine gives no note, keeps its placed
    status and events. Catches a requeue that drops its note and a terminal
    failure that rewrites the trail."""
    var r = rig(FakeBackend(Flaw.NONE))
    var outcomes = List[JobRecord]()
    for round in range(2):
        var terminal = round == 1
        var text = String("over") if terminal else String("again")
        var id = r.queue_spec(text, whole_host_spec())
        var placement = Placement()
        placement.prepare_timeout_ns = Optional[UInt64](secs(60))
        placement.queue = _one(_placed_note("host-a"))
        _ = r.jobs.place_with(id, host("host-a"), Booked.whole_host(), placement^)
        r.tick()
        var note = Optional[QueueNote]()
        if not terminal:
            note = Optional[QueueNote](
                QueueNote(
                    QueueCode.WaitingForWholeHost,
                    "queued again",
                    Optional[JobEventKind](JobEventKind.Requeued),
                    Optional[HostId](host("host-a")),
                    False,
                )
            )
        var failed = FailedPrepare(1, OrderedMap[HostId, Exclusion](), terminal, note^)
        var beside = NoRows()
        outcomes.append(r.jobs.fail_prepare_with(id, failed, beside)[0].copy())
    var again = outcomes[0].copy()
    if again.state != JobState.Queued:
        raise Error("the requeued job is not queued")
    if again.queue.code() != QueueCode.WaitingForWholeHost:
        raise Error("the requeue did not apply its note")
    var kinds = again.queue.events()
    if not (
        len(kinds) == 2
        and kinds[0].kind == JobEventKind.Placed
        and kinds[1].kind == JobEventKind.Requeued
    ):
        raise Error("the events of the requeued job are not placed then requeued")
    var over = outcomes[1].copy()
    if over.state != JobState.failed_to_start(StartFailure.ExclusiveNotReady):
        raise Error("the terminal failure did not fail the job to start")
    if over.queue.code() != QueueCode.Placed:
        raise Error("the terminal failure rewrote the status")
    if len(over.queue.events()) != 1:
        raise Error("the terminal failure changed the events")


def main() raises:
    test_note_queue_applies_the_notes_in_order_at_the_stores_time()
    test_notes_that_change_nothing_write_nothing()
    test_a_job_that_is_not_queued_takes_no_note()
    test_note_queue_is_not_found_or_stale_as_any_write()
    test_a_placement_applies_its_notes_in_its_own_transaction()
    test_a_requeue_applies_its_note_and_a_terminal_failure_keeps_the_trail()
    print("test_store_status: PASS")
