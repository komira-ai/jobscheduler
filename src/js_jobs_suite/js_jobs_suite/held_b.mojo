# =============================================================================
# held_b.mojo: the second half of the checks of the requeue after a start a
# host refused (`JobStore.requeue_held`): the requeue that loses to a change of
# either row, the capacity refusal and the bundle-pending refusal.
#
# The port of the second half of crates/js-jobs/src/suite/held.rs: the checks
# `a_held_refusal_loses_to_a_change_of_either_row`,
# `a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list` and
# `a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list`. The
# helpers are those of held_a.mojo.
#
# Differences from the Rust code:
# - The other writer of the second case is the hook `Hook.request_cancel`, run
#   before the requeue's commit; `rewrite` of marks.rs is
#   `common_marks.rewrite`.
# - The pairs Rust compares in one `assert_eq!` are compared field by field with
#   `==`; the message does not print them.
# - Struct update syntax (`..placed`, `..held_on_a(&rig)`) is a copy with the
#   named fields set.
# =============================================================================

from js_jobs.error import JobStoreError
from js_jobs.keys import allocation as allocation_key
from js_jobs.states import AllocationStep, EndReason, JobState
from js_jobs.store.held import RequeuedFor
from js_jobs.store.jobs import NoRows
from js_state import StoreTime
from js_state_conformance import Backend
from js_types import HostId

from .common_attempts import allocation_of, job_of
from .common_marks import now, rewrite, state_of
from .common_whole import injected
from .fixtures import host, share
from .harness import rig as make_rig
from .held_a import (
    HistoryRows,
    dispatch_of,
    held_on_a,
    hosts1,
    hosts2,
    plain_requeue,
    queue_after,
    requeue_error,
    requeued,
)
from .hooks import Hook
from .say import check, expect_eq, expect_opt_eq


def a_held_refusal_loses_to_a_change_of_either_row[B: Backend](backend: B) raises:
    """A requeue whose commit fails writes nothing; one whose job or allocation
    another writer changed is stale and writes neither row nor the rows beside.
    A store that applies the job's put and then fails the allocation's
    precondition leaves the job queued with its allocation still booked, which
    this check rejects. Catches a requeue that writes after its commit failed,
    and one that writes over a row another writer changed."""
    var name = String("a_held_refusal_loses_to_a_change_of_either_row")
    var rig = make_rig(backend)
    var failing = rig.placed("hl-failing")
    var before = rig.snapshot()
    rig.store[].fail_next()
    var history_rows = HistoryRows()
    expect_opt_eq(
        requeue_error(rig.jobs, failing, held_on_a(rig), history_rows),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit did not answer the store's error",
    )
    check(rig.snapshot() == before, name, "a failed commit wrote")

    var raced = rig.placed("hl-allocation")
    var key = allocation_key(raced)
    var written = rig.raw(key)
    check(written is not None, name, "the allocation row was written")
    var row = written.value().value.copy()
    rig.store[].before_next(rewrite(rig, key))
    expect_opt_eq(
        requeue_error(rig.jobs, raced, held_on_a(rig), history_rows),
        Optional[JobStoreError](JobStoreError.stale(raced.copy())),
        name,
        (
            "a requeue over a changed allocation was not stale, or requeued"
            " the job"
        ),
    )
    var raced_state = state_of(rig.jobs, raced)
    check(
        raced_state is not None and raced_state.value() == JobState.Placed,
        name,
        (
            "a requeue over a changed allocation was not stale, or requeued"
            " the job"
        ),
    )
    var after = rig.raw(key)
    check(
        after is not None and after.value().value == row,
        name,
        "the other writer's allocation row was written over",
    )
    check(
        rig.raw(String("usage/ended-id/") + raced.as_str()) is None,
        name,
        "a row beside the free was written",
    )

    var cancelled = rig.placed("hl-job")
    rig.store[].before_next(Hook.request_cancel(cancelled))
    expect_opt_eq(
        requeue_error(rig.jobs, cancelled, held_on_a(rig), history_rows),
        Optional[JobStoreError](JobStoreError.stale(cancelled.copy())),
        name,
        "a requeue over a changed job was not stale",
    )
    var job = job_of(rig, cancelled)
    check(
        job.state == JobState.Placed
        and job.cancel_requested
        and len(job.held_refusals) == 0,
        name,
        "the other writer's cancel was lost or the refusal written",
    )
    check(
        allocation_of(rig, cancelled).step == AllocationStep.Booked,
        name,
        "the stale requeue freed the allocation",
    )


