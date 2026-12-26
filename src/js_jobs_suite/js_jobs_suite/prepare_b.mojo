# =============================================================================
# prepare_b.mojo: the last four checks of the failed and restarted prepare of
# a placed whole-host job.
#
# The port of the second half of crates/js-jobs/src/suite/prepare.rs:
# `a_failed_prepare_loses_to_a_change_of_either_row`,
# `a_failed_prepare_drops_its_mark_or_writes_nothing`,
# `a_restarted_prepare_moves_only_the_deadline` and
# `a_restarted_prepare_loses_to_a_change_of_either_row`. The first three checks
# of the file and the helpers are in prepare_a.mojo.
#
# Differences from the Rust code:
# - A race that Rust arms with a closure over `rig.other()` or over
#   `rig.store.inner()` is armed with a `Hook` (HOOKS.md, suite/prepare.rs:337,
#   :365, :411, :436, :588 and :613).
# - `rig.snapshot()` is compared whole (rows and commit counters), as Rust
#   compares the tuple.
# - A `Result` that Rust compares with `Err(x)` after `.map(drop)` is the
#   `Optional[JobStoreError]` the call raised, compared with `Some(x)`.
# =============================================================================

from js_state import StoreTime
from js_state_conformance import Backend
from js_types import JobId

from js_jobs.error import JobStoreError
from js_jobs.keys import allocation as allocation_key
from js_jobs.keys import mark as mark_key
from js_jobs.states import AllocationStep, JobState

from .common_attempts import allocation_of
from .common_marks import marked, rewrite, state_of
from .common_whole import injected, later, placed_whole, requeue_with
from .fixtures import job_id, whole_host_spec
from .harness import rig
from .hooks import Hook
from .prepare_a import (
    HistoryBeside,
    allocation_step,
    bytes_of_text,
    fail_prepare_refusal,
    free_absent,
    place_whole,
    raw_value_is,
    read_allocation,
    read_job,
    restart_prepare,
    restart_refusal,
    step_releasing,
)
from .say import check, expect_eq, expect_opt_eq


def a_failed_prepare_loses_to_a_change_of_either_row[
    B: Backend
](backend: B) raises:
    """A failed prepare whose commit fails writes nothing; one whose job or
    allocation another writer changed is stale and writes neither row. A store
    that applies the job's put and then fails the allocation's precondition
    leaves the job queued with its allocation still booked, which this check
    rejects."""
    var name = String("a_failed_prepare_loses_to_a_change_of_either_row")
    var r = rig(backend)
    var failing = placed_whole(r, "fl-failing")[0].copy()
    var before = r.snapshot()
    r.store[].fail_next()
    var beside = HistoryBeside()
    expect_opt_eq(
        fail_prepare_refusal(r, failing, requeue_with(r, 1), beside),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit did not answer the store's error",
    )
    check(r.snapshot() == before, name, "a failed commit wrote")

    var raced = placed_whole(r, "fl-allocation")[0].copy()
    var key = allocation_key(raced)
    var row = r.raw(key).value().value.copy()
    r.store[].before_next(rewrite(r, key))
    var answer = fail_prepare_refusal(r, raced, requeue_with(r, 1), beside)
    expect_opt_eq(
        state_of(r.jobs, raced),
        Optional[JobState](JobState.Placed),
        name,
        "the job was requeued without its allocation",
    )
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(raced)),
        name,
        "a failed prepare over a changed allocation was not stale",
    )
    check(
        raw_value_is(r, key, row),
        name,
        "the other writer's allocation row was written over",
    )
    check(
        r.raw("usage/ended-id/" + raced.as_str()) is None,
        name,
        "a row beside the free was written",
    )

    var cancelled_job = placed_whole(r, "fl-job")[0].copy()
    r.store[].before_next(Hook.request_cancel(cancelled_job))
    expect_opt_eq(
        fail_prepare_refusal(r, cancelled_job, requeue_with(r, 1), beside),
        Optional[JobStoreError](JobStoreError.stale(cancelled_job)),
        name,
        "a failed prepare over a changed job was not stale",
    )
    var job = read_job(r, name, cancelled_job)
    check(
        job is not None
        and job.value().state == JobState.Placed
        and job.value().cancel_requested
        and job.value().failed_prepares == 0,
        name,
        "the other writer's cancel was lost or the count written",
    )
    expect_opt_eq(
        allocation_step(r, name, cancelled_job),
        Optional[AllocationStep](AllocationStep.Booked),
        name,
        "the stale failed prepare freed the allocation",
    )


