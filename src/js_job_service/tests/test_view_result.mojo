# =============================================================================
# test_view_result.mojo: what the job service shows of an ended job's result
# and of a callback's status (js_job_service.view.result,
# js_job_service.view.callback_status).
#
# The port of `every_way_a_job_ends_is_shown` (the result's side),
# `a_refused_start_shows_its_code_and_detail`,
# `an_input_failure_shows_its_reason_and_code` of crates/js-lease-server/src/
# job_api/read_view_tests.rs, `a_result_ended_for_its_hosts_memory_shows_that_
# reason` and `the_result_of_a_retried_job_shows_its_attempt` of
# read_attempts_tests.rs, and the mapping of `view::callback_status`.
#
# Differences from the Rust tests: a record is built by hand and shown with
# `view.result`; no store ends it, so the result a host reported is set on the
# record, and the job's own times are those the record holds.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import (
    Attempt,
    AttemptTrail,
    CallbackState,
    CallbackStatus,
    JobRecord,
    JobResult,
    JobState,
    JobTiming,
    ResourceUsage,
    ResultReason,
    StartFailure,
)
from js_jobs._ordered import OrderedSet
from js_jobs.codec.fixtures import at, bare_job, full_result
from js_proto import job as pb
from js_state import StoreTime
from js_types import FailureClass, HostId, JobId

from js_job_service.view import callback_status, job, result


def _record(id: String, state: JobState) raises -> JobRecord:
    """The job `id` in `state`, recorded at 1 s, placed at 2 s, started at 3 s
    and ended at 4 s, with no result."""
    var record = bare_job()
    record.id = JobId.parse(id)
    record.state = state
    record.submitted_at = at(1)
    record.placed_at = Optional[StoreTime](at(2))
    record.started_at = Optional[StoreTime](at(3))
    record.ended_at = Optional[StoreTime](at(4))
    return record^


def _reported(
    exit_code: Optional[Int32], reason: ResultReason, input_failure: Optional[String]
) -> JobResult:
    """What a host reported of a job that ran from 1 s to 4 s: nothing written
    and no usage."""
    return JobResult(
        exit_code=exit_code.copy(),
        reason=reason,
        stdout_tail=String(),
        stderr_tail=String(),
        truncated=False,
        timing=JobTiming(
            queued_at=at(1),
            placed_at=Optional[StoreTime](at(2)),
            started_at=Optional[StoreTime](at(3)),
            ended_at=at(4),
        ),
        usage=None,
        logs=None,
        cpu_series=None,
        memory_series=None,
        input_failure=input_failure.copy(),
    )


