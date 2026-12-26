# =============================================================================
# clock.mojo: the checks of times and ends as stored: every time is the
# store's clock at the step that set it, nothing else in the record moves, and
# every end the design names is stored with its time and its allocation's
# release.
#
# The port of crates/js-jobs/src/suite/clock.rs: the checks
# `every_time_is_the_store_clock_at_its_step`,
# `every_supported_end_is_stored_with_its_time_and_release` and
# `nothing_is_written_when_the_store_clock_cannot_be_read`, with the helpers
# `next_reading`, `stored_job` and `stored_allocation` (the last two are
# `job_of` and `allocation_of` of common_attempts.mojo).
#
# Differences from the Rust code:
# - A check takes its back end by value, as `def <check>[B: Backend](backend:
#   B) raises`; an assertion failure raises an `Error` whose text starts with
#   the check's name (say.mojo). Records are compared with `==` (the message
#   names the step, not the two records).
# - Rust's `JobRecord { .. , ..want }` updates are assignments to the fields of
#   a copy of the record.
# - The table of ends is a list of `_EndCase`; the table of calls that fail
#   without the clock is the lists of `_Answers`, each call made under its own
#   `try` and its error (or none) recorded.
# - The `Debug` text of a state in a message is its `name()`.
# =============================================================================

from js_jobs._eq import _opt_eq
from js_jobs.error import JobStoreError
from js_jobs.record import Booked
from js_jobs.record_rows import AllocationRecord, JobRecord
from js_jobs.result import (
    JobEnd,
    JobResult,
    JobTiming,
    Retention,
)
from js_jobs.states import (
    AllocationStep,
    AttemptOutcome,
    EndReason,
    JobState,
    ResultReason,
    StartFailure,
)
from js_jobs.store.jobs import NewJob
from js_state import StoreError, StoreTime
from js_state_conformance import Backend
from js_types import HostId, JobId
from js_types.cordon import Asker

from .common_attempts import allocation_of, job_of
from .fixtures import (
    attempt_end,
    cancelled,
    exited,
    first_ended,
    full_spec,
    host,
    job_id,
    output,
    secs,
    share,
    whole_host_spec,
)
from .harness import Rig, rig
from .say import check


def _next_reading[B: Backend](rg: Rig[B]) raises -> StoreTime:
    """The store's clock, moved on first so this step's time differs from the
    last one's."""
    rg.tick()
    try:
        return rg.store[].now()
    except e:
        raise Error("the store's clock: " + String(e))


def _place[
    B: Backend
](rg: Rig[B], id: JobId, name: String, booked: Booked) raises -> Tuple[
    JobRecord, AllocationRecord
]:
    """Places the job `id` on `host-a` or, when `name` is `"host-b"`, on
    `host-b`, booking `booked` (`place(..).expect("placed")`)."""
    try:
        return rg.jobs.place(id, host(name), booked)
    except e:
        raise Error("placed: " + String(e))


def _move[
    B: Backend
](
    rg: Rig[B],
    id: JobId,
    expected: JobState,
    next: JobState,
    what: String,
) raises -> JobRecord:
    """Moves the job `id` from `expected` to `next` (`.expect(what)`)."""
    try:
        return rg.jobs.transition(id, expected, next)
    except e:
        raise Error(what + ": " + String(e))


def _cancel_intent[
    B: Backend
](rg: Rig[B], id: JobId, what: String) raises -> JobRecord:
    """Records the request to cancel the job `id` (`.expect(what)`)."""
    try:
        return rg.jobs.request_cancel(id)
    except e:
        raise Error(what + ": " + String(e))


def _end[
    B: Backend
](rg: Rig[B], id: JobId, var end: JobEnd, what: String) raises -> JobRecord:
    """Ends the job `id` as `end` says (`.expect(what)`)."""
    try:
        return rg.jobs.end_job(id, end^)
    except e:
        raise Error(what + ": " + String(e))


def _free[
    B: Backend
](rg: Rig[B], id: JobId, reason: EndReason, what: String) raises -> AllocationRecord:
    """Frees the allocation of the job `id` (`.expect(what)`)."""
    try:
        return rg.jobs.free(id, reason)
    except e:
        raise Error(what + ": " + String(e))


