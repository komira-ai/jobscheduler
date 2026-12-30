# =============================================================================
# test_read.mojo: the single-job reads (js_job_service.read: GetJob, GetResult,
# GetLogs), through the service.
#
# The port of the cases of crates/js-lease-server/src/job_api/read_tests.rs
# and logs_tests.rs that need no listener: a job id that is not one is refused
# naming `jobId`; a job with no row and a job of another client answer the same
# NOT_FOUND `unknown-job`; a job past its retention end is `expired`; an
# unfinished job's result is `not-finished`; a reader sees a job with its
# environment values and callback URL left empty; GetLogs answers the tails and,
# for a stream, FAILED_PRECONDITION `no-log-sink` (decision D-c of step J28).
#
# Differences from the Rust tests: the jobs are made through the service's own
# SubmitJob, and ended by CancelJob, where Rust writes rows; a read of a job
# past its retention end is made by moving the store's clock, where Rust moves
# a manual clock too.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from connect import (
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNAUTHENTICATED,
)

from js_proto.job import JobState as WireState
from js_proto.job import Callback
from js_proto.service import LogStream
from js_proto.service import (
    CancelJobRequest,
    GetJobRequest,
    GetLogsRequest,
    GetResultRequest,
)
from js_state import Fake, Flaw

from js_job_service.caller import Caller
from js_job_service.status import CallStatus
from js_job_service.testing import (
    Fixed,
    Rig,
    START_NS,
    blank,
    bridge,
    ci,
    expect,
    ops,
    other,
    submit_request,
    wire,
)

comptime Store_ = Fake


def _rig() raises -> Rig[Store_]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Store_](Fake.with_flaw(clock.copy(), Flaw.NONE))
    return Rig[Store_](store^, clock^, Fixed(True))


def _get(rig: Rig[Store_], who: Optional[Caller], id: String) -> Optional[CallStatus]:
    try:
        _ = rig.service.get_job(who, GetJobRequest(job_id=id))
        return None
    except e:
        return Optional[CallStatus](e^)


def _result(rig: Rig[Store_], who: Optional[Caller], id: String) -> Optional[CallStatus]:
    try:
        _ = rig.service.get_result(who, GetResultRequest(job_id=id))
        return None
    except e:
        return Optional[CallStatus](e^)


def _logs(
    rig: Rig[Store_], who: Optional[Caller], id: String, stream: Int
) raises -> Optional[CallStatus]:
    var request = blank[GetLogsRequest]()
    request.job_id = id.copy()
    request.stream = LogStream(stream)
    try:
        _ = rig.service.get_logs(who, request)
        return None
    except e:
        return Optional[CallStatus](e^)


def test_a_job_is_read_by_its_id() raises:
    """GetJob answers the job as recorded: its id, its state and its client."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    var got = rig.service.get_job(ci(), GetJobRequest(job_id="job-1"))
    assert_equal(got.job.value().id, "job-1")
    assert_equal(got.job.value().state.value, WireState.JOB_STATE_QUEUED)
    assert_equal(got.job.value().client.value(), "ci")


def test_a_job_id_that_is_not_one_is_refused_naming_it() raises:
    """An empty id and an id of characters no id holds are INVALID_ARGUMENT
    `field: jobId`, for each of the three reads."""
    var rig = _rig()
    var _bad_list: List[String] = ["", "a b", "UPPER/case"]
    for bad in _bad_list:
        expect(_get(rig, ops(), bad), GRPC_STATUS_INVALID_ARGUMENT, "field: jobId")
        expect(_result(rig, ops(), bad), GRPC_STATUS_INVALID_ARGUMENT, "field: jobId")
        expect(
            _logs(rig, ops(), bad, 0), GRPC_STATUS_INVALID_ARGUMENT, "field: jobId"
        )


def test_a_job_with_no_row_and_another_clients_job_answer_the_same() raises:
    """A job that does not exist and a job of another client are both NOT_FOUND
    `unknown-job`; only the log's mark tells them apart. A reader and an
    operator read every job. Catches an answer that tells a client which ids
    exist."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    expect(_get(rig, other(), "job-1"), GRPC_STATUS_NOT_FOUND, "unknown-job")
    expect(_get(rig, other(), "nothing"), GRPC_STATUS_NOT_FOUND, "unknown-job")
    expect(_result(rig, other(), "job-1"), GRPC_STATUS_NOT_FOUND, "unknown-job")
    expect(_logs(rig, other(), "job-1", 0), GRPC_STATUS_NOT_FOUND, "unknown-job")
    assert_false(Bool(_get(rig, bridge(), "job-1")))
    assert_false(Bool(_get(rig, ops(), "job-1")))
    expect(_get(rig, None, "job-1"), GRPC_STATUS_UNAUTHENTICATED, "")


