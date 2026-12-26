# =============================================================================
# queue.mojo: the checks of what the placement engine reads each pass
# (`JobStore.queued`, `JobStore.live_allocations`) and of the free that writes
# its history row in the same commit (`JobStore.free_with`,
# `JobStore.end_and_free_with`).
#
# The port of crates/js-jobs/src/suite/queue.rs: its three checks
# (`queued_lists_the_queue_in_order`,
# `live_allocations_lists_every_booked_or_releasing_allocation`,
# `a_free_with_rows_beside_it_is_one_commit`) and its `injected`, which is
# `common_whole.injected`.
#
# Differences from the Rust code:
# - The closure that gives the rows beside a free and counts its calls is the
#   `Beside` struct `HostRows`; the count is its field `asked`.
# - A list of ids or of `(job, host, step)` is compared as a list of text, and
#   the message does not write the two lists.
# - `Result` values that Rust compares with `Err(x)` are the
#   `Optional[JobStoreError]` the call raised.
# =============================================================================

from js_state_conformance import Backend
from js_types import JobId

from js_jobs.codec.core import FORMAT
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import LATER_FORMAT
from js_jobs.error import JobStoreError
from js_jobs.keys import allocation as allocation_key
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.states import AllocationStep, EndReason
from js_jobs.store.jobs import Beside, NewJob, Row

from .common_whole import injected
from .fixtures import cancelled, exited, full_spec, host, job_id, share
from .harness import Rig, rig
from .say import check, expect_opt_eq


def _queue[
    B: Backend
](r: Rig[B], name: String, text: String, priority: Int32) raises:
    """Records the queued job `text` of `priority` with the full spec."""
    try:
        _ = r.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](job_id(text)),
                spec=full_spec(),
                priority=priority,
                client=None,
            )
        )
    except e:
        raise Error(name + ": recorded: " + String(e))


def _queued_ids[B: Backend](r: Rig[B], name: String) raises -> List[String]:
    """The ids of the queue, in order."""
    try:
        var jobs = r.jobs.queued()
        var order = List[String]()
        for i in range(len(jobs)):
            order.append(jobs[i].id.as_str())
        return order^
    except e:
        raise Error(name + ": reads: " + String(e))


def _queued_error[B: Backend](r: Rig[B]) -> Optional[JobStoreError]:
    """The error `queued` answers; nothing when it reads."""
    try:
        _ = r.jobs.queued()
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _live_error[B: Backend](r: Rig[B]) -> Optional[JobStoreError]:
    """The error `live_allocations` answers; nothing when it reads."""
    try:
        _ = r.jobs.live_allocations()
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def queued_lists_the_queue_in_order[B: Backend](backend: B) raises:
    """The queue is every queued job, the higher priority first, then the
    earlier submit, then the lower id; a placed or ended job is not in it; a
    row a later build wrote is left out, a row that does not parse is an
    error, and so is a failed read."""
    var name = String("queued_lists_the_queue_in_order")
    var r = rig(backend)
    _queue(r, name, "q-late-low", 0)
    r.tick()
    _queue(r, name, "q-high", 5)
    _queue(r, name, "q-b-low", -1)
    r.tick()
    _queue(r, name, "q-a-low", -1)
    r.tick()
    _queue(r, name, "q-later", 0)
    _ = r.placed("q-placed")
    var newer = List[UInt8]()
    newer.append(LATER_FORMAT)
    newer.append(0)
    newer.append(1)
    for _ in range(4):
        newer.append(0)
    r.put_raw("job/q-newer", newer^)
    var want = List[String]()
    want.append("q-high")
    want.append("q-late-low")
    want.append("q-later")
    want.append("q-b-low")
    want.append("q-a-low")
    check(
        _queued_ids(r, name) == want,
        name,
        "the queue is not in priority, then submit order",
    )
    r.store[].fail_read_after(0)
    expect_opt_eq(
        _queued_error(r),
        Optional[JobStoreError](injected()),
        name,
        "a failed read is not an error",
    )
    var bad = List[UInt8]()
    bad.append(FORMAT)
    bad.append(0)
    r.put_raw("job/q-bad", bad^)
    expect_opt_eq(
        _queued_error(r),
        Optional[JobStoreError](
            JobStoreError.corrupt("job/q-bad", DecodeError.truncated())
        ),
        name,
        "a row that does not parse is not an error",
    )


def live_allocations_lists_every_booked_or_releasing_allocation[
    B: Backend
](backend: B) raises:
    """The live allocations are every booked and releasing allocation of every
    host, in job id order; a freed one is left out; a row that does not parse
    is an error, and so is a failed read."""
    var name = String(
        "live_allocations_lists_every_booked_or_releasing_allocation"
    )
    var r = rig(backend)
    _ = r.placed("l-booked")
    var releasing = r.running("l-releasing")
    try:
        _ = r.jobs.end_job(releasing, exited(0))
    except e:
        raise Error(name + ": the job ends: " + String(e))
    var freed = r.placed("l-freed")
    try:
        _ = r.jobs.free(freed, EndReason.HostAbsent)
    except e:
        raise Error(name + ": freed: " + String(e))
    var elsewhere = r.queue("l-elsewhere")
    try:
        _ = r.jobs.place(elsewhere, host("host-b"), share())
    except e:
        raise Error(name + ": placed on another host: " + String(e))
    var seen = List[String]()
    try:
        var live = r.jobs.live_allocations()
        for i in range(len(live)):
            seen.append(
                live[i].job.as_str()
                + " "
                + live[i].host.as_str()
                + " "
                + String(live[i].step)
            )
    except e:
        raise Error(name + ": reads: " + String(e))
    var want = List[String]()
    want.append("l-booked host-a " + String(AllocationStep.Booked))
    want.append("l-elsewhere host-b " + String(AllocationStep.Booked))
    want.append("l-releasing host-a " + String(AllocationStep.Releasing))
    check(
        seen == want,
        name,
        "the live allocations are not listed as they are",
    )
    r.store[].fail_read_after(0)
    expect_opt_eq(
        _live_error(r),
        Optional[JobStoreError](injected()),
        name,
        "a failed read is not an error",
    )
    var bad = List[UInt8]()
    bad.append(FORMAT)
    bad.append(0)
    r.put_raw(allocation_key(job_id("l-bad")), bad^)
    check(
        _live_error(r) is not None,
        name,
        "an allocation row that does not parse is taken as none",
    )