def _allocation_if_any[
    B: Backend
](rg: Rig[B], id: JobId) raises -> Optional[AllocationRecord]:
    """The allocation of the job `id`, if there is one."""
    try:
        return rg.jobs.get_allocation(id)
    except e:
        raise Error("reads: " + String(e))


def _transition_refused[
    B: Backend
](
    rg: Rig[B], id: JobId, expected: JobState, next: JobState
) -> Optional[JobStoreError]:
    """What `transition(id, expected, next).map(drop)` answered: the error, or
    nothing when it moved the job."""
    try:
        _ = rg.jobs.transition(id, expected, next)
    except e:
        return Optional[JobStoreError](e.copy())
    return Optional[JobStoreError]()


def every_time_is_the_store_clock_at_its_step[B: Backend](backend: B) raises:
    """Through a job's whole life, each record (returned and stored) is the one
    before with only what the step sets changed, and each time it sets is the
    store's clock at that step: the submit, the placement and the allocation's
    creation, the start of running, the first cancel (a second leaves it), the
    end (with its result's timing and its retention end, the end plus the
    window), the free, and a requeue and placement after it. The retention end
    is unset until the end. Catches a time taken from anywhere but the store's
    clock at its step, and a step that moves a field it does not set."""
    var name = String("every_time_is_the_store_clock_at_its_step")
    var rg = rig(backend)
    var at = _next_reading(rg)
    var id = rg.queue("t")
    var want = job_of(rg, id)
    check(
        want.submitted_at == at
        and want.placed_at is None
        and want.started_at is None
        and want.ended_at is None
        and want.cancel_requested_at is None
        and want.retention_ends is None,
        name,
        "the submit",
    )

    at = _next_reading(rg)
    var placed = _place(rg, id, "host-a", share())
    var allocation = placed[1].copy()
    want.state = JobState.Placed
    want.host = Optional[HostId](host("host-a"))
    want.placed_at = Optional[StoreTime](at)
    check(placed[0] == want, name, "the placement")
    check(job_of(rg, id) == want, name, "the stored placement")
    check(
        allocation.created_at == at and allocation.freed_at is None,
        name,
        "the allocation's creation",
    )

    _ = _next_reading(rg)
    var starting = _move(rg, id, JobState.Placed, JobState.Starting, "starting")
    want.state = JobState.Starting
    check(starting == want, name, "a move that sets no time")

    at = _next_reading(rg)
    var running = _move(rg, id, JobState.Starting, JobState.Running, "running")
    want.state = JobState.Running
    want.started_at = Optional[StoreTime](at)
    check(running == want, name, "the start of running")

    at = _next_reading(rg)
    var intent = _cancel_intent(rg, id, "an intent")
    want.cancel_requested = True
    want.cancel_requested_at = Optional[StoreTime](at)
    check(intent == want, name, "the first cancel")
    _ = _next_reading(rg)
    var again = _cancel_intent(rg, id, "an intent again")
    check(again == want, name, "a second cancel moved the first one's time")

    at = _next_reading(rg)
    var ended = _end(rg, id, cancelled(), "ends")
    var closed = first_ended(
        want,
        at,
        attempt_end(
            AttemptOutcome.Cancelled,
            Optional[Int32](),
            Optional[ResultReason](ResultReason.Cancelled),
            Optional[StartFailure](),
        ),
        False,
    )
    want.state = JobState.Cancelled
    want.ended_at = Optional[StoreTime](at)
    want.result = Optional[JobResult](
        JobResult(
            exit_code=None,
            reason=ResultReason.Cancelled,
            stdout_tail=String(),
            stderr_tail=String(),
            truncated=False,
            timing=JobTiming(
                queued_at=want.submitted_at,
                placed_at=want.placed_at.copy(),
                started_at=want.started_at.copy(),
                ended_at=at,
            ),
            usage=None,
            logs=None,
            cpu_series=None,
            memory_series=None,
            input_failure=None,
        )
    )
    want.retention_ends = Optional[StoreTime](
        at.saturating_add(Retention.DEFAULT.window_ns())
    )
    want.spec = want.spec.digested()
    want.attempt = closed^
    check(ended == want, name, "the end")
    check(job_of(rg, id) == want, name, "the stored end")

    at = _next_reading(rg)
    var freed = _free(rg, id, EndReason.Cancelled, "frees")
    var want_allocation = allocation.copy()
    want_allocation.step = AllocationStep.Freed
    want_allocation.freed_at = Optional[StoreTime](at)
    want_allocation.end_reason = Optional[EndReason](EndReason.Cancelled)
    check(freed == want_allocation, name, "the free")
    check(
        allocation_of(rg, id) == want_allocation,
        name,
        "the stored free",
    )

    var whole = rg.queue_spec("t-whole", whole_host_spec())
    at = _next_reading(rg)
    var whole_placed = _place(rg, whole, "host-b", Booked.whole_host())
    var at_requeue = _next_reading(rg)
    var requeued: Tuple[JobRecord, AllocationRecord]
    try:
        requeued = rg.jobs.requeue_failed_prepare(whole)
    except e:
        raise Error("requeued: " + String(e))
    var want_queued = whole_placed[0].copy()
    want_queued.state = JobState.Queued
    want_queued.host = None
    want_queued.placed_at = None
    check(requeued[0] == want_queued, name, "the requeue")
    check(
        requeued[1].created_at == at
        and _opt_eq(requeued[1].freed_at, Optional[StoreTime](at_requeue)),
        name,
        "the requeue's free",
    )
    var at_again = _next_reading(rg)
    var second = _place(rg, whole, "host-b", Booked.whole_host())
    var want_again = whole_placed[0].copy()
    want_again.placed_at = Optional[StoreTime](at_again)
    check(second[0] == want_again, name, "the placement after the requeue")
    check(
        second[1].created_at == at_again
        and second[1].freed_at is None
        and second[1].end_reason is None,
        name,
        "the new allocation",
    )
    check(
        not (whole_placed[1].allocation_id == second[1].allocation_id),
        name,
        "the requeue and the placement after it share an allocation id",
    )


