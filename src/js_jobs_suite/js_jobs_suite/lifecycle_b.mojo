# =============================================================================
# lifecycle_b.mojo: a job's end and its cancel (the last three checks of
# lifecycle.rs; lifecycle_a.mojo has the moves and the allocation's steps).
#
# The port of crates/js-jobs/src/suite/lifecycle.rs: `ending_a_placed_job_moves_
# its_allocation_to_releasing_in_the_same_commit`, `cancel_of_a_queued_job_is_
# immediate_and_of_a_placed_job_is_an_intent` and `cancel_twice_is_cancel_once`.
#
# Differences from the Rust code:
# - A failed assertion raises `Error("<name>: <what>")`; a refused store call
#   raises `Error("<name>: <what>: <error>")`.
# - The second writer of the stale end is a `Hook` (`Hook.put`) the interference
#   runs before the end's commit, with the row's bytes read when the hook is
#   built (HOOKS.md, suite/lifecycle.rs:272).
# - Rust's `{state:?}` is `String(state)` (the `JobState` Debug text).
# - The arrays of `(id, state)` and `(key, id)` pairs of Rust's loops are two
#   lists, built in the order Rust evaluates the array.
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.error import JobStoreError
from js_jobs.record_rows import AllocationRecord
from js_jobs.result import JobEnd
from js_jobs.states import (
    AllocationStep,
    JobState,
    ResultReason,
    StartFailure,
)
from js_state_conformance import Backend
from js_types import JobId

from .common_whole import injected
from .fixtures import cancelled, exited, job_id
from .harness import Rig, rig as open_rig
from .hooks import Hook
from .jobs_ops import (
    cancel_ok,
    end_err,
    end_ok,
    expect_error,
    move_ok,
    read_allocation,
    read_job,
    release_ok,
)
from .say import check, expect_opt_eq


def _step_of(allocation: Optional[AllocationRecord]) -> Optional[AllocationStep]:
    """The step of `allocation`, if there is one."""
    if allocation is None:
        return Optional[AllocationStep]()
    return Optional[AllocationStep](allocation.value().step)


def ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit[
    B: Backend
](backend: B) raises:
    """Ending a placed job moves its booked allocation to releasing in the same
    commit. When the commit fails, or the allocation changes before it, the job
    does not end either. An end with no allocation, or one already releasing,
    moves the job alone."""
    var name = String(
        "ending_a_placed_job_moves_its_allocation_to_releasing_in_the_same_commit"
    )
    var rig = open_rig(backend)
    var id = rig.placed("v")
    var commits = rig.store[].commit_stats().txns
    var ended = end_ok(rig, name, "a placed job is cancelled", id, cancelled())
    check(
        rig.store[].commit_stats().txns == commits + 1,
        name,
        "the end and the release took more than one commit",
    )
    check(ended.ended_at is not None, name, "the end has no time")
    var stored = read_job(rig, name, id)
    check(
        stored is not None and stored.value() == ended,
        name,
        "the end is not what the store holds",
    )
    var step = _step_of(read_allocation(rig, name, id))
    check(
        step is not None and step.value() == AllocationStep.Releasing,
        name,
        "the allocation was not moved to releasing",
    )

    var failing = rig.placed("v-failing")
    var before = rig.snapshot()
    rig.store[].fail_next()
    expect_error(
        end_err(rig, failing, JobEnd.lost()),
        injected(),
        name,
        "a failed commit is not the store's error",
    )
    check(rig.snapshot() == before, name, "a failed end changed the store")

    # A second writer rewrites the allocation after the end read it: the
    # transaction's last precondition fails, after the job's own put.
    var raced = rig.placed("v-raced")
    var row = rig.raw("alloc/v-raced")
    if row is None:
        raise Error(name + ": an allocation")
    rig.store[].before_next(
        Hook.put("alloc/v-raced", row.value().value.copy())
    )
    var answer = end_err(rig, raced, JobEnd.lost())
    var raced_job = read_job(rig, name, raced)
    check(
        raced_job is not None and raced_job.value().state == JobState.Placed,
        name,
        "the job ended without its allocation",
    )
    expect_error(
        answer,
        JobStoreError.stale(raced),
        name,
        "an end over a changed allocation was not stale",
    )
    var raced_step = _step_of(read_allocation(rig, name, raced))
    check(
        raced_step is not None
        and raced_step.value() == AllocationStep.Booked,
        name,
        "the stale end moved the allocation",
    )

    var queued = rig.queue("v-queued")
    var gave_up = end_ok(
        rig,
        name,
        "a queued job fails to start",
        queued,
        JobEnd.failed_to_start(StartFailure.NoCapacity),
    )
    check(gave_up.ended_at is not None, name, "the end has no time")
    check(
        read_allocation(rig, name, queued) is None,
        name,
        "an end with no allocation made one",
    )

    var intent = rig.running("v-intent")
    _ = cancel_ok(rig, name, "an intent", intent)
    var releasing = release_ok(rig, name, "releases", intent)
    _ = end_ok(rig, name, "the host reports it stopped", intent, cancelled())
    check(
        _opt_eq(
            read_allocation(rig, name, intent),
            Optional[AllocationRecord](releasing^),
        ),
        name,
        "an allocation already releasing was written again",
    )


def cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent[
    B: Backend
](backend: B) raises:
    """A queued job's cancel ends it at once; a placed, starting or running
    job's cancel records the intent and nothing else."""
    var name = String(
        "cancel_of_a_queued_job_is_immediate_and_of_a_placed_job_is_an_intent"
    )
    var rig = open_rig(backend)
    var queued = rig.queue("x")
    rig.tick()
    var done = cancel_ok(rig, name, "a queued job cancels", queued)
    check(
        done.state == JobState.Cancelled
        and done.cancel_requested
        and done.ended_at is not None
        and done.cancel_requested_at is not None,
        name,
        "a queued job was not cancelled at once",
    )
    check(
        done.result is not None
        and done.result.value().reason == ResultReason.Cancelled
        and done.result.value().exit_code is None
        and done.retention_ends is not None,
        name,
        "a queued job was cancelled without its result or retention end",
    )
    var stored = read_job(rig, name, queued)
    check(
        stored is not None and stored.value() == done,
        name,
        "the cancel is not what the store holds",
    )
    check(
        read_allocation(rig, name, queued) is None,
        name,
        "a cancel of a queued job made an allocation",
    )

    var starting = rig.placed("x-starting")
    _ = move_ok(
        rig, name, "starting", starting, JobState.Placed, JobState.Starting
    )
    var ids = List[JobId]()
    var states = List[JobState]()
    ids.append(rig.placed("x-placed"))
    states.append(JobState.Placed)
    ids.append(starting^)
    states.append(JobState.Starting)
    ids.append(rig.running("x-running"))
    states.append(JobState.Running)
    for i in range(len(ids)):
        var id = ids[i].copy()
        var state = states[i]
        var allocation = read_allocation(rig, name, id)
        rig.tick()
        var intent = cancel_ok(rig, name, "a live job cancels", id)
        check(
            intent.state == state
            and intent.cancel_requested
            and intent.ended_at is None
            and intent.cancel_requested_at is not None
            and intent.result is None
            and intent.retention_ends is None,
            name,
            "a cancel of a " + String(state) + " job is not an intent alone",
        )
        var after = read_job(rig, name, id)
        check(
            after is not None and after.value() == intent,
            name,
            "the intent is not what the store holds",
        )
        check(
            _opt_eq(read_allocation(rig, name, id), allocation),
            name,
            "a cancel intent changed the allocation of a "
            + String(state)
            + " job",
        )


def cancel_twice_is_cancel_once[B: Backend](backend: B) raises:
    """A second cancel of a placed job, of a queued (so cancelled) one and of
    an ended one answers the job as it is and writes nothing."""
    var name = String("cancel_twice_is_cancel_once")
    var rig = open_rig(backend)
    var ended = rig.running("y-ended")
    _ = end_ok(rig, name, "ends", ended, exited(1))
    var keys = List[String]()
    var ids = List[JobId]()
    keys.append("job/y")
    ids.append(rig.placed("y"))
    keys.append("job/y-queued")
    ids.append(rig.queue("y-queued"))
    keys.append("job/y-ended")
    ids.append(ended^)
    for i in range(len(ids)):
        var id = ids[i].copy()
        var first = cancel_ok(rig, name, "a cancel answers", id)
        var before = rig.raw(keys[i])
        rig.tick()
        var second = cancel_ok(rig, name, "a cancel answers", id)
        check(
            second == first,
            name,
            "the second cancel of " + String(id) + " answered otherwise",
        )
        expect_opt_eq(
            rig.raw(keys[i]),
            before,
            name,
            "the second cancel of " + String(id) + " wrote the row",
        )
    var last = read_job(rig, name, job_id("y-ended"))
    if last is None:
        raise Error(name + ": present")
    check(
        last.value().state == JobState.Failed
        and not last.value().cancel_requested,
        name,
        "a cancel of an ended job changed it",
    )
