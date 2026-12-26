# =============================================================================
# prepare_a.mojo: the first three checks of the failed and restarted prepare of
# a placed whole-host job, and the helpers prepare_b.mojo shares.
#
# The port of the first half of crates/js-jobs/src/suite/prepare.rs:
# `a_failed_prepare_requeues_the_job_with_its_count_and_bars`,
# `the_last_failed_prepare_ends_the_job_failed_to_start` and
# `a_failed_prepare_refuses_what_the_requeue_refuses`. The other four checks of
# the file are in prepare_b.mojo.
#
# Differences from the Rust code:
# - The closures given to `fail_prepare_with` are the `Beside` structs
#   `HistoryBeside` (`&history`), `NoRowsBeside` (`&|_| Vec::new()`) and
#   `CountingBeside` (a closure that counts how often it was asked and gives
#   no rows); the count is the field `asked`.
# - A record that Rust builds with struct update syntax (`..placed`) is a copy
#   with the fields set. Records are compared with `==` and a failure names
#   Rust's message without the two records (they have no text form).
# - A `Result` that Rust compares with `Err(x)` after `.map(drop)` is the
#   `Optional[JobStoreError]` the call raised, compared with `Some(x)`.
# - The `(Vec<..>, ..)` snapshot compared by Rust is `Snapshot.rows`, which is
#   what `.0` is.
# =============================================================================

from js_state import StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId

from js_jobs._ordered import OrderedMap, map_eq
from js_jobs.codec.fixtures import set_field
from js_jobs.codec.tags import ALLOC_STEP
from js_jobs.error import JobStoreError
from js_jobs.keys import allocation as allocation_key
from js_jobs.record import Booked, HostBooking
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import JobResult, Retention
from js_jobs.states import (
    AllocationStep,
    AttemptOutcome,
    EndReason,
    Exclusion,
    JobState,
    StartFailure,
)
from js_jobs.store.jobs import Beside, NoRows, Row
from js_jobs.store.whole import Placement
from js_jobs.store.whole_prepare import FailedPrepare

from .common_attempts import allocation_of, job_of, now_of
from .common_marks import marked
from .common_whole import history, placed_whole, queue_of, requeue_with
from .fixtures import attempt_end, first_ended, host, job_id, whole_host_spec
from .harness import Rig, rig
from .say import check, expect_eq, expect_opt_eq


struct HistoryBeside(Beside, Copyable, Movable):
    """The `Beside` that writes the history row of each freed allocation
    (`history` of whole.rs)."""

    def __init__(out self):
        """A giver of the history rows."""
        pass

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """`history(allocation)`."""
        return history(allocation)


struct CountingBeside(Beside, Copyable, Movable):
    """The `Beside` that gives no row and counts how often it was asked."""

    # How many times `rows` was called.
    var asked: Int

    def __init__(out self):
        """A giver of no rows that has not been asked."""
        self.asked = 0

    def rows(mut self, allocation: AllocationRecord) -> List[Row]:
        """No rows; counts the call."""
        self.asked += 1
        return List[Row]()


def fail_prepare[
    B: Backend, Bs: Beside
](
    r: Rig[B],
    name: String,
    why: String,
    id: JobId,
    failed: FailedPrepare,
    mut beside: Bs,
) raises -> Tuple[JobRecord, AllocationRecord]:
    """`fail_prepare_with`, which must succeed (`.expect(why)`)."""
    try:
        return r.jobs.fail_prepare_with(id, failed, beside)
    except e:
        raise Error(name + ": " + why + ": " + String(e))


def fail_prepare_refusal[
    B: Backend, Bs: Beside
](
    r: Rig[B], id: JobId, failed: FailedPrepare, mut beside: Bs
) -> Optional[JobStoreError]:
    """The error `fail_prepare_with` answers; nothing when it succeeds."""
    try:
        _ = r.jobs.fail_prepare_with(id, failed, beside)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def restart_prepare[
    B: Backend
](
    r: Rig[B], name: String, why: String, id: JobId, deadline: StoreTime
) raises -> AllocationRecord:
    """`restart_prepare`, which must succeed (`.expect(why)`)."""
    try:
        return r.jobs.restart_prepare(id, deadline)
    except e:
        raise Error(name + ": " + why + ": " + String(e))


def restart_refusal[
    B: Backend
](r: Rig[B], id: JobId, deadline: StoreTime) -> Optional[JobStoreError]:
    """The error `restart_prepare` answers; nothing when it succeeds."""
    try:
        _ = r.jobs.restart_prepare(id, deadline)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def request_cancel[
    B: Backend
](r: Rig[B], name: String, id: JobId) raises:
    """Records the intent to cancel `id` (`.expect("an intent")`)."""
    try:
        _ = r.jobs.request_cancel(id)
    except e:
        raise Error(name + ": an intent: " + String(e))


