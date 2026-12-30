# =============================================================================
# test_service.mojo: the service as a whole (js_job_service.service,
# dispatch, fleet, log).
#
# The port of the cases of crates/js-lease-server/src/job_api/access_tests.rs
# (which role may make which of the 14 calls), fleet_tests.rs (the fleet calls
# answer the operator gate, then `unimplemented`, decision D-b of step J28),
# and the log line of mod.rs. A call by path (`dispatch`) is the decode of its
# request, the call and the encode of its response, with tonic's answers for a
# body that does not decode or is too long.
#
# Differences from the Rust tests: no listener; the call is made on the typed
# method or by `dispatch`, and the log is `CallLog.capturing()`, whose lines are
# read back by the test.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from connect import (
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_UNAUTHENTICATED,
    GRPC_STATUS_UNIMPLEMENTED,
)
from proto_codec import decode_proto, encode_proto

from js_proto.job import JobState as WireState
from js_proto.service import (
    CancelJobRequest,
    CancelJobResponse,
    GetJobRequest,
    GetJobResponse,
    GetLogsRequest,
    GetLogsResponse,
    GetResultRequest,
    GetResultResponse,
    ListHostsRequest,
    SubmitJobResponse,
)
from js_state import Fake, Flaw

from js_job_service.caller import Caller
from js_job_service.dispatch import (
    BODY_LIMIT,
    SERVED_CALL_COUNT,
    SERVICE_PATH,
    rpc_of,
    served_calls,
)
from js_job_service.log import CallLog, code_name, is_quiet_call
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
    submit_request,
    wire,
)

comptime Store_ = Fake


def _rig() raises -> Rig[Store_]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[Store_](Fake.with_flaw(clock.copy(), Flaw.NONE))
    var rig = Rig[Store_](store^, clock^, Fixed(True))
    rig.service = rig.service^.with_log(CallLog.capturing())
    return rig^


def _call(
    rig: Rig[Store_], who: Optional[Caller], rpc: String
) raises -> Optional[CallStatus]:
    """The status of the call `rpc` with an empty request, as `who`."""
    try:
        _ = rig.service.dispatch(who, String(SERVICE_PATH) + rpc, List[UInt8]())
        return None
    except e:
        return Optional[CallStatus](e^)


def test_fourteen_calls_are_served() raises:
    """The service names 14 calls, each under the service's path, and a path
    that names none is no call."""
    var calls = served_calls()
    assert_equal(len(calls), SERVED_CALL_COUNT)
    assert_equal(SERVED_CALL_COUNT, 14)
    for i in range(len(calls)):
        assert_equal(rpc_of(String(SERVICE_PATH) + calls[i]).value(), calls[i])
    assert_false(Bool(rpc_of("/jobscheduler.v1.JobService/Nothing")))
    assert_false(Bool(rpc_of("/other.Service/GetJob")))
    assert_false(Bool(rpc_of("")))


def test_each_fleet_call_answers_the_operator_gate_then_unimplemented() raises:
    """Each of the eight fleet calls is UNAUTHENTICATED with no caller,
    PERMISSION_DENIED `operator-only` to a client and to a reader, and
    UNIMPLEMENTED `unimplemented` to an operator."""
    var rig = _rig()
    var fleet_rpcs: List[String] = [
        "ListHosts",
        "CordonHost",
        "UncordonHost",
        "ClearHostTaint",
        "RetireHost",
        "ListPools",
        "ListProviders",
        "GetUsage",
    ]
    for rpc in fleet_rpcs:
        expect(_call(rig, None, rpc), GRPC_STATUS_UNAUTHENTICATED, "")
        expect(_call(rig, ci(), rpc), GRPC_STATUS_PERMISSION_DENIED, "operator-only")
        expect(_call(rig, bridge(), rpc), GRPC_STATUS_PERMISSION_DENIED, "operator-only")
        expect(_call(rig, ops(), rpc), GRPC_STATUS_UNIMPLEMENTED, "unimplemented")


