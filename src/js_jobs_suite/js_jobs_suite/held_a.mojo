# =============================================================================
# held_a.mojo: the requeue after a start a host refused (`JobStore.requeue_held`):
# one commit that puts a placed or starting job, of a share of a host or of the
# whole host, back to queued with the bars and note it is given and the host
# appended to its held refusals or its capacity refusals (or to neither, for a
# bundle-pending refusal), frees the allocation with `Refused`, writes the rows
# given beside it and deletes the allocation's start from the host's dispatch
# queue without queueing a stop. It counts no failed prepare, writes nothing
# when its commit fails, is refused for a job or allocation it cannot requeue,
# and is stale when a row it read changed.
#
# The port of the first half of crates/js-jobs/src/suite/held.rs: the helpers
# `held_on_a` and `dispatch_of` and the checks
# `a_held_refusal_requeues_the_job_without_counting_a_failure` and
# `a_held_refusal_refuses_what_it_cannot_requeue`. held_b.mojo holds the other
# three checks.
#
# Differences from the Rust code:
# - The rows given beside a free are a `Beside` struct: `HistoryRows` is the
#   `&history` closure (`common_whole.history`) and `CountingRows` is the
#   closure that counts how many times it was asked and gives no row (its
#   `asked` field is Rust's `Cell`).
# - The helpers the two files share (`held_on_a`, `plain_requeue`,
#   `dispatch_of`, `only`, `requeued`, `requeue_error`, `hosts1` to `hosts3`,
#   `bytes_of`, `is_unbooked`, `queue_after`) are public here, for held_b.mojo.
# - The dispatch queue of a host is compared as text, `[(Start, <job>)]`, where
#   Rust compares a vector of pairs.
# - Struct update syntax (`..placed`) is a copy with the named fields set.
# - `Duration`s are `UInt64` nanoseconds. A refusal error is compared as an
#   `Optional[JobStoreError]`, the error the call raised.
# - The record comparisons are made with `==` and the message does not print
#   the two records.
# =============================================================================

from js_jobs.codec.fixtures import set_field
from js_jobs.codec.tags import ALLOC_STEP
from js_jobs.error import JobStoreError
from js_jobs.ids import IdSource
from js_jobs.keys import allocation as allocation_key
from js_jobs.queue import QueueTrail
from js_jobs._ordered import OrderedMap, map_eq
from js_jobs.record import HostBooking
from js_jobs.record_rows import AllocationRecord, DispatchMessage, JobRecord
from js_jobs.result import JobEnd
from js_jobs.states import (
    AllocationStep,
    DispatchKind,
    EndReason,
    Exclusion,
    JobState,
)
from js_jobs.store.held import HeldRequeue, RequeuedFor
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import Beside, NoRows, Row
from js_state import Store, StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobEventKind, JobId, QueueCode, QueueNote

from .common_attempts import allocation_of, job_of
from .common_marks import now
from .common_whole import history, later, placed_whole, queue_of
from .fixtures import host, job_id, secs, share
from .harness import Rig, rig as make_rig
from .say import check, expect_eq, expect_opt_eq


struct HistoryRows(Beside, Copyable, Movable):
    """The `Beside` that writes the history row of a freed allocation
    (`common_whole.history`), Rust's `&history`."""

    def __init__(out self):
        """A giver of the history row."""
        pass

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """The history row of `allocation`."""
        return history(allocation)


struct CountingRows(Beside, Copyable, Movable):
    """The `Beside` that gives no row and counts how many times it was asked,
    Rust's closure over a `Cell`."""

    # How many times `rows` was called.
    var asked: Int

    def __init__(out self):
        """A giver of no rows that has been asked nothing."""
        self.asked = 0

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """No rows; counts the question."""
        self.asked += 1
        return List[Row]()


def hosts1(a: String) -> List[HostId]:
    """The hosts `a`."""
    var out = List[HostId]()
    out.append(host(a))
    return out^


def hosts2(a: String, b: String) -> List[HostId]:
    """The hosts `a` and `b`, in that order."""
    var out = hosts1(a)
    out.append(host(b))
    return out^


def hosts3(a: String, b: String, c: String) -> List[HostId]:
    """The hosts `a`, `b` and `c`, in that order."""
    var out = hosts2(a, b)
    out.append(host(c))
    return out^


