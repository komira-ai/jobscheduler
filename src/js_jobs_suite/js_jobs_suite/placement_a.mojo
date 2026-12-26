# =============================================================================
# placement_a.mojo: placement and its allocation: that the two rows commit
# together, that a failed commit writes nothing, and what a placement refuses.
#
# The port of the first four checks of crates/js-jobs/src/suite/placement.rs:
# `placement_and_allocation_commit_together`, `a_failed_commit_changes_nothing`,
# `place_on_a_job_that_changed_is_stale` and
# `place_refuses_a_job_that_is_not_queued_or_still_booked`. The other checks of
# the file are in placement_b.mojo, the calls they share in
# placement_support.mojo, and `injected` is `common_whole.injected`.
#
# Differences from the Rust code:
# - The table of ten operations of `a_failed_commit_changes_nothing` (Rust's
#   boxed closures) is `_NAMES`, the labels, and `_operate`, which runs the
#   operation of one index through the check's own job store and answers the
#   error it refused with.
# - Every message that Rust prefixes with the check's name is prefixed in the
#   same way; an answer that Rust compares as a whole `Result` is compared as
#   the error that was raised (`Optional[JobStoreError]`).
# - A hook (hooks.mojo) takes the place of the closure that writes through a
#   second handle of the store.
# - The fresh store of the last part of `a_failed_commit_changes_nothing` is a
#   `Shared[B.S]` wrapped by an `Interfere`, as `rig` makes one.
# =============================================================================

from std.memory import ArcPointer

from clock import ManualClock
from js_state import Versioned
from js_state_conformance import Backend
from js_types import JobId

from js_jobs.codec.tags import ALLOC_JOB, ALLOC_STEP
from js_jobs.codec.fixtures import set_field
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.keys import SCHEMA
from js_jobs.record import Booked
from js_jobs.states import AllocationStep, EndReason, JobState
from js_jobs.store.job_store import JobStore
from js_jobs.store.jobs import NewJob

from .common_whole import injected
from .fixtures import (
    cancelled,
    exited,
    full_spec,
    host,
    job_id,
    share,
    whole_host_spec,
)
from .harness import Rig, rig as open_rig
from .hooks import Hook
from .interfere import Interfere
from .nodes_support import bytes_of
from .placement_support import (
    allocation_of_id,
    end_of,
    job_of_id,
    place_error,
    place_of,
)
from .say import check, expect_eq, expect_opt_eq
from .shared import Shared


def placement_and_allocation_commit_together[B: Backend](backend: B) raises:
    """The job becomes placed and its allocation is written in one commit: when
    the commit fails, or when the allocation row's precondition fails after the
    job's row in the same transaction, neither row is written. Catches a
    placement that writes the job without its allocation (or the allocation
    without the job) when one of the two writes is refused."""
    var name = String("placement_and_allocation_commit_together")
    var rig = open_rig(backend)
    var id = rig.queue("p")
    rig.store[].fail_next()
    var failed = place_error(rig.jobs, id, host("host-a"), share())
    expect_opt_eq(
        failed,
        Optional[JobStoreError](injected()),
        name,
        "a failed commit is not the store's error",
    )
    var job = job_of_id(rig.jobs, id)
    check(
        job.state == JobState.Queued and job.host is None,
        name,
        "a failed placement changed the job",
    )
    check(
        allocation_of_id(rig.jobs, id) is None,
        name,
        "a failed placement left an allocation",
    )

    # A second writer takes the allocation's row after the placement read it
    # absent: the transaction's last precondition fails, after the job's own
    # put.
    id = rig.queue("q")
    rig.store[].before_next(
        Hook.put(String("alloc/q"), bytes_of("another writer"))
    )
    var raced = place_error(rig.jobs, id, host("host-a"), share())
    job = job_of_id(rig.jobs, id)
    check(
        job.state == JobState.Queued and job.host is None,
        name,
        "the job was placed without its allocation",
    )
    expect_opt_eq(
        raced,
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "a placement over a taken allocation",
    )
    var row = rig.raw("alloc/q")
    check(
        row is not None and row.value().value == bytes_of("another writer"),
        name,
        "the allocation row was written over",
    )


comptime _OPERATIONS: Int = 10