def test_each_job_call_answers_the_role_table() raises:
    """A call no bearer check admitted is UNAUTHENTICATED for all six job
    calls; a reader may read and not write (`read-only` for SubmitJob and
    CancelJob); a client and an operator may make all six."""
    var rig = _rig()
    var served_rpcs: List[String] = [
        "SubmitJob", "GetJob", "ListJobs", "CancelJob", "GetResult", "GetLogs"
    ]
    for rpc in served_rpcs:
        expect(_call(rig, None, rpc), GRPC_STATUS_UNAUTHENTICATED, "")
    expect(_call(rig, bridge(), "SubmitJob"), GRPC_STATUS_PERMISSION_DENIED, "read-only")
    expect(_call(rig, bridge(), "CancelJob"), GRPC_STATUS_PERMISSION_DENIED, "read-only")
    assert_false(Bool(_call(rig, bridge(), "ListJobs")))
    assert_false(Bool(_call(rig, ci(), "ListJobs")))
    assert_false(Bool(_call(rig, ops(), "ListJobs")))


def test_a_call_by_path_decodes_its_request_and_encodes_its_response() raises:
    """A SubmitJob and a GetJob by path round-trip: the response bytes decode
    to the job made and read."""
    var rig = _rig()
    var body = encode_proto(submit_request(wire("job-1")))
    var made = rig.service.dispatch(
        ci(), String(SERVICE_PATH) + "SubmitJob", body
    )
    var decoded = decode_proto[SubmitJobResponse](made.copy())
    assert_equal(decoded.job.value().id, "job-1")
    assert_equal(decoded.job.value().state.value, WireState.JOB_STATE_QUEUED)
    var read = rig.service.dispatch(
        ci(),
        String(SERVICE_PATH) + "GetJob",
        encode_proto(GetJobRequest(job_id="job-1")),
    )
    assert_equal(decode_proto[GetJobResponse](read.copy()).job.value().id, "job-1")
    var logs_request = blank[GetLogsRequest]()
    logs_request.job_id = String("job-1")
    var logs = rig.service.dispatch(
        ci(), String(SERVICE_PATH) + "GetLogs", encode_proto(logs_request)
    )
    assert_equal(len(decode_proto[GetLogsResponse](logs.copy()).stdout_tail), 0)
    var cancelled = rig.service.dispatch(
        ci(),
        String(SERVICE_PATH) + "CancelJob",
        encode_proto(CancelJobRequest(job_id="job-1")),
    )
    assert_equal(
        decode_proto[CancelJobResponse](cancelled.copy()).job.value().state.value,
        WireState.JOB_STATE_CANCELLED,
    )
    var result = rig.service.dispatch(
        ci(),
        String(SERVICE_PATH) + "GetResult",
        encode_proto(GetResultRequest(job_id="job-1")),
    )
    assert_equal(
        decode_proto[GetResultResponse](result.copy()).result.value().state.value,
        WireState.JOB_STATE_CANCELLED,
    )


def test_a_path_that_names_no_call_is_unimplemented() raises:
    """A path that is none of the 14 is UNIMPLEMENTED `unimplemented`."""
    var rig = _rig()
    var failed = Optional[CallStatus]()
    try:
        _ = rig.service.dispatch(ops(), "/jobscheduler.v1.JobService/Nope", List[UInt8]())
    except e:
        failed = Optional[CallStatus](e^)
    expect(failed, GRPC_STATUS_UNIMPLEMENTED, "unimplemented")


def test_a_body_that_does_not_decode_is_internal_and_one_too_long_out_of_range() raises:
    """A body that is not a request is INTERNAL `failed to decode Protobuf
    message: ...`, as tonic answers it; one over 64 KiB is OUT_OF_RANGE with
    tonic's text, and is not decoded."""
    var rig = _rig()
    var junk = List[UInt8]()
    junk.append(0xFF)
    junk.append(0xFF)
    var failed = Optional[CallStatus]()
    try:
        _ = rig.service.dispatch(ops(), String(SERVICE_PATH) + "GetJob", junk)
    except e:
        failed = Optional[CallStatus](e^)
    assert_true(Bool(failed))
    assert_equal(failed.value().code, GRPC_STATUS_INTERNAL)
    assert_true(failed.value().message.startswith("failed to decode Protobuf message: "))

    var big = List[UInt8]()
    for _ in range(BODY_LIMIT + 1):
        big.append(0)
    var long = Optional[CallStatus]()
    try:
        _ = rig.service.dispatch(ops(), String(SERVICE_PATH) + "GetJob", big)
    except e:
        long = Optional[CallStatus](e^)
    expect(
        long,
        GRPC_STATUS_OUT_OF_RANGE,
        "Error, decoded message length too large: found "
        + String(BODY_LIMIT + 1)
        + " bytes, the limit is: 65536 bytes",
    )


