# =============================================================================
# lifecycle_a.mojo: a job's moves and its allocation's steps from booked to
# freed (the first four checks of lifecycle.rs; lifecycle_b.mojo has the end
# and the cancel).
#
# The port of crates/js-jobs/src/suite/lifecycle.rs: `a_freed_allocation_row_is_
# kept_as_history`, `free_twice_keeps_the_first_reason`, `an_ended_job_cannot_
# move_again` and `releasing_needs_an_end_or_a_cancel`.
#
# Differences from the Rust code:
# - A failed assertion raises `Error("<name>: <what>")`; a refused store call
#   raises `Error("<name>: <what>: <error>")`.
# - The restart of `a_freed_allocation_row_is_kept_as_history` is
#   `Rig.restart(backend)`, which opens a new job store over the restarted
#   store, where Rust destructures the rig and builds one by hand.
# - Rust's `{next:?}` is `String(next)` (the `JobState` Debug text).
# - Optional values compare with `_opt_eq`, and records with `==`, through
#   `check` (the records have no text to put in the message).
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.error import JobStoreError
from js_jobs.record import HostBooking
from js_jobs.record_rows import AllocationRecord
from js_jobs.states import AllocationStep, EndReason, JobState, StartFailure
from js_state_conformance import Backend

from .fixtures import cancelled, exited, host, job_id
from .harness import Rig, rig as open_rig
from .jobs_ops import (
    booked,
    cancel_err,
    cancel_ok,
    end_ok,
    expect_error,
    free_err,
    free_ok,
    move_err,
    read_allocation,
    read_job,
    release_err,
    release_ok,
    requeue_err,
)
from .say import check, expect_opt_eq


def a_freed_allocation_row_is_kept_as_history[B: Backend](backend: B) raises:
    """An allocation released and freed after its job ended is kept, freed,
    with its time and reason, books nothing, and is still there after the
    backend restarts."""
    var name = String("a_freed_allocation_row_is_kept_as_history")
    var rig = open_rig(backend)
    var id = rig.running("k")
    rig.tick()
    var ended = end_ok(rig, name, "the job ends", id, exited(0))
    var releasing = release_ok(
        rig, name, "an ended job's allocation releases", id
    )
    check(
        releasing.step == AllocationStep.Releasing,
        name,
        "the end did not release the allocation",
    )
    var booking = HostBooking(
        cpu_millis=2000,
        memory_bytes=UInt64(1) << 30,
        disk_bytes=UInt64(1) << 32,
        accelerators=1,
        open_files=0,
        whole_host=False,
        allocations=1,
    )
    check(
        booked(rig, name, "reads the booking", host("host-a")) == booking,
        name,
        "a releasing allocation stopped booking",
    )
    rig.tick()
    var freed = free_ok(
        rig, name, "the allocation frees", id, EndReason.Exited
    )
    check(
        freed.step == AllocationStep.Freed
        and freed.end_reason is not None
        and freed.end_reason.value() == EndReason.Exited,
        name,
        "the free is not recorded",
    )
    check(
        freed.freed_at is not None
        and releasing.created_at < freed.freed_at.value(),
        name,
        "the free has no time after the booking",
    )
    check(
        _opt_eq(
            read_allocation(rig, name, id),
            Optional[AllocationRecord](freed.copy()),
        ),
        name,
        "the freed row is not kept",
    )
    check(
        booked(rig, name, "reads the booking", host("host-a"))
        == HostBooking.default(),
        name,
        "a freed allocation still books",
    )

    rig.restart(backend)
    check(
        _opt_eq(
            read_allocation(rig, name, id),
            Optional[AllocationRecord](freed.copy()),
        ),
        name,
        "the history did not survive a restart",
    )
    var job = read_job(rig, name, id)
    check(
        job is not None and job.value() == ended,
        name,
        "the ended job did not survive a restart",
    )


def free_twice_keeps_the_first_reason[B: Backend](backend: B) raises:
    """Freeing a freed allocation answers it as it is, unwritten: the first
    reason stands. A booked allocation frees directly; a job with no allocation
    has none to free."""
    var name = String("free_twice_keeps_the_first_reason")
    var rig = open_rig(backend)
    var id = rig.placed("t")
    _ = end_ok(rig, name, "ends", id, cancelled())
    var first = free_ok(rig, name, "frees", id, EndReason.Cancelled)
    var before = rig.raw("alloc/t")
    rig.tick()
    var second = free_ok(
        rig, name, "a second free answers", id, EndReason.HostAbsent
    )
    check(second == first, name, "the second free changed the allocation")
    expect_opt_eq(
        rig.raw("alloc/t"), before, name, "the second free wrote the row"
    )

    var absent = rig.placed("t-absent")
    var freed = free_ok(
        rig, name, "a booked allocation frees", absent, EndReason.HostAbsent
    )
    check(
        freed.step == AllocationStep.Freed
        and freed.end_reason is not None
        and freed.end_reason.value() == EndReason.HostAbsent,
        name,
        "a booked allocation did not free",
    )

    var queued = rig.queue("t-queued")
    expect_error(
        free_err(rig, queued, EndReason.Exited),
        JobStoreError.no_allocation(queued),
        name,
        "a job with no allocation freed one",
    )