def free_absent[B: Backend](r: Rig[B], name: String, id: JobId) raises:
    """Frees the allocation of `id` as the host read absent
    (`.expect("the host read absent")`)."""
    try:
        _ = r.jobs.free(id, EndReason.HostAbsent)
    except e:
        raise Error(name + ": the host read absent: " + String(e))


def place_whole[
    B: Backend
](r: Rig[B], name: String, id: JobId, on: String) raises:
    """Places `id` on `on` booking the whole host."""
    try:
        _ = r.jobs.place(id, host(on), Booked.whole_host())
    except e:
        raise Error(name + ": placed, its mark kept: " + String(e))


def read_job[B: Backend](r: Rig[B], name: String, id: JobId) raises -> Optional[JobRecord]:
    """The job `id`, or nothing (`get_job(..).expect("reads")`)."""
    try:
        return r.jobs.get_job(id)
    except e:
        raise Error(name + ": reads: " + String(e))


def read_allocation[
    B: Backend
](r: Rig[B], name: String, id: JobId) raises -> Optional[AllocationRecord]:
    """The allocation of `id`, or nothing (`get_allocation(..)
    .expect("reads")`)."""
    try:
        return r.jobs.get_allocation(id)
    except e:
        raise Error(name + ": reads: " + String(e))


def allocation_step[
    B: Backend
](r: Rig[B], name: String, id: JobId) raises -> Optional[AllocationStep]:
    """The step of the allocation of `id`, nothing when it has none."""
    var allocation = read_allocation(r, name, id)
    if allocation is None:
        return Optional[AllocationStep]()
    return Optional[AllocationStep](allocation.value().step)


def raw_value_is[
    B: Backend
](r: Rig[B], key: String, want: List[UInt8]) raises -> Bool:
    """Whether the row `key` is there and holds `want`."""
    var row = r.raw(key)
    return row is not None and row.value().value == want


def booked_on_of[
    B: Backend
](r: Rig[B], name: String, host_name: String) raises -> HostBooking:
    """What the live allocations of `host_name` book (`booked_on`)."""
    try:
        return r.jobs.booked_on(host(host_name))
    except e:
        raise Error(name + ": reads: " + String(e))


def mark_present[
    B: Backend
](r: Rig[B], name: String, id: JobId) raises -> Bool:
    """Whether the job `id` has a mark (`get_mark(..).is_some()`)."""
    try:
        return r.jobs.get_mark(id) is not None
    except e:
        raise Error(name + ": reads: " + String(e))


def indexes_agree[B: Backend](r: Rig[B], name: String) raises -> Bool:
    """Whether the index entries stored are the ones the rows call for."""
    try:
        return r.jobs.index_entries() == r.jobs.index_by_scan()
    except e:
        raise Error(name + ": reads: " + String(e))


def place_again[
    B: Backend
](r: Rig[B], name: String, id: JobId, on: String) raises -> Tuple[
    JobRecord, AllocationRecord
]:
    """Places the queued whole-host job `id` on `on` with the default
    placement (`place_with`)."""
    try:
        return r.jobs.place_with(
            id, host(on), Booked.whole_host(), Placement()
        )
    except e:
        raise Error(name + ": placed again: " + String(e))


def bytes_of_text(text: String) -> List[UInt8]:
    """The bytes of `text` (Rust's `b"..".to_vec()`)."""
    return List[UInt8](text.as_bytes())


def step_releasing[
    B: Backend
](r: Rig[B], name: String, key: String) raises:
    """Rewrites the allocation row `key` with its step set to releasing
    (`set_field(&row, alloc_tag::STEP, &[1])`), past the job store."""
    var row = r.raw(key)
    if row is None:
        raise Error(name + ": an allocation")
    var changed = set_field(
        row.value().value, ALLOC_STEP, [UInt8(1)]
    )
    if changed is None:
        raise Error(name + ": the row parses")
    r.put_raw(key, changed.take())