def bytes_of(text: String) -> List[UInt8]:
    """The UTF-8 bytes of `text`."""
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def held_on_a[B: Backend](rig: Rig[B]) raises -> HeldRequeue:
    """The requeue the server makes of a job `host-a` refused: the host barred
    for an hour beside a bar for life the job had on `host-x`, and a note
    naming the host."""
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(host("host-a"), Exclusion.until(later(rig, 3600)))
    _ = bars.insert(host("host-x"), Exclusion.for_life())
    return HeldRequeue(
        RequeuedFor.Held,
        bars^,
        Optional[QueueNote](
            QueueNote(
                code=QueueCode.WaitingForCapacity,
                detail=String("host host-a is held"),
                event=Optional[JobEventKind](JobEventKind.Requeued),
                host=Optional[HostId](host("host-a")),
                attempt=False,
            )
        ),
    )


def plain_requeue(refused: RequeuedFor) -> HeldRequeue:
    """A requeue for `refused` with no bars and no note."""
    return HeldRequeue(
        refused, OrderedMap[HostId, Exclusion](), Optional[QueueNote]()
    )


def dispatch_of[B: Backend](rig: Rig[B], on: String) raises -> String:
    """The messages of `on`'s dispatch queue, by kind and job, as text:
    `[(Start, <job>), ..]`."""
    var queue: List[DispatchMessage]
    try:
        queue = rig.jobs.dispatch_queue(host(on))
    except e:
        raise Error("reads the queue: " + String(e))
    var out = String("[")
    for i in range(len(queue)):
        if i > 0:
            out += ", "
        out += "(" + String(queue[i].kind) + ", " + queue[i].job.as_str() + ")"
    out += "]"
    return out^


def only(kind: DispatchKind, id: JobId) -> String:
    """What `dispatch_of` answers for a queue of the one message `kind` of
    `id`."""
    return "[(" + String(kind) + ", " + id.as_str() + ")]"


def requeued[
    S: Store, I: IdSource, Bs: Beside
](
    jobs: JobStore[S, I],
    id: JobId,
    var requeue: HeldRequeue,
    mut beside: Bs,
    what: String,
) raises -> Tuple[JobRecord, AllocationRecord]:
    """What `jobs` answers when it requeues `id` as `requeue` says; a refusal
    fails with `what` and the error."""
    try:
        return jobs.requeue_held(id, requeue^, beside)
    except e:
        raise Error(what + ": " + String(e))


def requeue_error[
    S: Store, I: IdSource, Bs: Beside
](
    jobs: JobStore[S, I],
    id: JobId,
    var requeue: HeldRequeue,
    mut beside: Bs,
) raises -> Optional[JobStoreError]:
    """The error `jobs` raises when it requeues `id` as `requeue` says; none
    when it requeues it."""
    try:
        _ = jobs.requeue_held(id, requeue^, beside)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def queue_after(
    placed: JobRecord, requeue: HeldRequeue, at: StoreTime
) -> QueueTrail:
    """The queue trail of `placed` once `requeue`'s note was applied at `at`."""
    var trail = placed.queue.copy()
    var notes = List[QueueNote]()
    if requeue.queue:
        notes.append(requeue.queue.value().copy())
    _ = trail.apply_all(notes, at)
    return trail^


def is_unbooked[B: Backend](rig: Rig[B], on: String) raises -> Bool:
    """Whether the live allocations on `on` book nothing."""
    try:
        return rig.jobs.booked_on(host(on)) == HostBooking.default()
    except e:
        raise Error("reads: " + String(e))


def _stored_job[B: Backend](rig: Rig[B], id: JobId) raises -> Optional[JobRecord]:
    """The job `id` as stored, if it is."""
    try:
        return rig.jobs.get_job(id)
    except e:
        raise Error("reads: " + String(e))


def _stored_allocation[
    B: Backend
](rig: Rig[B], id: JobId) raises -> Optional[AllocationRecord]:
    """The allocation of the job `id` as stored, if there is one."""
    try:
        return rig.jobs.get_allocation(id)
    except e:
        raise Error("reads: " + String(e))


