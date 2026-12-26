# =============================================================================
# races.mojo: the checks of a second writer between an operation's read and
# its commit: every operation pins the versions it read, answers `Stale` when
# one moved, and leaves the winner's rows as they are.
#
# The port of crates/js-jobs/src/suite/races.rs: its six checks
# (`requeue_loses_to_a_change_of_either_row`,
# `a_move_that_loses_its_job_version_is_stale`,
# `a_cancel_that_loses_to_a_placement_is_stale`,
# `a_release_that_loses_to_a_free_is_stale`,
# `concurrent_frees_keep_the_first_committed_reason`,
# `a_placement_over_a_changed_freed_allocation_is_stale`) and its `rewrite`.
#
# Differences from the Rust code:
# - Rust's `rewrite(store, key, value)` (a closure that puts the row back) is
#   `Hook.put(key, value)`, and a closure over `rig.other()` is the hook of
#   the operation it runs (HOOKS.md, suite/races.rs:42, :69, :111, :142, :186,
#   :225 and :263).
# - A `Result` that Rust compares with `Err(x)` after `.map(drop)` is the
#   `Optional[JobStoreError]` the call raised, compared with `Some(x)`.
# - A tuple of fields that Rust compares in one assertion is one `check` of
#   the conjunction, with Rust's message.
# =============================================================================

from js_state_conformance import Backend
from js_types import JobId

from js_jobs.error import JobStoreError
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.record import Booked
from js_jobs.states import AllocationStep, EndReason, JobState

from .common_attempts import allocation_of, job_of
from .fixtures import cancelled, host, share, whole_host_spec
from .harness import Rig, rig
from .hooks import Hook
from .say import check, expect_opt_eq


def _requeue_error[B: Backend](r: Rig[B], id: JobId) -> Optional[JobStoreError]:
    """The error `requeue_failed_prepare` answers; nothing when it requeues."""
    try:
        _ = r.jobs.requeue_failed_prepare(id)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def _step_of[
    B: Backend
](r: Rig[B], name: String, id: JobId) raises -> Optional[AllocationStep]:
    """The step of the allocation of `id`, nothing when it has none."""
    try:
        var allocation = r.jobs.get_allocation(id)
        if allocation is None:
            return Optional[AllocationStep]()
        return Optional[AllocationStep](allocation.value().step)
    except e:
        raise Error(name + ": reads: " + String(e))


def _is_booked[B: Backend](r: Rig[B], name: String, id: JobId) raises -> Bool:
    """Whether the allocation of `id` is booked."""
    var step = _step_of(r, name, id)
    return step is not None and step.value() == AllocationStep.Booked


def _row_value[
    B: Backend
](r: Rig[B], name: String, key: String) raises -> List[UInt8]:
    """The bytes of the row `key`, which is written."""
    var row = r.raw(key)
    if row is None:
        raise Error(name + ": written: the row " + key + " is absent")
    return row.value().value.copy()


def _holds[B: Backend](r: Rig[B], key: String, want: List[UInt8]) raises -> Bool:
    """Whether the row `key` is there and holds `want`."""
    var row = r.raw(key)
    return row is not None and row.value().value == want


def requeue_loses_to_a_change_of_either_row[B: Backend](backend: B) raises:
    """A requeue whose job, or whose allocation, another writer changed is
    stale: neither row is written. A store that applies the job's put and then
    fails the allocation's precondition leaves the job requeued with its
    allocation still booked, which this check rejects."""
    var name = String("requeue_loses_to_a_change_of_either_row")
    var r = rig(backend)
    var raced = r.queue_spec("rq-allocation", whole_host_spec())
    try:
        _ = r.jobs.place(raced, host("host-a"), Booked.whole_host())
    except e:
        raise Error(name + ": placed: " + String(e))
    var key = String("alloc/rq-allocation")
    var row = _row_value(r, name, key)
    r.store[].before_next(Hook.put(key, row.copy()))
    var answer = _requeue_error(r, raced)
    var job = job_of(r, raced)
    check(
        job.state == JobState.Placed,
        name,
        "the job was requeued without its allocation",
    )
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(raced)),
        name,
        "a requeue over a changed allocation was not stale",
    )
    check(
        _holds(r, key, row),
        name,
        "the other writer's allocation row was written over",
    )

    var cancelled_job = r.queue_spec("rq-job", whole_host_spec())
    try:
        _ = r.jobs.place(cancelled_job, host("host-b"), Booked.whole_host())
    except e:
        raise Error(name + ": placed: " + String(e))
    r.store[].before_next(Hook.request_cancel(cancelled_job))
    expect_opt_eq(
        _requeue_error(r, cancelled_job),
        Optional[JobStoreError](JobStoreError.stale(cancelled_job)),
        name,
        "a requeue over a changed job was not stale",
    )
    job = job_of(r, cancelled_job)
    check(
        job.state == JobState.Placed and job.cancel_requested,
        name,
        "the other writer's cancel was lost",
    )
    check(
        _is_booked(r, name, cancelled_job),
        name,
        "the stale requeue freed the allocation",
    )


def a_move_that_loses_its_job_version_is_stale[B: Backend](backend: B) raises:
    """A move whose job another writer changed (a cancel intent) is stale, and
    the intent stands."""
    var name = String("a_move_that_loses_its_job_version_is_stale")
    var r = rig(backend)
    var id = r.placed("mv")
    r.store[].before_next(Hook.request_cancel(id))
    var answer = Optional[JobStoreError]()
    try:
        _ = r.jobs.transition(id, JobState.Placed, JobState.Starting)
    except e:
        answer = Optional[JobStoreError](e.copy())
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "a move over a changed job was not stale",
    )
    var job = job_of(r, id)
    check(
        job.state == JobState.Placed and job.cancel_requested,
        name,
        "the move or the lost cancel was written",
    )