@fieldwise_init
struct _EndCase(Copyable, Movable):
    """One row of the table of ends: the state the job is in, the end, and
    whether the end leaves a result."""

    # The state the job is in when it ends.
    var from_state: JobState
    # The end.
    var end: JobEnd
    # Whether the ended job has a result.
    var has_result: Bool


def _cases() -> List[_EndCase]:
    """Every end the design names, from every state it may follow."""
    var cases = List[_EndCase]()
    var q = JobState.Queued
    var p = JobState.Placed
    var s = JobState.Starting
    var r = JobState.Running
    cases.append(
        _EndCase(q, JobEnd.failed_to_start(StartFailure.NoCapacity), False)
    )
    cases.append(_EndCase(q, cancelled(), True))
    cases.append(_EndCase(q, JobEnd.lost(), False))
    cases.append(
        _EndCase(p, JobEnd.failed_to_start(StartFailure.StartTimeout), False)
    )
    cases.append(
        _EndCase(p, JobEnd.failed_to_start(StartFailure.AgentRefused), False)
    )
    cases.append(
        _EndCase(
            p, JobEnd.failed_to_start(StartFailure.ExclusiveNotReady), False
        )
    )
    cases.append(_EndCase(p, cancelled(), True))
    cases.append(_EndCase(p, JobEnd.lost(), False))
    cases.append(
        _EndCase(s, JobEnd.failed_to_start(StartFailure.StartTimeout), False)
    )
    cases.append(
        _EndCase(s, JobEnd.failed_to_start(StartFailure.AgentRefused), False)
    )
    cases.append(_EndCase(s, cancelled(), True))
    cases.append(_EndCase(s, JobEnd.lost(), False))
    cases.append(_EndCase(r, exited(0), True))
    cases.append(_EndCase(r, exited(1), True))
    cases.append(
        _EndCase(r, JobEnd.wall_limit(Optional[Int32](137), output()), True)
    )
    cases.append(_EndCase(r, JobEnd.memory(Optional[Int32](), output()), True))
    cases.append(_EndCase(r, cancelled(), True))
    cases.append(_EndCase(r, JobEnd.lost(), False))
    return cases^


def _outcome_of(to: JobState) -> AttemptOutcome:
    """The outcome of the attempt a job that ended in `to` closed."""
    if to == JobState.Succeeded:
        return AttemptOutcome.Succeeded
    if to == JobState.Failed:
        return AttemptOutcome.Failed
    if to == JobState.Lost:
        return AttemptOutcome.HostLost
    if to.is_failed_to_start():
        return AttemptOutcome.StartFailed
    return AttemptOutcome.Cancelled