def a_failed_prepare_requeues_the_job_with_its_count_and_bars[
    B: Backend
](backend: B) raises:
    """A failed prepare that is not terminal puts the job back to queued with
    the count and bars it is given (replacing the earlier ones), no host and
    no placement time, keeping its submit time and so its place in the queue;
    frees the allocation with `FailedPrepare` and writes the rows given beside
    it; and drops a mark the job still had; all in one commit. The next
    placement keeps the count and the bars and gets a new allocation."""
    var name = String(
        "a_failed_prepare_requeues_the_job_with_its_count_and_bars"
    )
    var r = rig(backend)
    var made = placed_whole(r, "fp-first")
    var id = made[0].copy()
    var placed = made[1].copy()
    var first = made[2].copy()
    r.tick()
    var second = r.queue_spec("fp-second", whole_host_spec())
    r.tick()
    var now = now_of(r)
    var failed = requeue_with(r, 1)
    var commits = r.store[].commit_stats().txns
    var beside = HistoryBeside()
    var outcome = fail_prepare(
        r, name, "a failed prepare requeues", id, failed, beside
    )
    expect_eq(
        r.store[].commit_stats().txns,
        commits + 1,
        name,
        "the failed prepare took other than one commit",
    )
    var queued = outcome[0].copy()
    var freed = outcome[1].copy()
    var want_job = placed.copy()
    want_job.state = JobState.Queued
    want_job.host = Optional[HostId]()
    want_job.placed_at = Optional[StoreTime]()
    want_job.failed_prepares = 1
    want_job.prepare_bars = failed.prepare_bars.copy()
    check(
        queued == want_job,
        name,
        "the job is not queued with the count and bars and nothing else"
        " changed",
    )
    var want_freed = first.copy()
    want_freed.step = AllocationStep.Freed
    want_freed.freed_at = Optional[StoreTime](now)
    want_freed.end_reason = Optional[EndReason](EndReason.FailedPrepare)
    check(
        freed == want_freed,
        name,
        "the allocation is not freed with the failed prepare's reason",
    )
    check(job_of(r, id) == queued, name, "the job read is not the job returned")
    check(
        allocation_of(r, id) == freed,
        name,
        "the allocation read is not the allocation returned",
    )
    check(
        raw_value_is(r, "usage/ended-id/" + id.as_str(), bytes_of_text("ended")),
        name,
        "the row beside the free was not written",
    )
    var order = List[JobId]()
    order.append(id.copy())
    order.append(second.copy())
    check(
        queue_of(r) == order,
        name,
        "the requeued job lost its place in the queue",
    )
    var booked = booked_on_of(r, name, "host-a")
    check(
        booked == HostBooking.default(),
        name,
        "the freed allocation still books its host",
    )

    r.tick()
    var placed_again = place_again(r, name, id, "host-b")
    var again = placed_again[0].copy()
    var fresh = placed_again[1].copy()
    check(
        again.failed_prepares == 1
        and map_eq(again.prepare_bars, failed.prepare_bars),
        name,
        "a placement lost the count or the bars",
    )
    check(
        fresh.allocation_id != first.allocation_id,
        name,
        "the new placement kept the earlier allocation's id",
    )
    check(
        fresh.prepare_deadline is None and fresh.wall_limit_secs is None,
        name,
        "the placement kept the earlier placement's deadline",
    )
    var replaced = OrderedMap[HostId, Exclusion]()
    _ = replaced.insert(host("host-b"), Exclusion.for_life())
    var none = NoRows()
    var twice = fail_prepare(
        r,
        name,
        "a second failed prepare requeues",
        id,
        FailedPrepare(2, replaced.copy(), False, None),
        none,
    )
    check(
        twice[0].failed_prepares == 2
        and map_eq(twice[0].prepare_bars, replaced),
        name,
        "the count and bars are not the ones given",
    )

    var left = marked(r, "fp-leftover")
    var leftover = left[0].copy()
    place_whole(r, name, leftover, "host-c")
    check(mark_present(r, name, leftover), name, "place dropped the mark")
    commits = r.store[].commit_stats().txns
    _ = fail_prepare(
        r, name, "requeued", leftover, requeue_with(r, 1), none
    )
    expect_eq(
        r.store[].commit_stats().txns,
        commits + 1,
        name,
        "the failed prepare and the mark's delete took other than one commit",
    )
    var kept = mark_present(r, name, leftover)
    check(not kept, name, "the mark of the requeued job is left")