def a_failed_prepare_drops_its_mark_or_writes_nothing[
    B: Backend
](backend: B) raises:
    """A failed prepare drops a mark the job still had, and is stale, writing
    nothing, when that mark changed or a mark was written for a job that had
    none. A store that applies the job's and allocation's puts and then fails
    the mark's precondition leaves the job queued with its mark, which this
    check rejects."""
    var name = String("a_failed_prepare_drops_its_mark_or_writes_nothing")
    var r = rig(backend)
    var made = marked(r, "fm-marked")
    var marked_job = made[0].copy()
    place_whole(r, name, marked_job, "host-a")
    var key = mark_key(marked_job)
    var row = r.raw(key)
    r.store[].before_next(rewrite(r, key))
    var beside = HistoryBeside()
    var answer = fail_prepare_refusal(r, marked_job, requeue_with(r, 1), beside)
    expect_opt_eq(
        state_of(r.jobs, marked_job),
        Optional[JobState](JobState.Placed),
        name,
        "the job was requeued without its mark's delete",
    )
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(marked_job)),
        name,
        "a failed prepare over a changed mark was not stale",
    )
    var now_row = r.raw(key)
    check(
        (now_row is None and row is None)
        or (
            now_row is not None
            and row is not None
            and now_row.value().value == row.value().value
        ),
        name,
        "the mark was deleted without the failed prepare",
    )

    var unmarked = placed_whole(r, "fm-unmarked")[0].copy()
    r.store[].before_next(
        Hook.put(mark_key(unmarked), bytes_of_text("another writer"))
    )
    expect_opt_eq(
        fail_prepare_refusal(r, unmarked, requeue_with(r, 1), beside),
        Optional[JobStoreError](JobStoreError.stale(unmarked)),
        name,
        "a failed prepare that a new mark raced was not stale",
    )
    expect_opt_eq(
        state_of(r.jobs, unmarked),
        Optional[JobState](JobState.Placed),
        name,
        "the job was requeued though a mark was written",
    )
    expect_opt_eq(
        allocation_step(r, name, unmarked),
        Optional[AllocationStep](AllocationStep.Booked),
        name,
        "the stale failed prepare freed the allocation",
    )