def _label(which: Int) -> String:
    """What operation number `which` of `a_failed_commit_changes_nothing`
    does."""
    if which == 0:
        return "an insert with an id"
    if which == 1:
        return "an insert with a minted id"
    if which == 2:
        return "a placement"
    if which == 3:
        return "a move"
    if which == 4:
        return "an end"
    if which == 5:
        return "a cancel of a queued job"
    if which == 6:
        return "a cancel of a running job"
    if which == 7:
        return "marking releasing"
    if which == 8:
        return "a free"
    return "a requeue"


struct _Jobs(Copyable, Movable):
    """The jobs `a_failed_commit_changes_nothing` runs its operations on."""

    var queued: JobId
    var placed: JobId
    var running: JobId
    var ended: JobId
    var cancelling: JobId
    var whole: JobId

    def __init__(
        out self,
        var queued: JobId,
        var placed: JobId,
        var running: JobId,
        var ended: JobId,
        var cancelling: JobId,
        var whole: JobId,
    ):
        self.queued = queued^
        self.placed = placed^
        self.running = running^
        self.ended = ended^
        self.cancelling = cancelling^
        self.whole = whole^


def _operate[
    B: Backend
](rig: Rig[B], jobs: _Jobs, which: Int) -> Optional[JobStoreError]:
    """Runs operation number `which` and answers the error it refused with,
    or nothing when it succeeded."""
    try:
        if which == 0:
            _ = rig.jobs.insert_queued(
                NewJob(
                    id=Optional[JobId](job_id("f-new")),
                    spec=full_spec(),
                    priority=0,
                    client=None,
                )
            )
        elif which == 1:
            _ = rig.jobs.insert_queued(
                NewJob(
                    id=Optional[JobId](),
                    spec=full_spec(),
                    priority=0,
                    client=None,
                )
            )
        elif which == 2:
            _ = rig.jobs.place(jobs.queued, host("host-a"), share())
        elif which == 3:
            _ = rig.jobs.transition(
                jobs.placed, JobState.Placed, JobState.Starting
            )
        elif which == 4:
            _ = rig.jobs.end_job(jobs.running, exited(1))
        elif which == 5:
            _ = rig.jobs.request_cancel(jobs.queued)
        elif which == 6:
            _ = rig.jobs.request_cancel(jobs.running)
        elif which == 7:
            _ = rig.jobs.mark_releasing(jobs.cancelling)
        elif which == 8:
            _ = rig.jobs.free(jobs.ended, EndReason.Cancelled)
        else:
            _ = rig.jobs.requeue_failed_prepare(jobs.whole)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def a_failed_commit_changes_nothing[B: Backend](backend: B) raises:
    """Every operation that writes, with its commit failing: it answers the
    store's error and every row, and the commit counters, read back as before.
    Catches an operation that writes before its commit is accepted, counts a
    commit that failed, or answers a failure as done; and a first open that
    leaves a schema row behind when its commit failed."""
    var name = String("a_failed_commit_changes_nothing")
    var rig = open_rig(backend)
    var queued = rig.queue("f-queued")
    var placed = rig.placed("f-placed")
    var running = rig.running("f-running")
    var ended = rig.placed("f-ended")
    end_of(rig.jobs, ended, cancelled())
    var cancelling = rig.running("f-cancelling")
    try:
        _ = rig.jobs.request_cancel(cancelling)
    except e:
        raise Error("an intent: " + String(e))
    var whole = rig.queue_spec("f-whole", whole_host_spec())
    _ = place_of(rig.jobs, whole, host("host-w"), Booked.whole_host())
    rig.tick()

    var jobs = _Jobs(
        queued^, placed^, running^, ended^, cancelling^, whole^
    )
    for which in range(_OPERATIONS):
        var label = _label(which)
        var before = rig.snapshot()
        rig.store[].fail_next()
        expect_opt_eq(
            _operate(rig, jobs, which),
            Optional[JobStoreError](injected()),
            name,
            label + " with a failed commit answered otherwise",
        )
        expect_eq(
            rig.snapshot(),
            before,
            name,
            label + " with a failed commit changed the store",
        )

    # The first open of an empty store commits the schema row: with that commit
    # failing, it answers the store's error and the store holds no schema row.
    var fresh = ArcPointer[Interfere[Shared[B.S]]](
        Interfere[Shared[B.S]](Shared[B.S](backend.open(ManualClock())))
    )
    fresh[].fail_next()
    var opened = Optional[JobStoreError]()
    try:
        _ = JobStore[Interfere[Shared[B.S]], RandomIds].new(
            fresh.copy(), RandomIds()
        )
    except e:
        opened = Optional[JobStoreError](e.copy())
    expect_opt_eq(
        opened,
        Optional[JobStoreError](injected()),
        name,
        "the first open with a failed commit answered otherwise",
    )
    var schema: Optional[Versioned]
    try:
        schema = fresh[].get(String(SCHEMA))
    except e:
        raise Error("reads: " + String(e))
    check(
        schema is None,
        name,
        "the first open with a failed commit wrote",
    )