def test_every_way_a_job_ends_is_shown() raises:
    """For every way a job ends, `result` shows the job's state and the
    result's exit code, reason and usage. An exit of 0 succeeds, a wall limit
    and a memory stop fail with their reasons, a cancel of a running job is
    cancelled with its exit code; a lost job and each of the five start
    failures show their state with no exit code, reason, tail or usage, and the
    record's times.
    Catches a state or a reason mapped to another, and a result invented for a
    job that ended without one."""
    var states = List[JobState]()
    var reported = List[JobResult]()
    var wanted_states = List[Int]()
    var wanted_reasons = List[Int]()
    states.append(JobState.Succeeded)
    reported.append(_reported(Optional[Int32](0), ResultReason.Exit, None))
    wanted_states.append(pb.JobState.JOB_STATE_SUCCEEDED)
    wanted_reasons.append(pb.ResultReason.RESULT_REASON_EXIT)
    states.append(JobState.Failed)
    reported.append(_reported(None, ResultReason.WallLimit, None))
    wanted_states.append(pb.JobState.JOB_STATE_FAILED)
    wanted_reasons.append(pb.ResultReason.RESULT_REASON_WALL_LIMIT)
    states.append(JobState.Failed)
    reported.append(_reported(Optional[Int32](137), ResultReason.Memory, None))
    wanted_states.append(pb.JobState.JOB_STATE_FAILED)
    wanted_reasons.append(pb.ResultReason.RESULT_REASON_MEMORY)
    states.append(JobState.Cancelled)
    reported.append(_reported(Optional[Int32](143), ResultReason.Cancelled, None))
    wanted_states.append(pb.JobState.JOB_STATE_CANCELLED)
    wanted_reasons.append(pb.ResultReason.RESULT_REASON_CANCELLED)
    states.append(JobState.Failed)
    reported.append(_reported(Optional[Int32](137), ResultReason.HostMemory, None))
    wanted_states.append(pb.JobState.JOB_STATE_FAILED)
    wanted_reasons.append(pb.ResultReason.RESULT_REASON_HOST_MEMORY)
    states.append(JobState.Failed)
    reported.append(
        _reported(None, ResultReason.InputFailed, Optional[String]("input-unreadable"))
    )
    wanted_states.append(pb.JobState.JOB_STATE_FAILED)
    wanted_reasons.append(pb.ResultReason.RESULT_REASON_INPUT_FAILED)
    for i in range(len(states)):
        var record = _record("end-1", states[i])
        record.result = Optional[JobResult](reported[i].copy())
        var shown = result(record)
        assert_equal(shown.state.number(), wanted_states[i], String(i))
        assert_equal(shown.reason.number(), wanted_reasons[i], String(i))
        assert_equal(Bool(shown.exit_code), Bool(reported[i].exit_code), String(i))
        if reported[i].exit_code:
            assert_equal(shown.exit_code.value(), reported[i].exit_code.value(), String(i))
        assert_false(Bool(shown.usage), String(i))
        assert_equal(shown.attempt, 1)
        assert_equal(len(shown.stdout_tail), 0)
        assert_equal(len(shown.stderr_tail), 0)
        assert_false(shown.truncated)

    var no_result = List[JobState]()
    no_result.append(JobState.Lost)
    no_result.append(JobState.failed_to_start(StartFailure.NoCapacity))
    no_result.append(JobState.failed_to_start(StartFailure.StartTimeout))
    no_result.append(JobState.failed_to_start(StartFailure.ExclusiveNotReady))
    no_result.append(JobState.failed_to_start(StartFailure.AgentRefused))
    no_result.append(JobState.failed_to_start(StartFailure.InputUnavailable))
    for i in range(len(no_result)):
        var record = _record("none-1", no_result[i])
        var shown = result(record)
        var lost = no_result[i] == JobState.Lost
        assert_equal(
            shown.state.number(),
            pb.JobState.JOB_STATE_LOST if lost else pb.JobState.JOB_STATE_FAILED_TO_START,
            String(i),
        )
        assert_false(Bool(shown.exit_code), String(i))
        assert_equal(shown.reason.number(), pb.ResultReason.RESULT_REASON_UNSPECIFIED)
        assert_equal(len(shown.stdout_tail), 0)
        assert_equal(len(shown.stderr_tail), 0)
        assert_false(shown.truncated)
        assert_false(Bool(shown.usage))
        assert_false(Bool(shown.input_failure))
        assert_equal(shown.attempt, 1)
        var times = shown.times.value().copy()
        assert_equal(times.queued_at_ms, 1000)
        assert_equal(times.placed_at_ms.value(), 2000)
        assert_equal(times.started_at_ms.value(), 3000)
        assert_equal(times.ended_at_ms.value(), 4000)
        assert_equal(shown.times.value().queued_at_ms, job(record).times.value().queued_at_ms)


