# =============================================================================
# js_job_conformance/scenarios.mojo -- the first ten scenarios of the suite
# =============================================================================
#
# The port of the scenarios of crates/js-conformance/src/jobs/scenarios.rs that
# are not about retries (the retry ones are in scenarios_retry.mojo): the same
# calls in the same order, the same observations and the same texts. Each is a
# function over a harness that makes every observation and raises
# `<ScenarioName>: <note>; <note>...` when any did not hold.
# =============================================================================

from connect import (
    GRPC_STATUS_ALREADY_EXISTS,
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
)

from js_job_service.testing import blank
from js_proto.job import (
    Job,
    JobState as WireState,
    RefusalCode,
    ResultReason,
)

from js_job_conformance.client import (
    Notes,
    cancel_raw,
    cancelled,
    drive,
    get_raw,
    listed,
    listed_jobs,
    read,
    result_of,
    result_raw,
    same_job,
    state_is,
    submit_nothing_raw,
    submit_raw,
    submitted,
    times_of,
    to_running,
)
from js_job_conformance.harness import (
    JobHarness,
    NS_PER_SECOND,
    Step,
    other_spec,
    spec,
)

comptime BAD_ID_AT_3 = (
    "field: spec.jobId: has a byte other than a letter, a digit, "
    "'.', '_' or '-' at offset 3"
)
"""The message of a submit whose job id `bad id!` has a byte outside the
alphabet at offset 3."""


def _ended[
    H: JobHarness
](mut h: H, mut notes: Notes, id: String, code: Int32) raises:
    """Submits `id` and makes it run to its end with `code`."""
    _ = submitted(h, notes, "SubmitJob", spec(id))
    drive(h, notes, id, to_running())
    drive(h, notes, id, [Step.Exit(code)])


def _cleared(job: Optional[Job]) -> Bool:
    """Whether `job` was read and shows no `cancel_requested`."""
    return Bool(job) and not job.value().cancel_requested


def submit_is_idempotent[H: JobHarness](mut h: H) raises:
    """The same job submitted twice is one job: the second answer is the
    first, and the listing holds the id once, also when the resubmit has
    another priority."""
    var notes = Notes()
    var first = submitted(h, notes, "first SubmitJob", spec("same"))
    var again = submitted(h, notes, "second SubmitJob", spec("same"))
    notes.expect(
        same_job(first, again), "a resubmit answers the job already recorded"
    )
    var urgent = spec("same")
    urgent.priority = 9
    var third = submitted(h, notes, "SubmitJob with another priority", urgent^)
    notes.expect(
        same_job(first, third),
        "a resubmit with another priority answers the recorded job",
    )
    var ids = listed(h, notes)
    notes.expect(
        Bool(ids) and len(ids.value()) == 1 and ids.value()[0] == "same",
        "the listing holds the id once",
    )
    notes.verdict("SubmitIsIdempotent")


def same_id_other_spec[H: JobHarness](mut h: H) raises:
    """The same id with another spec is refused as `ALREADY_EXISTS` with the
    refusal `JOB_ID_CONFLICT`, and the recorded job stays as it was."""
    var notes = Notes()
    var first = submitted(h, notes, "first SubmitJob", spec("taken"))
    var raw = submit_raw(h, other_spec("taken"))
    var status = notes.refused(
        "SubmitJob of another job under the id",
        raw.failed,
        GRPC_STATUS_ALREADY_EXISTS,
        "the job id names a different job",
    )
    var conflict = (
        Bool(status)
        and Bool(status.value().refusal)
        and status.value().refusal.value().code.value
        == RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT
    )
    notes.expect(conflict, "the refusal is JOB_ID_CONFLICT")
    var after = read(h, notes, "taken")
    notes.expect(
        same_job(first, after),
        "the refused submit leaves the recorded job as it was",
    )
    notes.verdict("SameIdOtherSpecIsRefused")