def place_on_a_job_that_changed_is_stale[B: Backend](backend: B) raises:
    """A second writer cancels the job between the placement's read and its
    commit: the placement is stale, no allocation is written, and the cancel
    stands. Catches a placement that overwrites a cancel that landed after it
    read the job, and one that leaves an allocation for a job it did not
    place."""
    var name = String("place_on_a_job_that_changed_is_stale")
    var rig = open_rig(backend)
    var id = rig.queue("s")
    rig.store[].before_next(Hook.request_cancel(id))
    var answer = place_error(rig.jobs, id, host("host-a"), share())
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(id.copy())),
        name,
        "a placement over a changed job was not stale",
    )
    check(
        allocation_of_id(rig.jobs, id) is None,
        name,
        "the stale placement left an allocation",
    )
    check(
        job_of_id(rig.jobs, id).state == JobState.Cancelled,
        name,
        "the second writer's cancel was lost",
    )


def place_refuses_a_job_that_is_not_queued_or_still_booked[
    B: Backend
](backend: B) raises:
    """Placement refuses a job that is not queued, one whose allocation row
    still books, and one that does not exist, writing nothing. Catches a placed
    job placed again, a second booking over a booked or releasing allocation,
    and a missing job placed."""
    var name = String(
        "place_refuses_a_job_that_is_not_queued_or_still_booked"
    )
    var rig = open_rig(backend)
    var placed = rig.placed("r-placed")
    var before = rig.snapshot()
    expect_opt_eq(
        place_error(rig.jobs, placed, host("host-b"), share()),
        Optional[JobStoreError](
            JobStoreError.unexpected_state(
                placed.copy(), JobState.Queued, JobState.Placed
            )
        ),
        name,
        "a placed job was placed again",
    )
    expect_eq(rig.snapshot(), before, name, "a refused placement wrote")

    # A queued job whose allocation row books or releases (the placed job's
    # row, renamed): placing it again would book the host twice.
    var queued = rig.queue("r-queued")
    var raw = rig.raw("alloc/r-placed")
    if raw is None:
        raise Error("an allocation")
    var renamed = set_field(raw.value().value, ALLOC_JOB, bytes_of("r-queued"))
    if renamed is None:
        raise Error("the row parses")
    var booked_row = renamed.take()
    var releasing_step = List[UInt8]()
    releasing_step.append(1)
    var releasing = set_field(booked_row, ALLOC_STEP, releasing_step)
    if releasing is None:
        raise Error("the row parses")
    var releasing_row = releasing.take()
    for which in range(2):
        var step = AllocationStep.Booked
        var row = booked_row.copy()
        if which == 1:
            step = AllocationStep.Releasing
            row = releasing_row.copy()
        rig.put_raw("alloc/r-queued", row^)
        before = rig.snapshot()
        expect_opt_eq(
            place_error(rig.jobs, queued, host("host-b"), share()),
            Optional[JobStoreError](
                JobStoreError.allocation_held(queued.copy(), step)
            ),
            name,
            "a " + String(step) + " allocation was replaced",
        )
        expect_eq(rig.snapshot(), before, name, "a refused placement wrote")

    var missing = job_id("r-missing")
    expect_opt_eq(
        place_error(rig.jobs, missing, host("host-b"), share()),
        Optional[JobStoreError](JobStoreError.not_found(missing.copy())),
        name,
        "a missing job was placed",
    )