def test_a_stored_result_is_shown_whole() raises:
    """A result with every field a client reads shows its exit code, reason,
    the tails as bytes, the truncation flag, its own times (the end always
    present, the placement and start as stored), what the job used (CPU in
    whole microseconds, the peak memory, no disk, no GPU), the code of the
    input that failed, and the job's attempt; the lengths and series of the
    record are shown nowhere.
    Catches a tail shown as text, a unit mixed up, and a time taken from the
    record rather than from the result."""
    var record = _record("whole-1", JobState.Failed)
    record.submitted_at = at(100)
    var stored = full_result()
    stored.stdout_tail = String("out ") + chr(0xE9)
    stored.stderr_tail = "err"
    record.result = Optional[JobResult](stored^)
    var shown = result(record)
    assert_equal(shown.state.number(), pb.JobState.JOB_STATE_FAILED)
    assert_equal(shown.exit_code.value(), -9)
    assert_equal(shown.reason.number(), pb.ResultReason.RESULT_REASON_WALL_LIMIT)
    var out = String("out ") + chr(0xE9)
    assert_equal(len(shown.stdout_tail), out.byte_length())
    for i in range(len(shown.stdout_tail)):
        assert_equal(shown.stdout_tail[i], out.as_bytes()[i])
    assert_equal(len(shown.stderr_tail), 3)
    assert_equal(shown.stderr_tail[0], UInt8(ord("e")))
    assert_true(shown.truncated)
    var times = shown.times.value().copy()
    assert_equal(times.queued_at_ms, 1000)
    assert_equal(times.placed_at_ms.value(), 2000)
    assert_equal(times.started_at_ms.value(), 3000)
    assert_equal(times.ended_at_ms.value(), 4000)
    var usage = shown.usage.value().copy()
    assert_equal(usage.cpu_usec, 7_000_000)
    assert_equal(usage.peak_memory_bytes, 4096)
    assert_false(Bool(usage.disk_bytes))
    assert_equal(usage.gpus, 0)
    assert_equal(shown.input_failure.value(), "input-unreadable")
    assert_equal(shown.attempt, 1)


def test_a_result_without_placement_or_start_shows_them_absent() raises:
    """A result of a job that was never placed or started shows those times
    absent and its end present.
    Catches an absent time shown as 0."""
    var record = _record("never-1", JobState.Failed)
    var stored = _reported(None, ResultReason.Cancelled, None)
    stored.timing = JobTiming(
        queued_at=at(1), placed_at=None, started_at=None, ended_at=at(9)
    )
    record.result = Optional[JobResult](stored^)
    var times = result(record).times.value().copy()
    assert_equal(times.queued_at_ms, 1000)
    assert_false(Bool(times.placed_at_ms))
    assert_false(Bool(times.started_at_ms))
    assert_equal(times.ended_at_ms.value(), 9000)


def test_the_cpu_time_is_shown_in_whole_microseconds() raises:
    """What a job used shows its CPU time in whole microseconds, rounded down,
    and its peak memory as it is.
    Catches a rounded-up time and a unit mixed up."""
    var record = _record("usage-1", JobState.Succeeded)
    var stored = _reported(Optional[Int32](0), ResultReason.Exit, None)
    stored.usage = Optional[ResourceUsage](
        ResourceUsage(
            cpu_time_ns=1_999,
            peak_memory_bytes=1 << 30,
            cpu_throttle=None,
            cpu_pressure_some_ns=None,
            cpu_peak=None,
            peak_swap_bytes=Optional[UInt64](5),
            peak_open_files=Optional[UInt64](6),
        )
    )
    record.result = Optional[JobResult](stored^)
    var usage = result(record).usage.value().copy()
    assert_equal(usage.cpu_usec, 1)
    assert_equal(usage.peak_memory_bytes, UInt64(1) << 30)
    assert_false(Bool(usage.disk_bytes))
    assert_equal(usage.gpus, 0)