def a_held_refusal_requeues_the_job_without_counting_a_failure[
    B: Backend
](backend: B) raises:
    """A placed job of a share of `host-a` whose start the host refused as held
    goes back to queued in one commit: no host and no placement time, its
    submit time and so its place in the queue kept, the bars and the note
    given, the host appended to its held refusals and its failed prepares not
    counted; its allocation is freed with `Refused` at the commit's time, with
    the rows given beside it, and its start leaves the host's dispatch queue
    with no stop queued. Its next placement gets a new allocation, and a second
    refusal, of a starting job whose start was handed out, appends the second
    host after the first. A whole-host job refused while starting goes back the
    same way. Catches a refusal counted as a failed prepare, one that loses the
    job's place in the queue, and one that leaves the start or the booking
    behind."""
    var name = String(
        "a_held_refusal_requeues_the_job_without_counting_a_failure"
    )
    var rig = make_rig(backend)
    var id = rig.placed("hr-first")
    rig.tick()
    var second = rig.queue("hr-second")
    var placed = job_of(rig, id)
    var first = allocation_of(rig, id)
    expect_eq(
        dispatch_of(rig, "host-a"),
        only(DispatchKind.Start, id),
        name,
        "the placement queued no start",
    )
    rig.tick()
    var at = now(rig)
    var requeue = held_on_a(rig)
    var commits = rig.store[].commit_stats().txns
    var history_rows = HistoryRows()
    var done = requeued(
        rig.jobs,
        id,
        requeue.copy(),
        history_rows,
        "a refused start requeues",
    )
    var queued = done[0].copy()
    var freed = done[1].copy()
    expect_eq(
        rig.store[].commit_stats().txns,
        commits + 1,
        name,
        "the requeue took other than one commit",
    )
    var want = placed.copy()
    want.state = JobState.Queued
    want.host = Optional[HostId]()
    want.placed_at = Optional[StoreTime]()
    want.prepare_bars = requeue.prepare_bars.copy()
    want.held_refusals = hosts1("host-a")
    want.queue = queue_after(placed, requeue, at)
    check(
        queued == want,
        name,
        (
            "the job is not queued with the bars, the note and the host, and"
            " nothing else"
        ),
    )
    var events = queued.queue.events()
    check(
        queued.failed_prepares == 0
        and len(events) > 0
        and events[len(events) - 1].kind == JobEventKind.Requeued,
        name,
        "a failed prepare was counted or the note's event not appended",
    )
    var want_freed = first.copy()
    want_freed.step = AllocationStep.Freed
    want_freed.freed_at = Optional[StoreTime](at)
    want_freed.end_reason = Optional[EndReason](EndReason.Refused)
    check(
        freed == want_freed,
        name,
        "the allocation is not freed with the refusal's reason",
    )
    var stored = _stored_job(rig, id)
    check(
        stored is not None and stored.value() == queued,
        name,
        "the stored job is not the one the requeue answered",
    )
    var stored_allocation = _stored_allocation(rig, id)
    check(
        stored_allocation is not None and stored_allocation.value() == freed,
        name,
        "the stored allocation is not the one the requeue answered",
    )
    var beside_row = rig.raw(String("usage/ended-id/") + id.as_str())
    check(
        beside_row is not None
        and beside_row.value().value == bytes_of("ended"),
        name,
        "the row beside the free was not written",
    )
    expect_eq(
        dispatch_of(rig, "host-a"),
        String("[]"),
        name,
        "the start was left in the dispatch queue or a stop was queued",
    )
    var order = List[JobId]()
    order.append(id.copy())
    order.append(second.copy())
    check(
        queue_of(rig) == order,
        name,
        "the requeued job lost its place in the queue",
    )
    check(
        is_unbooked(rig, "host-a"),
        name,
        "the freed allocation still books its host",
    )

    rig.tick()
    var again: Tuple[JobRecord, AllocationRecord]
    try:
        again = rig.jobs.place(id, host("host-b"), share())
    except e:
        raise Error("placed again: " + String(e))
    check(
        again[1].allocation_id != first.allocation_id,
        name,
        "the placement after the requeue kept the freed allocation's id",
    )
    try:
        _ = rig.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        raise Error("placed to starting: " + String(e))
    var claimed: List[DispatchMessage]
    try:
        claimed = rig.jobs.claim_dispatch(host("host-b"), "server-1", secs(30))
    except e:
        raise Error("hands the start out: " + String(e))
    expect_eq(len(claimed), 1, name, "the second start was not queued")
    var bars = OrderedMap[HostId, Exclusion]()
    _ = bars.insert(host("host-b"), Exclusion.until(later(rig, 3600)))
    var no_rows = NoRows()
    var once_more = HeldRequeue(
        RequeuedFor.Held, bars.copy(), Optional[QueueNote]()
    )
    var twice = requeued(
        rig.jobs,
        id,
        once_more^,
        no_rows,
        "a starting job's refused start requeues",
    )[0].copy()
    check(
        twice.state == JobState.Queued
        and twice.held_refusals == hosts2("host-a", "host-b")
        and map_eq(twice.prepare_bars, bars),
        name,
        "the second refusal did not follow the first",
    )
    expect_eq(
        dispatch_of(rig, "host-b"),
        String("[]"),
        name,
        (
            "a handed-out start was left or a stop queued for a host that"
            " refused it"
        ),
    )

    var whole_job = placed_whole(rig, "hr-whole")
    var whole = whole_job[0].copy()
    try:
        _ = rig.jobs.transition(whole, JobState.Placed, JobState.Starting)
    except e:
        raise Error("the host is ready: " + String(e))
    expect_eq(
        dispatch_of(rig, "host-a"),
        only(DispatchKind.Start, whole),
        name,
        "the whole-host job's start was not queued",
    )
    var requeued_whole = requeued(
        rig.jobs,
        whole,
        held_on_a(rig),
        no_rows,
        "a starting whole-host job requeues",
    )
    check(
        requeued_whole[0].state == JobState.Queued
        and requeued_whole[0].held_refusals == hosts1("host-a")
        and requeued_whole[1].step == AllocationStep.Freed,
        name,
        "the whole-host job did not go back to queued",
    )
    expect_eq(
        dispatch_of(rig, "host-a"),
        String("[]"),
        name,
        "the whole start was left",
    )
    check(
        is_unbooked(rig, "host-a"),
        name,
        "the whole host is still booked",
    )