def every_supported_end_is_stored_with_its_time_and_release[
    B: Backend
](backend: B) raises:
    """Every end the design names, from every state it may follow, through the
    store: the answer is what is stored, its end time is the store's clock, it
    has a result exactly when the job ran to an exit, a limit or a cancel, its
    retention end is its end plus the window, a booked allocation is releasing
    (and otherwise unchanged), and the ended job then refuses every further
    move. Catches an end that stores a wrong time, result, retention or
    release, and an ended job that moves again."""
    var name = String("every_supported_end_is_stored_with_its_time_and_release")
    var rg = rig(backend)
    var cases = _cases()
    for n in range(len(cases)):
        var from_state = cases[n].from_state
        var to = cases[n].end.state()
        var outcome = _outcome_of(to)
        var start_failure = to.failure()
        var text = String("end-")
        if n < 10:
            text += "0"
        text += String(n)
        var id: JobId
        if from_state == JobState.Queued:
            id = rg.queue(text)
        elif from_state == JobState.Placed:
            id = rg.placed(text)
        elif from_state == JobState.Starting:
            id = rg.placed(text)
            _ = _move(rg, id, JobState.Placed, JobState.Starting, "starting")
        else:
            id = rg.running(text)
        var before = job_of(rg, id)
        var allocation = _allocation_if_any(rg, id)
        var at = _next_reading(rg)
        var ended = _end(
            rg,
            id,
            cases[n].end.copy(),
            "every_supported_end_is_stored_with_its_time_and_release: the end",
        )
        var shown = from_state.name() + " to " + to.name()
        var got_time = Optional[StoreTime]()
        var exit_code = Optional[Int32]()
        var reason = Optional[ResultReason]()
        if ended.result is not None:
            got_time = Optional[StoreTime](ended.result.value().timing.ended_at)
            exit_code = ended.result.value().exit_code.copy()
            reason = Optional[ResultReason](ended.result.value().reason)
        var want_time = Optional[StoreTime]()
        if cases[n].has_result:
            want_time = Optional[StoreTime](at)
        check(
            _opt_eq(got_time, want_time),
            name,
            shown + " has a result it should not, or lacks one",
        )
        var want = before.copy()
        want.state = to
        want.ended_at = Optional[StoreTime](at)
        want.result = ended.result.copy()
        want.retention_ends = Optional[StoreTime](
            at.saturating_add(Retention.DEFAULT.window_ns())
        )
        want.spec = before.spec.digested()
        want.attempt = first_ended(
            before,
            at,
            attempt_end(outcome, exit_code, reason, start_failure),
            False,
        )
        check(
            ended == want,
            name,
            shown
            + (
                " is not stored with its time, result, retention, digested"
                " files and the attempt it closed alone"
            ),
        )
        check(job_of(rg, id) == ended, name, shown)
        var want_allocation = Optional[AllocationRecord]()
        if allocation is not None:
            var released = allocation.value().copy()
            released.step = AllocationStep.Releasing
            want_allocation = Optional[AllocationRecord](released^)
        check(
            _opt_eq(_allocation_if_any(rg, id), want_allocation),
            name,
            shown + " did not release its allocation alone",
        )
        var nexts = List[JobState]()
        nexts.append(JobState.Cancelled)
        nexts.append(JobState.Lost)
        nexts.append(JobState.Running)
        nexts.append(JobState.Queued)
        for k in range(len(nexts)):
            var refused = _transition_refused(rg, id, to, nexts[k])
            var message = (
                to.name() + " moved again to " + nexts[k].name()
            )
            if refused is None:
                raise Error(
                    name
                    + ": "
                    + message
                    + " (left: Ok(()), right: Err(IllegalTransition))"
                )
            var wanted = JobStoreError.illegal_transition(id, to, nexts[k])
            if not (refused.value() == wanted):
                raise Error(
                    name
                    + ": "
                    + message
                    + " (left: Err("
                    + String(refused.value())
                    + "), right: Err("
                    + String(wanted)
                    + "))"
                )