def a_cancel_that_loses_to_a_placement_is_stale[B: Backend](backend: B) raises:
    """A cancel of a queued job that another writer placed meanwhile is stale:
    the placement and its allocation stand, and the cancel tried again is an
    intent on the placed job."""
    var name = String("a_cancel_that_loses_to_a_placement_is_stale")
    var r = rig(backend)
    var id = r.queue("cp")
    r.store[].before_next(Hook.place(id, host("host-b"), share()))
    var answer = Optional[JobStoreError]()
    try:
        _ = r.jobs.request_cancel(id)
    except e:
        answer = Optional[JobStoreError](e.copy())
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "a cancel over a placement was not stale",
    )
    var job = job_of(r, id)
    check(
        job.state == JobState.Placed
        and job.host is not None
        and job.host.value() == host("host-b")
        and not job.cancel_requested,
        name,
        "the placement was lost or the cancel written",
    )
    check(
        _is_booked(r, name, id),
        name,
        "the placement's allocation was lost",
    )
    var again: JobRecord
    try:
        again = r.jobs.request_cancel(id)
    except e:
        raise Error(name + ": the cancel again: " + String(e))
    check(
        again.state == JobState.Placed and again.cancel_requested,
        name,
        "the cancel tried again is not an intent",
    )


def a_release_that_loses_to_a_free_is_stale[B: Backend](backend: B) raises:
    """A release that another writer's free beats is stale, and the allocation
    stays freed with the free's reason; tried again it answers the freed
    allocation."""
    var name = String("a_release_that_loses_to_a_free_is_stale")
    var r = rig(backend)
    var id = r.running("rf")
    try:
        _ = r.jobs.request_cancel(id)
    except e:
        raise Error(name + ": an intent: " + String(e))
    r.store[].before_next(Hook.free(id, EndReason.HostAbsent))
    var answer = Optional[JobStoreError]()
    try:
        _ = r.jobs.mark_releasing(id)
    except e:
        answer = Optional[JobStoreError](e.copy())
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "a release over a free was not stale",
    )
    var allocation = allocation_of(r, id)
    check(
        allocation.step == AllocationStep.Freed
        and allocation.end_reason is not None
        and allocation.end_reason.value() == EndReason.HostAbsent,
        name,
        "the free was lost",
    )
    var released: AllocationRecord
    try:
        released = r.jobs.mark_releasing(id)
    except e:
        raise Error(
            name
            + ": the release tried again did not answer the freed"
            " allocation: "
            + String(e)
        )
    check(
        released == allocation,
        name,
        "the release tried again did not answer the freed allocation",
    )


def concurrent_frees_keep_the_first_committed_reason[
    B: Backend
](backend: B) raises:
    """Two frees with different reasons: the one that commits first stands,
    the other is stale, and tried again it answers the first one's reason."""
    var name = String("concurrent_frees_keep_the_first_committed_reason")
    var r = rig(backend)
    var id = r.placed("ff")
    try:
        _ = r.jobs.end_job(id, cancelled())
    except e:
        raise Error(name + ": ends: " + String(e))
    r.store[].before_next(Hook.free(id, EndReason.HostAbsent))
    var answer = Optional[JobStoreError]()
    try:
        _ = r.jobs.free(id, EndReason.Cancelled)
    except e:
        answer = Optional[JobStoreError](e.copy())
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "the second free was not stale",
    )
    var retried: AllocationRecord
    try:
        retried = r.jobs.free(id, EndReason.Cancelled)
    except e:
        raise Error(name + ": tried again: " + String(e))
    check(
        retried.end_reason is not None
        and retried.end_reason.value() == EndReason.HostAbsent,
        name,
        "the first committed reason did not stand",
    )


def a_placement_over_a_changed_freed_allocation_is_stale[
    B: Backend
](backend: B) raises:
    """A placement whose freed allocation another writer changed after the
    placement read it is stale: the job stays queued and the other row
    stands."""
    var name = String("a_placement_over_a_changed_freed_allocation_is_stale")
    var r = rig(backend)
    var id = r.queue_spec("pf", whole_host_spec())
    try:
        _ = r.jobs.place(id, host("host-a"), Booked.whole_host())
    except e:
        raise Error(name + ": placed: " + String(e))
    try:
        _ = r.jobs.requeue_failed_prepare(id)
    except e:
        raise Error(name + ": requeued: " + String(e))
    var key = String("alloc/pf")
    var row = _row_value(r, name, key)
    var before = r.raw(key).value().version
    r.store[].before_next(Hook.put(key, row.copy()))
    var answer = Optional[JobStoreError]()
    try:
        _ = r.jobs.place(id, host("host-b"), Booked.whole_host())
    except e:
        answer = Optional[JobStoreError](e.copy())
    expect_opt_eq(
        answer,
        Optional[JobStoreError](JobStoreError.stale(id)),
        name,
        "a placement over a changed allocation was not stale",
    )
    var job = job_of(r, id)
    check(
        job.state == JobState.Queued and job.host is None,
        name,
        "the stale placement changed the job",
    )
    var now = r.raw(key).value().copy()
    check(
        now.value == row and now.version != before,
        name,
        "the other writer's row was written over",
    )