def a_held_refusal_refuses_what_it_cannot_requeue[
    B: Backend
](backend: B) raises:
    """The requeue is refused, writing nothing and asking for no rows, for a
    job that is queued, running or ended, for one whose cancel was asked for
    (it is cancelled, not requeued), for an allocation that is freed, releasing
    or missing, and for a job that does not exist; a requeue that lands asks
    for its rows once. Catches a requeue of a job or allocation that is not
    there to requeue, and one that writes or asks for rows before it
    refuses."""
    var name = String("a_held_refusal_refuses_what_it_cannot_requeue")
    var rig = make_rig(backend)
    var queued = rig.queue("hn-queued")
    var running = rig.running("hn-running")
    var ended = rig.placed("hn-ended")
    try:
        _ = rig.jobs.end_job(ended, JobEnd.lost())
    except e:
        raise Error("the job is lost: " + String(e))
    var cancelling = rig.placed("hn-cancel")
    try:
        _ = rig.jobs.request_cancel(cancelling)
    except e:
        raise Error("an intent: " + String(e))
    var freed = rig.placed("hn-freed")
    try:
        _ = rig.jobs.free(freed, EndReason.HostAbsent)
    except e:
        raise Error("the host read absent: " + String(e))
    var releasing = rig.placed("hn-releasing")
    var key = allocation_key(releasing)
    var row = rig.raw(key)
    check(row is not None, name, "an allocation")
    var releasing_step = List[UInt8]()
    releasing_step.append(1)
    var stepped = set_field(row.value().value, ALLOC_STEP, releasing_step)
    check(stepped is not None, name, "the row parses")
    rig.put_raw(key, stepped.take())
    var no_row = rig.placed("hn-no-row")
    rig.delete_raw(allocation_key(no_row))
    var missing = job_id("hn-missing")

    var ids = List[JobId]()
    var refusals = List[JobStoreError]()
    ids.append(queued.copy())
    refusals.append(
        JobStoreError.unexpected_state(
            queued.copy(), JobState.Placed, JobState.Queued
        )
    )
    ids.append(running.copy())
    refusals.append(
        JobStoreError.unexpected_state(
            running.copy(), JobState.Placed, JobState.Running
        )
    )
    ids.append(ended.copy())
    refusals.append(
        JobStoreError.unexpected_state(
            ended.copy(), JobState.Placed, JobState.Lost
        )
    )
    ids.append(cancelling.copy())
    refusals.append(
        JobStoreError.illegal_transition(
            cancelling.copy(), JobState.Placed, JobState.Queued
        )
    )
    ids.append(freed.copy())
    refusals.append(
        JobStoreError.allocation_not_booked(freed.copy(), AllocationStep.Freed)
    )
    ids.append(releasing.copy())
    refusals.append(
        JobStoreError.allocation_not_booked(
            releasing.copy(), AllocationStep.Releasing
        )
    )
    ids.append(no_row.copy())
    refusals.append(JobStoreError.no_allocation(no_row.copy()))
    ids.append(missing.copy())
    refusals.append(JobStoreError.not_found(missing.copy()))

    var before = rig.snapshot()
    var beside = CountingRows()
    for i in range(len(ids)):
        expect_opt_eq(
            requeue_error(rig.jobs, ids[i], held_on_a(rig), beside),
            Optional[JobStoreError](refusals[i].copy()),
            name,
            ids[i].as_str() + " was not refused as it should be",
        )
    check(rig.snapshot() == before, name, "a refused requeue wrote")
    expect_eq(beside.asked, 0, name, "a refused requeue asked for rows")

    var placed = rig.placed("hn-placed")
    _ = requeued(
        rig.jobs,
        placed,
        held_on_a(rig),
        beside,
        "a placed job's refused start requeues",
    )
    expect_eq(
        beside.asked,
        1,
        name,
        "a requeue that lands did not ask for its rows once",
    )