def states_move_in_order[H: JobHarness](mut h: H) raises:
    """A job moves queued, placed, starting, running, then succeeded or
    failed, each move shows in `GetJob`, the queued, placed, running and ended
    times follow the moves, and a nonzero exit code fails the job."""
    var notes = Notes()
    var queued = submitted(h, notes, "SubmitJob", spec("walk"))
    notes.expect(
        state_is(queued, WireState.JOB_STATE_QUEUED),
        "a submitted job is QUEUED",
    )
    var at = times_of(queued).queued_at_ms
    var moves: List[Step] = [
        Step.Place(), Step.Start(), Step.Run(), Step.Exit(0)
    ]
    var states: List[Int] = [
        WireState.JOB_STATE_PLACED,
        WireState.JOB_STATE_STARTING,
        WireState.JOB_STATE_RUNNING,
        WireState.JOB_STATE_SUCCEEDED,
    ]
    var names: List[String] = ["Placed", "Starting", "Running", "Succeeded"]
    for i in range(4):
        h.advance(NS_PER_SECOND)
        drive(h, notes, "walk", [moves[i]])
        var job = read(h, notes, "walk")
        notes.expect(
            state_is(job, states[i]),
            "after " + String(moves[i]) + " the job is " + names[i],
        )
    var job = read(h, notes, "walk")
    var t = times_of(job)
    # A stamp a move left out reads as 0, which no later bound allows.
    var placed = UInt64(0)
    if t.placed_at_ms:
        placed = t.placed_at_ms.value()
    var started = UInt64(0)
    if t.started_at_ms:
        started = t.started_at_ms.value()
    var finished = UInt64(0)
    if t.ended_at_ms:
        finished = t.ended_at_ms.value()
    var in_order = (
        (t.queued_at_ms == at)
        and (placed >= at + 1_000)
        and (started >= placed + 2_000)
        and (finished >= started + 1_000)
    )
    notes.expect(in_order, "the job's times are those of its moves")
    _ended(h, notes, "bad", 7)
    var bad = read(h, notes, "bad")
    notes.expect(
        state_is(bad, WireState.JOB_STATE_FAILED),
        "a nonzero exit code fails the job",
    )
    notes.verdict("StatesMoveInOrder")


struct _Illegal(Copyable, Movable):
    """A job's life up to a state, and the steps with no edge from it."""

    var at: List[Step]
    var refused: List[Step]

    def __init__(out self, var at: List[Step], var refused: List[Step]):
        self.at = at^
        self.refused = refused^


def _illegal_cases() -> List[_Illegal]:
    var cases = List[_Illegal]()
    cases.append(
        _Illegal([], [Step.Start(), Step.Run(), Step.Exit(0)])
    )
    cases.append(
        _Illegal([Step.Place()], [Step.Place(), Step.Run(), Step.Exit(0)])
    )
    cases.append(
        _Illegal(
            [Step.Place(), Step.Start()],
            [Step.Place(), Step.Start(), Step.Exit(0)],
        )
    )
    cases.append(
        _Illegal(to_running(), [Step.Place(), Step.Start(), Step.Run()])
    )
    cases.append(
        _Illegal(
            [Step.Place(), Step.Start(), Step.Run(), Step.Exit(0)],
            [
                Step.Place(),
                Step.Start(),
                Step.Run(),
                Step.Exit(0),
                Step.Exit(1),
            ],
        )
    )
    return cases^


def illegal_moves[H: JobHarness](mut h: H) raises:
    """A move the state machine has no edge for is refused and leaves the job
    as it was."""
    var notes = Notes()
    var cases = _illegal_cases()
    for n in range(len(cases)):
        var id = "illegal-" + String(n)
        _ = submitted(h, notes, "SubmitJob", spec(id))
        drive(h, notes, id, cases[n].at)
        var before = read(h, notes, id)
        for i in range(len(cases[n].refused)):
            var step = cases[n].refused[i]
            var refused = not h.step(id, step)
            notes.expect(refused, id + ": " + String(step) + " is refused")
        var after = read(h, notes, id)
        notes.expect(
            same_job(before, after),
            id + ": refused moves leave the job as it was",
        )
    _ = submitted(h, notes, "SubmitJob", spec("cancelled"))
    _ = cancelled(h, notes, "cancelled")
    var before = read(h, notes, "cancelled")
    var refused = not h.step("cancelled", Step.Place())
    notes.expect(refused, "a cancelled job is not placed")
    var after = read(h, notes, "cancelled")
    notes.expect(
        same_job(before, after),
        "the refused placement leaves the cancelled job as it was",
    )
    var unknown = not h.step("nobody", Step.Place())
    notes.expect(unknown, "a step on an id no job has is refused")
    notes.verdict("IllegalMovesAreRefused")