def an_ended_job_cannot_move_again[B: Backend](backend: B) raises:
    """An ended job is refused every move, with nothing written; so is a move
    from a state the job is not in, a move the design does not name, and a move
    of a job that does not exist."""
    var name = String("an_ended_job_cannot_move_again")
    var rig = open_rig(backend)
    var id = rig.running("u")
    _ = end_ok(rig, name, "ends", id, exited(0))
    var before = rig.snapshot()
    var nexts = List[JobState]()
    nexts.append(JobState.Running)
    nexts.append(JobState.Failed)
    nexts.append(JobState.Cancelled)
    nexts.append(JobState.Lost)
    nexts.append(JobState.failed_to_start(StartFailure.AgentRefused))
    nexts.append(JobState.Queued)
    for i in range(len(nexts)):
        var next = nexts[i]
        expect_error(
            move_err(rig, id, JobState.Succeeded, next),
            JobStoreError.illegal_transition(id, JobState.Succeeded, next),
            name,
            "an ended job moved to " + String(next),
        )
    expect_error(
        move_err(rig, id, JobState.Running, JobState.Failed),
        JobStoreError.unexpected_state(
            id, JobState.Running, JobState.Succeeded
        ),
        name,
        "a move from a state the job is not in",
    )
    check(rig.snapshot() == before, name, "a refused move wrote")

    var placed = rig.placed("u-placed")
    before = rig.snapshot()
    var placed_nexts = List[JobState]()
    placed_nexts.append(JobState.Queued)
    placed_nexts.append(JobState.Placed)
    placed_nexts.append(JobState.Running)
    for i in range(len(placed_nexts)):
        var next = placed_nexts[i]
        expect_error(
            move_err(rig, placed, JobState.Placed, next),
            JobStoreError.illegal_transition(placed, JobState.Placed, next),
            name,
            "a placed job moved to " + String(next),
        )
    check(rig.snapshot() == before, name, "a refused move wrote")

    var missing = job_id("u-missing")
    var not_found = JobStoreError.not_found(missing)
    expect_error(
        move_err(rig, missing, JobState.Queued, JobState.Cancelled),
        not_found,
        name,
        "a missing job moved",
    )
    expect_error(
        cancel_err(rig, missing),
        not_found,
        name,
        "a missing job was cancelled",
    )
    expect_error(
        requeue_err(rig, missing),
        not_found,
        name,
        "a missing job was requeued",
    )


def releasing_needs_an_end_or_a_cancel[B: Backend](backend: B) raises:
    """An allocation is released only once its job ended or was asked to
    cancel; releasing twice is releasing once, and a freed allocation stays
    freed. A job with no allocation, or none at all, is refused."""
    var name = String("releasing_needs_an_end_or_a_cancel")
    var rig = open_rig(backend)
    var id = rig.running("z")
    var before = rig.snapshot()
    expect_error(
        release_err(rig, id),
        JobStoreError.not_releasable(id),
        name,
        "a running job's allocation was released",
    )
    check(rig.snapshot() == before, name, "a refused release wrote")

    _ = cancel_ok(rig, name, "an intent", id)
    var releasing = release_ok(
        rig, name, "a cancelled job's allocation releases", id
    )
    check(
        releasing.step == AllocationStep.Releasing,
        name,
        "the allocation is not releasing",
    )
    var row = rig.raw("alloc/z")
    var again = release_ok(rig, name, "a second release answers", id)
    check(again == releasing, name, "a second release answered otherwise")
    expect_opt_eq(
        rig.raw("alloc/z"), row, name, "a second release wrote the row"
    )
    var freed = free_ok(rig, name, "frees", id, EndReason.Cancelled)
    var after = release_ok(rig, name, "a freed allocation answers", id)
    check(after == freed, name, "a freed allocation was released again")

    var queued = rig.queue("z-queued")
    expect_error(
        release_err(rig, queued),
        JobStoreError.no_allocation(queued),
        name,
        "a job with no allocation released one",
    )
    var missing = job_id("z-missing")
    expect_error(
        release_err(rig, missing),
        JobStoreError.not_found(missing),
        name,
        "a missing job released",
    )