def test_a_call_writes_one_line_with_its_caller_target_outcome_and_code() raises:
    """An answered GetJob is one debug line; a missed one is debug and
    `not-found`; a denied fleet call is an info line; each names the call, the
    client, the role, the job, the outcome and the tonic name of the code."""
    var rig = _rig()
    _ = rig.service.submit_job(ci(), submit_request(wire("job-1")))
    _ = rig.service.get_job(ci(), GetJobRequest(job_id="job-1"))
    _ = _call(rig, ci(), "ListHosts")
    var failed = Optional[CallStatus]()
    try:
        _ = rig.service.get_job(ci(), GetJobRequest(job_id="nothing"))
    except e:
        failed = Optional[CallStatus](e^)
    assert_true(Bool(failed))
    var lines = rig.service.log.lines()
    assert_equal(
        lines[1],
        "DEBUG job service call call=GetJob client=ci role=client job=job-1"
        " target=job-1 outcome=ok code=Ok",
    )
    assert_equal(
        lines[2],
        "INFO job service call call=ListHosts client=ci role=client job="
        " target= outcome=denied code=PermissionDenied",
    )
    assert_equal(
        lines[3],
        "DEBUG job service call call=GetJob client=ci role=client job=nothing"
        " target=nothing outcome=not-found code=NotFound",
    )


def test_the_names_of_the_codes_and_the_quiet_calls() raises:
    """`code_name` writes tonic's names and `is_quiet_call` holds the nine calls
    that write their answered line at debug; CancelJob and the host writes
    write at info."""
    assert_equal(code_name(GRPC_STATUS_NOT_FOUND), "NotFound")
    assert_equal(code_name(GRPC_STATUS_UNIMPLEMENTED), "Unimplemented")
    assert_equal(code_name(GRPC_STATUS_INTERNAL), "Internal")
    var named: List[Tuple[Int, String]] = [
        (0, "Ok"),
        (1, "Cancelled"),
        (3, "InvalidArgument"),
        (4, "DeadlineExceeded"),
        (6, "AlreadyExists"),
        (7, "PermissionDenied"),
        (8, "ResourceExhausted"),
        (9, "FailedPrecondition"),
        (10, "Aborted"),
        (11, "OutOfRange"),
        (14, "Unavailable"),
        (15, "DataLoss"),
        (16, "Unauthenticated"),
        (2, "Unknown"),
        (99, "Unknown"),
    ]
    for i in range(len(named)):
        assert_equal(code_name(UInt8(named[i][0])), named[i][1])
    assert_true(is_quiet_call("SubmitJob"))
    assert_true(is_quiet_call("GetUsage"))
    assert_false(is_quiet_call("CancelJob"))
    assert_false(is_quiet_call("CordonHost"))
    assert_false(is_quiet_call("RetireHost"))


def main() raises:
    test_fourteen_calls_are_served()
    test_each_fleet_call_answers_the_operator_gate_then_unimplemented()
    test_each_job_call_answers_the_role_table()
    test_a_call_by_path_decodes_its_request_and_encodes_its_response()
    test_a_path_that_names_no_call_is_unimplemented()
    test_a_body_that_does_not_decode_is_internal_and_one_too_long_out_of_range()
    test_a_call_writes_one_line_with_its_caller_target_outcome_and_code()
    test_the_names_of_the_codes_and_the_quiet_calls()
    print("test_service: PASS")