def the_last_failed_prepare_ends_the_job_failed_to_start[
    B: Backend
](backend: B) raises:
    """A failed prepare that is terminal ends the job failed to start with
    `ExclusiveNotReady`, as an end writes it (its end time, retention end and
    no result), with the count and bars it is given, and frees the allocation
    with `FailedPrepare`, in one commit; the job leaves the queue and the
    indexes agree with a scan."""
    var name = String("the_last_failed_prepare_ends_the_job_failed_to_start")
    var r = rig(backend)
    var made = placed_whole(r, "lp")
    var id = made[0].copy()
    var placed = made[1].copy()
    var first = made[2].copy()
    r.tick()
    var now = now_of(r)
    var failed = requeue_with(r, 3)
    failed.terminal = True
    var commits = r.store[].commit_stats().txns
    var beside = HistoryBeside()
    var outcome = fail_prepare(
        r, name, "the last failed prepare ends the job", id, failed, beside
    )
    expect_eq(
        r.store[].commit_stats().txns,
        commits + 1,
        name,
        "the end and the free took other than one commit",
    )
    var ended = outcome[0].copy()
    var freed = outcome[1].copy()
    var want_job = placed.copy()
    want_job.state = JobState.failed_to_start(StartFailure.ExclusiveNotReady)
    want_job.ended_at = Optional[StoreTime](now)
    want_job.result = Optional[JobResult]()
    want_job.retention_ends = Optional[StoreTime](
        now.saturating_add(Retention.DEFAULT.window_ns())
    )
    want_job.spec = placed.spec.digested()
    want_job.failed_prepares = 3
    want_job.prepare_bars = failed.prepare_bars.copy()
    want_job.attempt = first_ended(
        placed,
        now,
        attempt_end(
            AttemptOutcome.StartFailed,
            Optional[Int32](),
            None,
            Optional[StartFailure](StartFailure.ExclusiveNotReady),
        ),
        False,
    )
    check(
        ended == want_job,
        name,
        "the job did not end failed to start as an end writes it",
    )
    var want_freed = first.copy()
    want_freed.step = AllocationStep.Freed
    want_freed.freed_at = Optional[StoreTime](now)
    want_freed.end_reason = Optional[EndReason](EndReason.FailedPrepare)
    check(
        freed == want_freed,
        name,
        "the allocation is not freed with the failed prepare's reason",
    )
    check(job_of(r, id) == ended, name, "the job read is not the job returned")
    check(
        allocation_of(r, id) == freed,
        name,
        "the allocation read is not the allocation returned",
    )
    check(
        r.raw("usage/ended-id/" + id.as_str()) is not None,
        name,
        "the row beside the free was not written",
    )
    check(len(queue_of(r)) == 0, name, "the ended job is still queued")
    var entries = indexes_agree(r, name)
    check(entries, name, "the indexes differ from the scan")


def a_failed_prepare_refuses_what_the_requeue_refuses[
    B: Backend
](backend: B) raises:
    """A failed prepare is refused, and writes nothing and asks for no rows,
    for a job that is not placed, that does not need the whole host, whose
    cancel was asked for, whose allocation is releasing or freed or missing,
    and that does not exist; a job that fails its prepare asks for its rows
    once."""
    var name = String("a_failed_prepare_refuses_what_the_requeue_refuses")
    var r = rig(backend)
    var queued = r.queue_spec("fr-queued", whole_host_spec())
    var shared = r.placed("fr-share")
    var cancelling = placed_whole(r, "fr-cancel")[0].copy()
    request_cancel(r, name, cancelling)
    var freed = placed_whole(r, "fr-freed")[0].copy()
    free_absent(r, name, freed)
    var releasing = placed_whole(r, "fr-releasing")[0].copy()
    step_releasing(r, name, allocation_key(releasing))
    var no_row = placed_whole(r, "fr-no-row")[0].copy()
    r.delete_raw(allocation_key(no_row))
    var missing = job_id("fr-missing")

    var ids = List[JobId]()
    var refusals = List[JobStoreError]()
    ids.append(queued.copy())
    refusals.append(
        JobStoreError.unexpected_state(queued, JobState.Placed, JobState.Queued)
    )
    ids.append(shared.copy())
    refusals.append(
        JobStoreError.illegal_transition(
            shared, JobState.Placed, JobState.Queued
        )
    )
    ids.append(cancelling.copy())
    refusals.append(
        JobStoreError.illegal_transition(
            cancelling, JobState.Placed, JobState.Queued
        )
    )
    ids.append(freed.copy())
    refusals.append(
        JobStoreError.allocation_not_booked(freed, AllocationStep.Freed)
    )
    ids.append(releasing.copy())
    refusals.append(
        JobStoreError.allocation_not_booked(releasing, AllocationStep.Releasing)
    )
    ids.append(no_row.copy())
    refusals.append(JobStoreError.no_allocation(no_row))
    ids.append(missing.copy())
    refusals.append(JobStoreError.not_found(missing))

    var before = r.snapshot()
    var beside = CountingBeside()
    for i in range(len(ids)):
        var failed = FailedPrepare(
            1, OrderedMap[HostId, Exclusion](), False, None
        )
        expect_opt_eq(
            fail_prepare_refusal(r, ids[i], failed, beside),
            Optional[JobStoreError](refusals[i].copy()),
            name,
            ids[i].as_str() + " was not refused as it should be",
        )
    check(r.snapshot() == before, name, "a refused prepare wrote")
    expect_eq(beside.asked, 0, name, "a refused prepare asked for rows")

    var ready = placed_whole(r, "fr-ready")[0].copy()
    _ = fail_prepare(
        r,
        name,
        "a placed whole-host job fails its prepare",
        ready,
        requeue_with(r, 1),
        beside,
    )
    expect_eq(beside.asked, 1, name, "a failed prepare asked for its rows")