def cancel_follows_the_state[H: JobHarness](mut h: H) raises:
    """A cancel ends a queued job at once, only marks a placed or running one,
    and leaves an ended one as it is."""
    var notes = Notes()
    _ = submitted(h, notes, "SubmitJob", spec("queued"))
    var job = cancelled(h, notes, "queued")
    notes.expect(
        state_is(job, WireState.JOB_STATE_CANCELLED),
        "a queued job is cancelled at once",
    )
    notes.expect(
        _cleared(job),
        "a queued job cancelled at once has ended and shows no"
        " cancel_requested",
    )
    var reread = read(h, notes, "queued")
    notes.expect(
        _cleared(reread),
        "a cancelled job read again shows no cancel_requested",
    )
    var result = result_of(h, notes, "queued")
    var shown = (
        Bool(result)
        and result.value().state.value == WireState.JOB_STATE_CANCELLED
        and result.value().reason.value == ResultReason.RESULT_REASON_CANCELLED
        and not result.value().exit_code
    )
    notes.expect(
        shown, "a cancelled job's result is CANCELLED with reason CANCELLED"
    )

    _ = submitted(h, notes, "SubmitJob", spec("placed"))
    drive(h, notes, "placed", [Step.Place()])
    job = cancelled(h, notes, "placed")
    var held = (
        state_is(job, WireState.JOB_STATE_PLACED)
        and Bool(job)
        and job.value().cancel_requested
    )
    notes.expect(
        held,
        "a cancel of a placed job marks cancel_requested and keeps PLACED",
    )

    _ = submitted(h, notes, "SubmitJob", spec("running"))
    drive(h, notes, "running", to_running())
    job = cancelled(h, notes, "running")
    var marked = Bool(job) and job.value().cancel_requested
    notes.expect(
        state_is(job, WireState.JOB_STATE_RUNNING) and marked,
        "a cancel of a running job marks cancel_requested and keeps RUNNING",
    )
    var again = cancelled(h, notes, "running")
    notes.expect(
        same_job(job, again),
        "a second cancel answers the job as the first left it",
    )
    drive(h, notes, "running", [Step.Exit(0)])
    var exited = read(h, notes, "running")
    notes.expect(
        state_is(exited, WireState.JOB_STATE_SUCCEEDED) and _cleared(exited),
        "a marked job that then exits has ended and shows no cancel_requested",
    )

    _ended(h, notes, "done", 0)
    var before = read(h, notes, "done")
    job = cancelled(h, notes, "done")
    notes.expect(
        same_job(before, job), "a cancel of an ended job leaves it as it was"
    )
    notes.expect(
        state_is(job, WireState.JOB_STATE_SUCCEEDED),
        "an ended job stays SUCCEEDED",
    )
    notes.verdict("CancelFollowsTheState")


def result_waits[H: JobHarness](mut h: H) raises:
    """`GetResult` of a job that has not ended is `FAILED_PRECONDITION`
    `not-finished`."""
    var notes = Notes()
    _ = submitted(h, notes, "SubmitJob", spec("waiting"))
    var raw = result_raw(h, "waiting")
    _ = notes.refused(
        "GetResult of a queued job",
        raw.failed,
        GRPC_STATUS_FAILED_PRECONDITION,
        "not-finished",
    )
    _ = submitted(h, notes, "SubmitJob", spec("busy"))
    drive(h, notes, "busy", to_running())
    raw = result_raw(h, "busy")
    _ = notes.refused(
        "GetResult of a running job",
        raw.failed,
        GRPC_STATUS_FAILED_PRECONDITION,
        "not-finished",
    )
    notes.verdict("ResultWaitsForTheEnd")


def result_is_recorded[H: JobHarness](mut h: H) raises:
    """The result of an ended job holds its state, exit code and reason."""
    var notes = Notes()
    var ids: List[String] = ["zero", "three"]
    var codes: List[Int32] = [0, 3]
    var states: List[Int] = [
        WireState.JOB_STATE_SUCCEEDED, WireState.JOB_STATE_FAILED
    ]
    for n in range(2):
        var id = ids[n]
        var code = codes[n]
        _ended(h, notes, id, code)
        var result = result_of(h, notes, id)
        var seen = (
            Bool(result)
            and result.value().state.value == states[n]
            and Bool(result.value().exit_code)
            and result.value().exit_code.value() == code
            and result.value().reason.value == ResultReason.RESULT_REASON_EXIT
        )
        notes.expect(
            seen,
            id
            + ": the result holds the state, exit code "
            + String(code)
            + " and reason EXIT",
        )
        var job = read(h, notes, id)
        var ended_at = Optional[UInt64]()
        if result and result.value().times:
            ended_at = result.value().times.value().ended_at_ms
        var job_ended = times_of(job).ended_at_ms
        notes.expect(
            Bool(ended_at)
            and Bool(job_ended)
            and ended_at.value() == job_ended.value(),
            id + ": the result's end time is the job's",
        )
    notes.verdict("ResultIsTheRecordedOne")