def a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list[
    B: Backend
](backend: B) raises:
    """A job whose start `host-a` refused for capacity goes back to queued as
    after a held refusal (its submit time kept, its allocation freed with
    `Refused` at once, its start gone from the dispatch queue with no stop, the
    bars and the note given, no failed prepare counted) but the host is
    appended to its capacity refusals and not to its held refusals. A later
    held refusal on another host is appended to the held refusals and leaves
    the capacity refusals as they were, a second capacity refusal follows the
    first in order, and a refusal for the input provider's wait on a fourth
    host requeues the job and appends that host to its input refusals alone.
    Catches the host written to the wrong list, and one list overwriting
    another."""
    var name = String(
        "a_capacity_refusal_requeues_the_job_and_names_the_host_in_its_own_list"
    )
    var rig = make_rig(backend)
    var id = rig.placed("cr-first")
    rig.tick()
    var placed = job_of(rig, id)
    var first = allocation_of(rig, id)
    var at = now(rig)
    var requeue = held_on_a(rig)
    requeue.refused = RequeuedFor.Capacity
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
    var want = placed.copy()
    want.state = JobState.Queued
    want.host = Optional[HostId]()
    want.placed_at = Optional[StoreTime]()
    want.prepare_bars = requeue.prepare_bars.copy()
    want.capacity_refusals = hosts1("host-a")
    want.queue = queue_after(placed, requeue, at)
    check(
        queued == want,
        name,
        (
            "the job is not queued with the host in its capacity refusals, and"
            " nothing else"
        ),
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
    expect_eq(
        dispatch_of(rig, "host-a"),
        String("[]"),
        name,
        "the start was left in the dispatch queue or a stop was queued",
    )

    var no_rows = NoRows()
    rig.tick()
    try:
        _ = rig.jobs.place(id, host("host-b"), share())
    except e:
        raise Error("placed again: " + String(e))
    var after_held = requeued(
        rig.jobs,
        id,
        plain_requeue(RequeuedFor.Held),
        no_rows,
        "a held refusal requeues",
    )[0].copy()
    check(
        after_held.held_refusals == hosts1("host-b")
        and after_held.capacity_refusals == hosts1("host-a"),
        name,
        (
            "a held refusal changed the capacity refusals or went to the wrong"
            " list"
        ),
    )

    rig.tick()
    try:
        _ = rig.jobs.place(id, host("host-c"), share())
    except e:
        raise Error("placed again: " + String(e))
    var twice = requeued(
        rig.jobs,
        id,
        plain_requeue(RequeuedFor.Capacity),
        no_rows,
        "a second capacity refusal requeues",
    )[0].copy()
    check(
        twice.held_refusals == hosts1("host-b")
        and twice.capacity_refusals == hosts2("host-a", "host-c"),
        name,
        "the second capacity refusal did not follow the first",
    )
    check(
        len(twice.input_refusals) == 0,
        name,
        "an input refusal was written",
    )

    rig.tick()
    try:
        _ = rig.jobs.place(id, host("host-d"), share())
    except e:
        raise Error("placed again: " + String(e))
    var waited = requeued(
        rig.jobs,
        id,
        plain_requeue(RequeuedFor.Input),
        no_rows,
        "an input refusal requeues",
    )
    check(
        waited[0].state == JobState.Queued
        and waited[0].held_refusals == hosts1("host-b")
        and waited[0].capacity_refusals == hosts2("host-a", "host-c")
        and waited[0].input_refusals == hosts1("host-d")
        and waited[1].end_reason is not None
        and waited[1].end_reason.value() == EndReason.Refused,
        name,
        (
            "the input refusal did not requeue the job into its own list"
            " alone"
        ),
    )


def a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list[
    B: Backend
](backend: B) raises:
    """A job whose start `host-a` refused while it fetches the job's bundle
    goes back to queued as after a held refusal (its allocation freed with
    `Refused` at once, its start gone from the dispatch queue with no stop, the
    bars and the note given, no failed prepare counted), and the host is
    appended to neither its held refusals nor its capacity refusals, which keep
    what earlier refusals wrote. Catches a bundle-pending refusal counted as a
    held or a capacity one, and one that clears the lists."""
    var name = String(
        "a_bundle_pending_refusal_requeues_the_job_and_names_the_host_in_no_list"
    )
    var rig = make_rig(backend)
    var id = rig.placed("bp-first")
    rig.tick()
    var no_rows = NoRows()
    _ = requeued(
        rig.jobs,
        id,
        plain_requeue(RequeuedFor.Capacity),
        no_rows,
        "a capacity refusal requeues",
    )
    rig.tick()
    try:
        _ = rig.jobs.place(id, host("host-a"), share())
    except e:
        raise Error("placed again: " + String(e))
    var placed = job_of(rig, id)
    var booked = allocation_of(rig, id)
    var at = now(rig)
    var requeue = held_on_a(rig)
    requeue.refused = RequeuedFor.BundlePending
    var history_rows = HistoryRows()
    var done = requeued(
        rig.jobs,
        id,
        requeue.copy(),
        history_rows,
        "a bundle-pending refusal requeues",
    )
    var queued = done[0].copy()
    var freed = done[1].copy()
    var want = placed.copy()
    want.state = JobState.Queued
    want.host = Optional[HostId]()
    want.placed_at = Optional[StoreTime]()
    want.prepare_bars = requeue.prepare_bars.copy()
    want.queue = queue_after(placed, requeue, at)
    check(
        queued == want,
        name,
        "the job is not queued with its lists as they were, and nothing else",
    )
    check(
        len(queued.held_refusals) == 0
        and queued.capacity_refusals == hosts1("host-a"),
        name,
        "the bundle-pending refusal changed a refusal list",
    )
    var want_freed = booked.copy()
    want_freed.step = AllocationStep.Freed
    want_freed.freed_at = Optional[StoreTime](at)
    want_freed.end_reason = Optional[EndReason](EndReason.Refused)
    check(
        freed == want_freed,
        name,
        "the allocation is not freed with the refusal's reason",
    )
    expect_eq(
        dispatch_of(rig, "host-a"),
        String("[]"),
        name,
        "the start was left in the dispatch queue or a stop was queued",
    )