struct HostRows(Beside, Copyable, Movable):
    """The `Beside` of `a_free_with_rows_beside_it_is_one_commit`: one row
    `usage/ended-id/<job>` holding the host, and a count of how often it was
    asked."""

    # How many times `rows` was called.
    var asked: Int

    def __init__(out self):
        """A giver of the row that has not been asked."""
        self.asked = 0

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """The row of `allocation`; counts the call."""
        self.asked += 1
        var rows = List[Row]()
        rows.append(
            Row(
                "usage/ended-id/" + allocation.job.as_str(),
                List[UInt8](allocation.host.as_str().as_bytes()),
            )
        )
        return rows^


def _free_with_error[
    B: Backend
](r: Rig[B], id: JobId, reason: EndReason, mut beside: HostRows) -> Optional[
    JobStoreError
]:
    """The error `free_with` answers; nothing when it frees."""
    try:
        _ = r.jobs.free_with(id, reason, beside)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _free_with[
    B: Backend
](
    r: Rig[B],
    name: String,
    why: String,
    id: JobId,
    reason: EndReason,
    mut beside: HostRows,
) raises -> AllocationRecord:
    """`free_with`, which must succeed (`.expect(why)`)."""
    try:
        return r.jobs.free_with(id, reason, beside)
    except e:
        raise Error(name + ": " + why + ": " + String(e))


def _end_and_free_with[
    B: Backend
](
    r: Rig[B], name: String, why: String, id: JobId, mut beside: HostRows
) raises -> Tuple[JobRecord, AllocationRecord]:
    """`end_and_free_with` of a cancel, which must succeed
    (`.expect(why)`)."""
    try:
        return r.jobs.end_and_free_with(
            id, cancelled(), EndReason.Cancelled, beside
        )
    except e:
        raise Error(name + ": " + why + ": " + String(e))


def a_free_with_rows_beside_it_is_one_commit[B: Backend](backend: B) raises:
    """The rows given beside a free are written in the commit that frees, for
    `free_with` and `end_and_free_with` alike: a failed commit writes neither
    the free nor the rows, an allocation already freed writes nothing and is
    not asked for rows again."""
    var name = String("a_free_with_rows_beside_it_is_one_commit")
    var r = rig(backend)
    var beside = HostRows()
    var id = r.placed("w-free")
    r.store[].fail_next()
    expect_opt_eq(
        _free_with_error(r, id, EndReason.Exited, beside),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit is not an error",
    )
    var held = Optional[AllocationStep]()
    try:
        var allocation = r.jobs.get_allocation(id)
        if allocation is not None:
            held = Optional[AllocationStep](allocation.value().step)
    except e:
        raise Error(name + ": reads: " + String(e))
    check(
        held is not None
        and held.value() == AllocationStep.Booked
        and r.raw("usage/ended-id/w-free") is None,
        name,
        "a failed commit wrote the free or its row",
    )
    var commits = r.store[].commit_stats().txns
    var freed = _free_with(r, name, "frees", id, EndReason.Exited, beside)
    check(
        r.store[].commit_stats().txns == commits + 1
        and freed.step == AllocationStep.Freed,
        name,
        "the free and its row took other than one commit",
    )
    var written = r.raw("usage/ended-id/w-free")
    check(
        written is not None
        and written.value().value == List[UInt8](String("host-a").as_bytes()),
        name,
        "the row beside the free was not written",
    )
    var before = r.snapshot()
    var asked_before = beside.asked
    var second = _free_with(
        r, name, "a second free answers", id, EndReason.HostAbsent, beside
    )
    check(
        second == freed,
        name,
        "a second free did not answer the first",
    )
    check(
        r.snapshot() == before and beside.asked == asked_before,
        name,
        "a second free wrote, or asked for rows",
    )

    var cancelled_job = r.placed("w-cancel")
    try:
        _ = r.jobs.request_cancel(cancelled_job)
    except e:
        raise Error(name + ": an intent: " + String(e))
    commits = r.store[].commit_stats().txns
    var ended = _end_and_free_with(
        r, name, "ends and frees", cancelled_job, beside
    )
    check(
        r.store[].commit_stats().txns == commits + 1
        and ended[1].step == AllocationStep.Freed,
        name,
        "the end, the free and the row took other than one commit",
    )
    check(
        r.raw("usage/ended-id/w-cancel") is not None,
        name,
        "the row beside the end and free was not written",
    )
    before = r.snapshot()
    asked_before = beside.asked
    _ = _end_and_free_with(
        r, name, "answers the first", cancelled_job, beside
    )
    check(
        r.snapshot() == before and beside.asked == asked_before,
        name,
        "a second end and free wrote, or asked for rows",
    )