def a_restarted_prepare_moves_only_the_deadline[
    B: Backend
](backend: B) raises:
    """The prepare of a placed whole-host job starts again with a new
    deadline, and nothing else changes (the job row included), in one commit;
    a second restart moves the deadline again. It is refused for a job that is
    not placed (a starting one among them), that does not need the whole host,
    and whose allocation is releasing, freed or missing, and for a job that
    does not exist; a failed commit writes nothing."""
    var name = String("a_restarted_prepare_moves_only_the_deadline")
    var r = rig(backend)
    var made = placed_whole(r, "rp")
    var id = made[0].copy()
    var placed = made[1].copy()
    var first = made[2].copy()
    r.tick()
    var deadline = later(r, 600)
    var commits = r.store[].commit_stats().txns
    var restarted = restart_prepare(
        r, name, "a placed whole-host job restarts its prepare", id, deadline
    )
    expect_eq(
        r.store[].commit_stats().txns,
        commits + 1,
        name,
        "the restart took other than one commit",
    )
    var want = first.copy()
    want.prepare_deadline = Optional[StoreTime](deadline)
    check(restarted == want, name, "the restart changed more than the deadline")
    check(
        allocation_of(r, id) == restarted,
        name,
        "the allocation read is not the allocation returned",
    )
    var job = read_job(r, name, id)
    check(
        job is not None and job.value() == placed,
        name,
        "the restart wrote the job",
    )

    r.tick()
    var again = later(r, 600)
    var moved = restart_prepare(r, name, "restarts", id, again)
    want = restarted.copy()
    want.prepare_deadline = Optional[StoreTime](again)
    check(moved == want, name, "a second restart did not move the deadline")

    var before = r.snapshot()
    var last = later(r, 900)
    r.store[].fail_next()
    expect_opt_eq(
        restart_refusal(r, id, last),
        Optional[JobStoreError](injected()),
        name,
        "a failed commit did not answer the store's error",
    )
    check(r.snapshot() == before, name, "a failed commit wrote")

    var queued = r.queue_spec("rp-queued", whole_host_spec())
    var shared = r.placed("rp-share")
    var starting = placed_whole(r, "rp-starting")[0].copy()
    try:
        _ = r.jobs.transition(starting, JobState.Placed, JobState.Starting)
    except e:
        raise Error(name + ": starts: " + String(e))
    var freed = placed_whole(r, "rp-freed")[0].copy()
    free_absent(r, name, freed)
    var releasing = placed_whole(r, "rp-releasing")[0].copy()
    step_releasing(r, name, allocation_key(releasing))
    var no_row = placed_whole(r, "rp-no-row")[0].copy()
    r.delete_raw(allocation_key(no_row))
    var missing = job_id("rp-missing")

    var ids = List[JobId]()
    var refusals = List[JobStoreError]()
    ids.append(queued.copy())
    refusals.append(
        JobStoreError.unexpected_state(queued, JobState.Placed, JobState.Queued)
    )
    ids.append(starting.copy())
    refusals.append(
        JobStoreError.unexpected_state(
            starting, JobState.Placed, JobState.Starting
        )
    )
    ids.append(shared.copy())
    refusals.append(JobStoreError.not_whole_host(shared))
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

    before = r.snapshot()
    for i in range(len(ids)):
        expect_opt_eq(
            restart_refusal(r, ids[i], deadline),
            Optional[JobStoreError](refusals[i].copy()),
            name,
            ids[i].as_str() + " was not refused as it should be",
        )
    check(r.snapshot() == before, name, "a refused restart wrote")


def a_restarted_prepare_loses_to_a_change_of_either_row[
    B: Backend
](backend: B) raises:
    """A restart whose job or allocation another writer changed is stale, and
    the deadline stays what it was. A store that applies the allocation's put
    and then fails the job's precondition moves the deadline of a job that
    changed, which this check rejects."""
    var name = String("a_restarted_prepare_loses_to_a_change_of_either_row")
    var r = rig(backend)
    var made = placed_whole(r, "rl-job")
    var cancelling = made[0].copy()
    var first = made[2].copy()
    r.store[].before_next(Hook.request_cancel(cancelling))
    var answer = restart_refusal(r, cancelling, later(r, 900))
    var allocation = read_allocation(r, name, cancelling)
    check(
        allocation is not None
        and (
            (
                allocation.value().prepare_deadline is None
                and first.prepare_deadline is None
            )
            or (
                allocation.value().prepare_deadline is not None
                and first.prepare_deadline is not None
                and allocation.value().prepare_deadline.value()
                == first.prepare_deadline.value()
            )
        ),
        name,
        "the deadline moved though the job changed",
    )
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(cancelling)),
        name,
        "a restart over a changed job was not stale",
    )

    var raced = placed_whole(r, "rl-allocation")[0].copy()
    var key = allocation_key(raced)
    var row = r.raw(key).value().value.copy()
    r.store[].before_next(rewrite(r, key))
    var last = later(r, 900)
    expect_opt_eq(
        restart_refusal(r, raced, last),
        Optional[JobStoreError](JobStoreError.stale(raced)),
        name,
        "a restart over a changed allocation was not stale",
    )
    check(
        raw_value_is(r, key, row),
        name,
        "the other writer's allocation row was written over",
    )