struct _Answers(Movable):
    """What each of a list of calls answered: its description and its error,
    when it raised one."""

    # What each call was.
    var whats: List[String]
    # The error each call raised; nothing for a call that succeeded.
    var errors: List[Optional[JobStoreError]]

    def __init__(out self):
        """No call yet."""
        self.whats = List[String]()
        self.errors = List[Optional[JobStoreError]]()

    def record(mut self, what: String, var error: Optional[JobStoreError]):
        """Notes that the call `what` answered `error`."""
        self.whats.append(what.copy())
        self.errors.append(error^)


def nothing_is_written_when_the_store_clock_cannot_be_read[
    B: Backend
](backend: B) raises:
    """A store that cannot read its clock (a database stopped or unreachable)
    has every operation that stamps or judges a time fail with the store's
    error, and write nothing: a submit, a placement, a move, a cancel, an end, a
    free, a requeue, the retention tick, a duty claim, a cordon and the cordon
    listing. Once the clock reads again, each succeeds. Catches an operation
    that stamps a time it did not read (the epoch a failed read once answered),
    and one that commits before it reads the clock."""
    var name = String("nothing_is_written_when_the_store_clock_cannot_be_read")
    var rg = rig(backend)
    rg.tick()
    var queued = rg.queue("t-queued")
    var placed = rg.placed("t-placed")
    var running = rg.running("t-running")
    var ended = rg.running("t-ended")
    _ = _end(rg, ended, cancelled(), "ends")
    var whole = rg.queue_spec("t-whole", whole_host_spec())
    _ = _place(rg, whole, "host-b", Booked.whole_host())
    var before = rg.snapshot()

    var stopped = StoreError.disconnected(String("the database is stopped"))
    rg.store[].fail_with(stopped.copy())
    rg.store[].fail_clock(True)
    var lease = secs(60)
    var calls = _Answers()
    var no_error = Optional[JobStoreError]()
    try:
        _ = rg.jobs.insert_queued(
            NewJob(
                id=Optional[JobId](job_id("t-new")),
                spec=full_spec(),
                priority=0,
                client=None,
            )
        )
        calls.record("a submit", no_error.copy())
    except e:
        calls.record("a submit", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.place(queued, host("host-a"), share())
        calls.record("a placement", no_error.copy())
    except e:
        calls.record("a placement", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.transition(placed, JobState.Placed, JobState.Starting)
        calls.record("a move", no_error.copy())
    except e:
        calls.record("a move", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.request_cancel(running)
        calls.record("a cancel", no_error.copy())
    except e:
        calls.record("a cancel", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.end_job(running, cancelled())
        calls.record("an end", no_error.copy())
    except e:
        calls.record("an end", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.free(ended, EndReason.Cancelled)
        calls.record("a free", no_error.copy())
    except e:
        calls.record("a free", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.requeue_failed_prepare(whole)
        calls.record("a requeue", no_error.copy())
    except e:
        calls.record("a requeue", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.tick()
        calls.record("the retention tick", no_error.copy())
    except e:
        calls.record("the retention tick", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.claim_duty("expire", lease)
        calls.record("a duty claim", no_error.copy())
    except e:
        calls.record("a duty claim", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.cordon_host(host("host-a"), lease, Asker.Unnamed())
        calls.record("a cordon", no_error.copy())
    except e:
        calls.record("a cordon", Optional[JobStoreError](e.copy()))
    try:
        _ = rg.jobs.cordons()
        calls.record("the cordon listing", no_error.copy())
    except e:
        calls.record("the cordon listing", Optional[JobStoreError](e.copy()))

    var refused = String(JobStoreError.store(stopped.copy()))
    for i in range(len(calls.whats)):
        var shown = String("Ok(())")
        var same = False
        if calls.errors[i] is not None:
            shown = String(calls.errors[i].value())
            same = shown == refused
        check(
            same,
            name,
            calls.whats[i]
            + " did not answer the store's error without the store's clock"
            + " (answered: "
            + shown
            + ", wanted: "
            + refused
            + ")",
        )
    check(
        rg.snapshot().rows == before.rows,
        name,
        "a call wrote without the store's clock",
    )

    rg.store[].fail_clock(False)
    try:
        _ = rg.jobs.place(queued, host("host-a"), share())
    except e:
        raise Error("a placement once the clock reads: " + String(e))
    try:
        _ = rg.jobs.tick()
    except e:
        raise Error("a tick once the clock reads: " + String(e))