def test_a_refused_start_shows_its_code_and_detail() raises:
    """A job refused at its start shows the agent's code as
    `start_failure_detail` beside its failure code: `input-unavailable` as the
    input-unavailable code, another code as the agent-refused code; a job that
    failed to start with no detail, and one that did not fail to start, show it
    empty. The result of a refused job carries its state and times and no
    reason.
    Catches a detail dropped, one shown for a job that has none, and the new
    code mapped to another."""
    var detail = List[String]()
    var failure = List[StartFailure]()
    var wanted = List[Int]()
    detail.append("input-unavailable")
    failure.append(StartFailure.InputUnavailable)
    wanted.append(pb.StartFailureCode.START_FAILURE_CODE_INPUT_UNAVAILABLE)
    detail.append("input-not-allowed")
    failure.append(StartFailure.AgentRefused)
    wanted.append(pb.StartFailureCode.START_FAILURE_CODE_AGENT_REFUSED)
    detail.append("")
    failure.append(StartFailure.AgentRefused)
    wanted.append(pb.StartFailureCode.START_FAILURE_CODE_AGENT_REFUSED)
    detail.append("")
    failure.append(StartFailure.InputUnavailable)
    wanted.append(pb.StartFailureCode.START_FAILURE_CODE_INPUT_UNAVAILABLE)
    for i in range(len(detail)):
        var record = _record("refused-1", JobState.failed_to_start(failure[i]))
        if i < 2:
            record.start_failure_detail = Optional[String](detail[i])
        var shown = job(record)
        assert_equal(shown.state.number(), pb.JobState.JOB_STATE_FAILED_TO_START)
        assert_equal(shown.start_failure.number(), wanted[i])
        assert_equal(shown.start_failure_detail, detail[i])
        var ended = result(record)
        assert_equal(ended.state.number(), pb.JobState.JOB_STATE_FAILED_TO_START)
        assert_equal(ended.reason.number(), pb.ResultReason.RESULT_REASON_UNSPECIFIED)
        assert_equal(ended.times.value().ended_at_ms.value(), 4000)

    var exited = _record("exited-1", JobState.Succeeded)
    exited.result = Optional[JobResult](_reported(Optional[Int32](0), ResultReason.Exit, None))
    assert_equal(job(exited).start_failure_detail, "")


def test_an_input_failure_shows_its_reason_and_code() raises:
    """A job that ran and whose input failed shows state failed, no start
    failure and no detail, and a result with the input-failed reason, the raw
    exit code (also when absent) and the agent's code as `input_failure`; a
    job that exited by itself shows no `input_failure`.
    Catches an input failure shown as a plain exit, the code dropped, and one
    shown on another end."""
    var exit_codes = List[Optional[Int32]]()
    var codes = List[Optional[String]]()
    exit_codes.append(Optional[Int32](3))
    codes.append(Optional[String]("input-unreadable"))
    exit_codes.append(None)
    codes.append(Optional[String]("host-port-lost"))
    exit_codes.append(Optional[Int32](3))
    codes.append(None)
    for i in range(len(codes)):
        var record = _record("input-1", JobState.Failed)
        var reason = ResultReason.Exit
        if codes[i]:
            reason = ResultReason.InputFailed
        record.result = Optional[JobResult](_reported(exit_codes[i], reason, codes[i]))
        var shown = job(record)
        assert_equal(shown.state.number(), pb.JobState.JOB_STATE_FAILED)
        assert_equal(
            shown.start_failure.number(),
            pb.StartFailureCode.START_FAILURE_CODE_UNSPECIFIED,
        )
        assert_equal(shown.start_failure_detail, "")
        var ended = result(record)
        assert_equal(
            ended.reason.number(),
            pb.ResultReason.RESULT_REASON_INPUT_FAILED
            if codes[i]
            else pb.ResultReason.RESULT_REASON_EXIT,
        )
        assert_equal(Bool(ended.exit_code), Bool(exit_codes[i]))
        assert_equal(Bool(ended.input_failure), Bool(codes[i]))
        if codes[i]:
            assert_equal(ended.input_failure.value(), codes[i].value())


def test_a_result_ended_for_its_hosts_memory_shows_that_reason() raises:
    """A result whose reason is its host's memory shows the host-memory
    reason with its exit code kept, and the same result with the job's own
    memory as its reason shows the memory reason.
    Catches the host's memory shown as the job's own, as an exit, or as no
    reason."""
    var record = _record("host-memory-1", JobState.Failed)
    record.result = Optional[JobResult](
        _reported(Optional[Int32](137), ResultReason.HostMemory, None)
    )
    var shown = result(record)
    assert_equal(shown.reason.number(), pb.ResultReason.RESULT_REASON_HOST_MEMORY)
    assert_equal(shown.exit_code.value(), 137)
    record.result = Optional[JobResult](
        _reported(Optional[Int32](137), ResultReason.Memory, None)
    )
    assert_equal(result(record).reason.number(), pb.ResultReason.RESULT_REASON_MEMORY)