def test_the_result_of_a_job_that_has_not_ended_is_not_finished() raises:
    """GetResult of a queued job is FAILED_PRECONDITION `not-finished`; once the
    job is cancelled it answers a result in the cancelled state."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    expect(_result(rig, ci(), "job-1"), GRPC_STATUS_FAILED_PRECONDITION, "not-finished")
    _ = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-1"))
    var got = rig.service.get_result(ci(), GetResultRequest(job_id="job-1"))
    assert_equal(got.result.value().state.value, WireState.JOB_STATE_CANCELLED)


def test_a_job_past_its_retention_end_is_expired_for_results_and_logs_not_for_the_job() raises:
    """Until the retention end an ended job's result and logs are served; after
    it, before the sweep deletes the row, GetResult and GetLogs are NOT_FOUND
    `expired` while GetJob still answers the row. Catches an expired result
    served from a row the sweep has not yet reached."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    _ = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-1"))
    assert_false(Bool(_result(rig, ci(), "job-1")))
    var window = rig.jobs[].retention().window_ns()
    rig.clock.advance_ns(window)
    expect(_result(rig, ci(), "job-1"), GRPC_STATUS_NOT_FOUND, "expired")
    expect(_logs(rig, ci(), "job-1", 0), GRPC_STATUS_NOT_FOUND, "expired")
    assert_false(Bool(_get(rig, ci(), "job-1")))


def test_a_reader_sees_no_environment_value_and_no_callback_url() raises:
    """A reader's GetJob keeps the names of the job's environment and empties
    their values and the callback's URL; the client that submitted the job sees
    them as given. Catches a secret shown to a reader."""
    var rig = _rig()
    var spec = wire("job-s")
    spec.env[String("TOKEN")] = String("hunter2")
    var callback = blank[Callback]()
    callback.url = String("https://callback.example/done")
    callback.signing_key = List[UInt8](length=64, fill=UInt8(2))
    spec.callback = Optional[Callback](callback^)
    _ = rig.service.submit_job(ci(), submit_request(spec))
    var seen = rig.service.get_job(bridge(), GetJobRequest(job_id="job-s"))
    assert_equal(seen.job.value().spec.value().env[String("TOKEN")], "")
    assert_equal(seen.job.value().spec.value().callback.value().url, "")
    var own = rig.service.get_job(ci(), GetJobRequest(job_id="job-s"))
    assert_equal(own.job.value().spec.value().env[String("TOKEN")], "hunter2")
    assert_equal(
        own.job.value().spec.value().callback.value().url, "https://callback.example/done"
    )


def test_logs_without_a_stream_answer_the_tails_and_with_one_no_log_sink() raises:
    """GetLogs with no stream answers the job's state and its tails (empty for
    a job with no result); with stdout or stderr it is FAILED_PRECONDITION
    `no-log-sink`."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    var request = blank[GetLogsRequest]()
    request.job_id = String("job-1")
    var got = rig.service.get_logs(ci(), request)
    assert_equal(got.state.value, WireState.JOB_STATE_QUEUED)
    assert_equal(len(got.stdout_tail), 0)
    assert_equal(len(got.stderr_tail), 0)
    assert_false(got.truncated)
    expect(
        _logs(rig, ci(), "job-1", LogStream.LOG_STREAM_STDOUT),
        GRPC_STATUS_FAILED_PRECONDITION,
        "no-log-sink",
    )
    expect(
        _logs(rig, ci(), "job-1", LogStream.LOG_STREAM_STDERR),
        GRPC_STATUS_FAILED_PRECONDITION,
        "no-log-sink",
    )


def test_the_tails_of_a_cancelled_job_are_served_from_its_result() raises:
    """GetLogs of an ended job answers the tails its result holds (none for a
    job cancelled before it ran) and no data, and is at its end."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    _ = rig.service.cancel_job(ci(), CancelJobRequest(job_id="job-1"))
    var request = blank[GetLogsRequest]()
    request.job_id = String("job-1")
    var got = rig.service.get_logs(ci(), request)
    assert_equal(len(got.stdout_tail), 0)
    assert_equal(len(got.stderr_tail), 0)
    assert_false(got.truncated)


def main() raises:
    test_the_tails_of_a_cancelled_job_are_served_from_its_result()
    test_a_job_is_read_by_its_id()
    test_a_job_id_that_is_not_one_is_refused_naming_it()
    test_a_job_with_no_row_and_another_clients_job_answer_the_same()
    test_the_result_of_a_job_that_has_not_ended_is_not_finished()
    test_a_job_past_its_retention_end_is_expired_for_results_and_logs_not_for_the_job()
    test_a_reader_sees_no_environment_value_and_no_callback_url()
    test_logs_without_a_stream_answer_the_tails_and_with_one_no_log_sink()
    print("test_read: PASS")