def retention[H: JobHarness](mut h: H) raises:
    """A result reads until its retention bound and is `expired` from it while
    `GetJob` still shows the job; the sweep makes the job unknown and frees its
    id."""
    var notes = Notes()
    _ = submitted(h, notes, "SubmitJob", spec("waiting"))
    _ended(h, notes, "old", 0)
    var window = h.retention_ns()
    var before_bound = window
    if before_bound >= NS_PER_SECOND:
        before_bound -= NS_PER_SECOND
    else:
        before_bound = 0
    h.advance(before_bound)
    _ = result_of(h, notes, "old")
    h.advance(NS_PER_SECOND)
    var raw = result_raw(h, "old")
    _ = notes.refused(
        "GetResult at the retention bound",
        raw.failed,
        GRPC_STATUS_NOT_FOUND,
        "expired",
    )
    var job = read(h, notes, "old")
    notes.expect(
        state_is(job, WireState.JOB_STATE_SUCCEEDED),
        "the job is shown until the sweep",
    )
    h.sweep()
    raw = get_raw(h, "old")
    _ = notes.refused(
        "GetJob after the sweep",
        raw.failed,
        GRPC_STATUS_NOT_FOUND,
        "unknown-job",
    )
    raw = result_raw(h, "old")
    _ = notes.refused(
        "GetResult after the sweep",
        raw.failed,
        GRPC_STATUS_NOT_FOUND,
        "unknown-job",
    )
    raw = cancel_raw(h, "old")
    _ = notes.refused(
        "CancelJob after the sweep",
        raw.failed,
        GRPC_STATUS_NOT_FOUND,
        "unknown-job",
    )
    var waiting = read(h, notes, "waiting")
    notes.expect(
        state_is(waiting, WireState.JOB_STATE_QUEUED),
        "the sweep keeps a job that has not ended",
    )
    var again = submitted(h, notes, "SubmitJob of the swept id", spec("old"))
    notes.expect(
        state_is(again, WireState.JOB_STATE_QUEUED),
        "a swept id is free: the new job is QUEUED",
    )
    notes.verdict("RetentionHoldsUntilItsBound")


def errors_are_stable[H: JobHarness](mut h: H) raises:
    """Each refusal has its stable gRPC code, message and, where there is one,
    refusal code."""
    var notes = Notes()
    var ids: List[String] = ["nobody", "bad id!"]
    var codes: List[UInt8] = [GRPC_STATUS_NOT_FOUND, GRPC_STATUS_INVALID_ARGUMENT]
    var messages: List[String] = ["unknown-job", "field: jobId"]
    for n in range(2):
        var id = ids[n]
        var quoted = '"' + id + '"'
        var raw = get_raw(h, id)
        _ = notes.refused("GetJob " + quoted, raw.failed, codes[n], messages[n])
        raw = result_raw(h, id)
        _ = notes.refused(
            "GetResult " + quoted, raw.failed, codes[n], messages[n]
        )
        raw = cancel_raw(h, id)
        _ = notes.refused(
            "CancelJob " + quoted, raw.failed, codes[n], messages[n]
        )
    var raw = submit_nothing_raw(h)
    _ = notes.refused(
        "SubmitJob without a spec",
        raw.failed,
        GRPC_STATUS_INVALID_ARGUMENT,
        "field: spec",
    )
    raw = submit_raw(h, spec("bad id!"))
    _ = notes.refused(
        "SubmitJob with a malformed id",
        raw.failed,
        GRPC_STATUS_INVALID_ARGUMENT,
        String(BAD_ID_AT_3),
    )
    var whats: List[String] = ["0", "none"]
    for n in range(2):
        var limited = spec("limited")
        if n == 0:
            limited.wall_limit_seconds = Optional[UInt64](0)
        else:
            limited.wall_limit_seconds = None
        raw = submit_raw(h, limited^)
        var right = (
            Bool(raw.failed)
            and raw.failed.value().code == GRPC_STATUS_INVALID_ARGUMENT
            and Bool(raw.failed.value().refusal)
            and raw.failed.value().refusal.value().code.value
            == RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE
        )
        notes.expect(
            right,
            "a wall limit of "
            + whats[n]
            + " is refused as WALL_TIME_NOT_POSITIVE",
        )
    var listing = listed(h, notes)
    notes.expect(
        Bool(listing) and len(listing.value()) == 0,
        "a refused submit records nothing",
    )
    notes.verdict("ErrorsHaveStableCodes")


def client_is_recorded[H: JobHarness](mut h: H) raises:
    """The job records the client that submitted it and shows it on every
    read."""
    var notes = Notes()
    var name = h.client_name()
    var job = submitted(h, notes, "SubmitJob", spec("mine"))
    notes.expect(
        _client_is(job, name), "the submit answer names the client"
    )
    job = read(h, notes, "mine")
    notes.expect(_client_is(job, name), "GetJob names the client")
    var jobs = listed_jobs(h, notes)
    var first = Optional[Job]()
    if jobs and len(jobs.value()) > 0:
        first = Optional[Job](jobs.value()[0].copy())
    notes.expect(_client_is(first, name), "ListJobs names the client")
    notes.verdict("ClientIsRecorded")


def _client_is(job: Optional[Job], name: String) -> Bool:
    """Whether `job` was read and records the client `name`."""
    return (
        Bool(job)
        and Bool(job.value().client)
        and job.value().client.value() == name
    )