def test_the_result_of_a_retried_job_shows_its_attempt() raises:
    """The result of a job that ran a second attempt shows attempt 2 with a
    stored result (it exited) and without one (it failed to start on its second
    placement), and the job shows the same attempt.
    Catches a result that shows the first attempt, and an attempt read from the
    history's length instead of the record's current attempt."""
    var exited = _record("res-1", JobState.Succeeded)
    exited.attempt = AttemptTrail.from_parts(
        2, List[Attempt](), 0, None, OrderedSet[HostId]()
    )
    exited.result = Optional[JobResult](
        _reported(Optional[Int32](0), ResultReason.Exit, None)
    )
    assert_equal(result(exited).attempt, 2)
    assert_equal(job(exited).attempt, 2)

    var refused = _record("res-2", JobState.failed_to_start(StartFailure.StartTimeout))
    refused.attempt = AttemptTrail.from_parts(
        2, List[Attempt](), 0, None, OrderedSet[HostId]()
    )
    assert_equal(result(refused).attempt, 2)
    assert_equal(job(refused).attempt, 2)


def test_a_callback_status_is_shown_with_its_times_and_failure_word() raises:
    """Each of the five delivery states is shown as its own value; the tries,
    the three times (in milliseconds, each absent when absent) and the last
    failure's class by its word (empty when there is none) are shown as the
    record holds them.
    Catches a state mapped to a neighbour, a time in the wrong unit, a class
    shown by another name, and an absent time shown as 0."""
    var states = List[CallbackState]()
    var wanted = List[Int]()
    states.append(CallbackState.Armed)
    wanted.append(pb.CallbackState.CALLBACK_STATE_ARMED)
    states.append(CallbackState.Pending)
    wanted.append(pb.CallbackState.CALLBACK_STATE_PENDING)
    states.append(CallbackState.Delivered)
    wanted.append(pb.CallbackState.CALLBACK_STATE_DELIVERED)
    states.append(CallbackState.Expired)
    wanted.append(pb.CallbackState.CALLBACK_STATE_EXPIRED)
    states.append(CallbackState.Abandoned)
    wanted.append(pb.CallbackState.CALLBACK_STATE_ABANDONED)
    for i in range(len(states)):
        var bare = callback_status(
            CallbackStatus(
                state=states[i],
                tries=0,
                last_try_at=None,
                last_failure=None,
                delivered_at=None,
                deadline_at=None,
            )
        )
        assert_equal(bare.state.number(), wanted[i], String(states[i]))
        assert_equal(bare.tries, 0)
        assert_false(Bool(bare.last_try_at_ms))
        assert_equal(bare.last_failure, "")
        assert_false(Bool(bare.delivered_at_ms))
        assert_false(Bool(bare.deadline_at_ms))

    var classes = List[FailureClass]()
    classes.append(FailureClass.RefusedAddress)
    classes.append(FailureClass.Failed)
    for i in range(len(classes)):
        var shown = callback_status(
            CallbackStatus(
                state=CallbackState.Pending,
                tries=3,
                last_try_at=Optional[StoreTime](StoreTime(7_500_999_999)),
                last_failure=Optional[FailureClass](classes[i]),
                delivered_at=Optional[StoreTime](at(8)),
                deadline_at=Optional[StoreTime](at(86_400)),
            )
        )
        assert_equal(shown.tries, 3)
        assert_equal(shown.last_try_at_ms.value(), 7500)
        assert_equal(shown.last_failure, String(classes[i].as_str()))
        assert_true(shown.last_failure.byte_length() > 0)
        assert_equal(shown.delivered_at_ms.value(), 8000)
        assert_equal(shown.deadline_at_ms.value(), 86_400_000)
    assert_true(
        String(FailureClass.RefusedAddress.as_str())
        != String(FailureClass.Failed.as_str())
    )


def main() raises:
    test_every_way_a_job_ends_is_shown()
    test_a_stored_result_is_shown_whole()
    test_a_result_without_placement_or_start_shows_them_absent()
    test_the_cpu_time_is_shown_in_whole_microseconds()
    test_a_refused_start_shows_its_code_and_detail()
    test_an_input_failure_shows_its_reason_and_code()
    test_a_result_ended_for_its_hosts_memory_shows_that_reason()
    test_the_result_of_a_retried_job_shows_its_attempt()
    test_a_callback_status_is_shown_with_its_times_and_failure_word()
    print("test_view_result.mojo: PASS")
