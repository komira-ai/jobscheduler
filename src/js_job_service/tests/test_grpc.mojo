# =============================================================================
# test_grpc.mojo: the gRPC binding of the job service (js_job_service.grpc).
#
# No socket: `dispatch_grpc` is called with the metadata, the path and the
# envelope komira's h2 serve loop hands a handler, over a service on a fake
# store and a manual clock. The behaviour each test holds:
#   * the `authorization` metadata names the caller as the Bearer middleware
#     does (each client's token; none, a wrong token, another scheme or an
#     empty value name nobody; the first field of a repeated one is read);
#   * a call that presents no client's token is UNAUTHENTICATED with an empty
#     message, whatever path or body it names, and acts on nothing;
#   * a call with a client's token is made as that client and answered with
#     the response message in one envelope and status OK;
#   * a refused call answers its code, its message and, for a refused submit,
#     details equal to `CallStatus.details()`; a status with no refusal has
#     none; a message with a byte outside the safe set is percent-encoded;
#   * a body that is no single envelope is INTERNAL;
#   * `grpc_now_ns` reads the clock the binding was given;
#   * a request of another content type is 401 with no token and 415 with one,
#     and a streaming call is UNIMPLEMENTED.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from connect import grpc_decode_unary, grpc_encode_unary
from http_core.codec.h2.hpack import HpackHeader
from http_core.transport.grpc_emit import GRPC_KIND_UNARY, GrpcResponse
from http_core.transport.grpc_metadata import GrpcMetadata
from proto_codec import Serializable, decode_proto, encode_proto

from js_config.clients import Role
from js_jobs import JobStore, RandomIds
from js_proto.service import GetJobRequest, SubmitJobResponse
from js_state import Fake, Flaw

from js_job_service.caller import Caller
from js_job_service.dispatch import SERVICE_PATH
from js_job_service.grpc import JobGrpc, caller_of_metadata, is_grpc, status_response
from js_job_service.service import JobService
from js_job_service.status import CallStatus
from js_job_service.submit import SubmitCtx
from js_job_service.testing import (
    CEILING_NS,
    START_NS,
    TOKEN_BRIDGE,
    TOKEN_CI,
    TOKEN_OPS,
    Fixed,
    clients,
    submit_request,
    wire,
)

comptime _Store = Fake
comptime _Service = JobService[_Store, RandomIds, Fixed, ManualClock]
comptime _Grpc = JobGrpc[_Store, RandomIds, Fixed, ManualClock, ManualClock]
comptime _CT = "application/grpc"


def _service() raises -> ArcPointer[_Service]:
    var clock = ManualClock(START_NS)
    var store = ArcPointer[_Store](Fake.with_flaw(clock.copy(), Flaw.NONE))
    var opened = Optional[JobStore[_Store, RandomIds]]()
    try:
        opened = Optional[JobStore[_Store, RandomIds]](
            JobStore[_Store, RandomIds].new(store.copy(), RandomIds())
        )
    except e:
        raise Error("the job tables open: " + String(e))
    var jobs = ArcPointer[JobStore[_Store, RandomIds]](opened.take())
    var ctx = SubmitCtx[Fixed](CEILING_NS, Fixed(True))
    return ArcPointer[_Service](
        _Service(jobs^, ManualClock(), Optional[SubmitCtx[Fixed]](ctx^))
    )


def _binding(clock: ManualClock) raises -> _Grpc:
    return _Grpc(_service(), clients(), clock.copy())


def _metadata(authorization: Optional[String]) -> GrpcMetadata:
    """The metadata of a call: the pseudo headers komira drops, the content
    type, and the `authorization` field when there is one."""
    var headers = List[HpackHeader]()
    headers.append(HpackHeader(String(":method"), String("POST")))
    headers.append(HpackHeader(String(":path"), String("/x")))
    headers.append(HpackHeader(String("content-type"), String(_CT)))
    if authorization:
        headers.append(HpackHeader(String("authorization"), authorization.value()))
    return GrpcMetadata.from_request_headers(headers)


def _bearer(token: String) -> Optional[String]:
    return Optional[String]("Bearer " + token)


def _path(rpc: String) -> String:
    return String(SERVICE_PATH) + rpc


def _envelope[T: Serializable](message: T) raises -> List[UInt8]:
    var bytes = encode_proto(message)
    return grpc_encode_unary(Span(bytes))


def _call(
    mut binding: _Grpc, authorization: Optional[String], path: String, body: List[UInt8]
) -> GrpcResponse:
    return binding.dispatch_grpc(path, String(_CT), _metadata(authorization), body)


def _submit_body(id: String) raises -> List[UInt8]:
    return _envelope(submit_request(wire(id)))


def test_the_authorization_metadata_names_the_caller_as_the_bearer_check_does() raises:
    """Each client's token names that client and its role; no field, a wrong
    token, another scheme and a bare scheme name nobody; the first of two
    fields is the one read."""
    var all = clients()
    var ops = caller_of_metadata(all, _metadata(_bearer(String(TOKEN_OPS))))
    assert_equal(ops.value(), Caller(String("ops"), Role.Operator))
    var ci = caller_of_metadata(all, _metadata(_bearer(String(TOKEN_CI))))
    assert_equal(ci.value(), Caller(String("ci"), Role.Client))
    var bridge = caller_of_metadata(all, _metadata(Optional[String]("bearer " + String(TOKEN_BRIDGE))))
    assert_equal(bridge.value(), Caller(String("bridge"), Role.Reader))
    assert_false(Bool(caller_of_metadata(all, _metadata(None))))
    assert_false(Bool(caller_of_metadata(all, _metadata(_bearer(String("no-such-token"))))))
    assert_false(Bool(caller_of_metadata(all, _metadata(Optional[String]("Basic " + String(TOKEN_CI))))))
    assert_false(Bool(caller_of_metadata(all, _metadata(Optional[String]("Bearer")))))
    assert_false(Bool(caller_of_metadata(all, _metadata(Optional[String](String(TOKEN_CI))))))
    var twice = List[HpackHeader]()
    twice.append(HpackHeader(String("authorization"), "Bearer " + String(TOKEN_CI)))
    twice.append(HpackHeader(String("authorization"), "Bearer " + String(TOKEN_OPS)))
    var first = caller_of_metadata(all, GrpcMetadata.from_request_headers(twice))
    assert_equal(first.value(), Caller(String("ci"), Role.Client))


def test_a_call_with_no_token_or_a_wrong_one_is_unauthenticated_with_an_empty_message() raises:
    """No token, a wrong token and another scheme are UNAUTHENTICATED (16)
    with an empty message, no body and no details, for a call of the
    service, of a path that is none, and of a body that is no envelope; the
    submit among them acts on nothing."""
    var binding = _binding(ManualClock())
    var presented = List[Optional[String]]()
    presented.append(None)
    presented.append(_bearer(String("no-such-token")))
    presented.append(Optional[String]("Basic abc"))
    for i in range(len(presented)):
        var paths = List[String]()
        paths.append(_path("SubmitJob"))
        paths.append(_path("Nothing"))
        paths.append(String("/other.Service/Call"))
        for j in range(len(paths)):
            var answered = _call(binding, presented[i], paths[j], _submit_body("j1"))
            assert_equal(Int(answered.grpc_status), 16)
            assert_equal(answered.grpc_message, "")
            assert_equal(len(answered.body), 0)
            assert_false(Bool(answered.grpc_status_details))
            assert_equal(Int(answered.http_status), 200)
            assert_true(answered.emit_trailer)
        var garbage = List[UInt8]()
        garbage.append(UInt8(1))
        var bad = _call(binding, presented[i], _path("GetJob"), garbage)
        assert_equal(Int(bad.grpc_status), 16)
    var read = _call(binding, _bearer(String(TOKEN_CI)), _path("GetJob"), _envelope(GetJobRequest(job_id="j1")))
    assert_equal(Int(read.grpc_status), 5)


def test_a_call_with_a_clients_token_is_made_as_that_client_and_answered_in_an_envelope() raises:
    """A submit of the client `ci` is OK with the job in one envelope and the
    job reads back for `ci`; a submit with the reader's token is
    PERMISSION_DENIED `read-only`: the role comes from the token."""
    var binding = _binding(ManualClock())
    var made = _call(binding, _bearer(String(TOKEN_CI)), _path("SubmitJob"), _submit_body("j1"))
    assert_equal(Int(made.grpc_status), 0)
    assert_equal(made.grpc_message, "")
    assert_equal(Int(made.http_status), 200)
    assert_equal(made.content_type, "application/grpc")
    assert_true(made.emit_trailer)
    assert_false(Bool(made.grpc_status_details))
    var message = List[UInt8](grpc_decode_unary(Span(made.body)))
    var job = decode_proto[SubmitJobResponse](message^).job.value().copy()
    assert_equal(job.id, "j1")
    var got = _call(binding, _bearer(String(TOKEN_CI)), _path("GetJob"), _envelope(GetJobRequest(job_id="j1")))
    assert_equal(Int(got.grpc_status), 0)
    var reader = _call(binding, _bearer(String(TOKEN_BRIDGE)), _path("SubmitJob"), _submit_body("j2"))
    assert_equal(Int(reader.grpc_status), 7)
    assert_equal(reader.grpc_message, "read-only")


def test_a_refused_submit_answers_its_code_message_and_details() raises:
    """A second submit of a job id with another job is ALREADY_EXISTS (6) with
    the refusal's text `the job id names a different job`, and its details are the bytes `CallStatus.details()` gives for the
    status the service raised."""
    var service = _service()
    var binding = _Grpc(service, clients(), ManualClock())
    var first = _call(binding, _bearer(String(TOKEN_CI)), _path("SubmitJob"), _submit_body("j1"))
    assert_equal(Int(first.grpc_status), 0)
    var other = wire("j1")
    other.command = String("other")
    var second = _call(
        binding, _bearer(String(TOKEN_CI)), _path("SubmitJob"), _envelope(submit_request(other))
    )
    var raised = Optional[CallStatus]()
    var again = encode_proto(submit_request(other))
    try:
        _ = service[].dispatch(clients_caller(), _path("SubmitJob"), again)
    except e:
        raised = Optional[CallStatus](e^)
    assert_true(Bool(raised), "the service refuses the second submit")
    var status = raised.take()
    assert_equal(Int(second.grpc_status), 6)
    assert_equal(second.grpc_message, "the job id names a different job")
    assert_equal(Int(second.grpc_status), Int(status.code))
    assert_equal(len(second.body), 0)
    assert_equal(second.http_status, UInt16(200))
    assert_true(Bool(second.grpc_status_details))
    var expected = status.details()
    assert_true(len(expected) > 0)
    assert_equal(len(second.grpc_status_details.value()), len(expected))
    for i in range(len(expected)):
        assert_equal(Int(second.grpc_status_details.value()[i]), Int(expected[i]))


def clients_caller() -> Optional[Caller]:
    return Optional[Caller](Caller(String("ci"), Role.Client))


def test_a_status_with_no_refusal_has_no_details_and_its_message_is_percent_encoded() raises:
    """`status_response` of NOT_FOUND `unknown-job` has no details; a message
    with a space and a percent sign reaches the trailer percent-encoded."""
    var plain = status_response(CallStatus.unknown_job())
    assert_equal(Int(plain.grpc_status), 5)
    assert_equal(plain.grpc_message, "unknown-job")
    assert_false(Bool(plain.grpc_status_details))
    var odd = status_response(CallStatus.invalid_argument(String("a b%")))
    assert_equal(Int(odd.grpc_status), 3)
    assert_equal(odd.grpc_message, "a b%25")
    var empty = status_response(CallStatus.unauthenticated())
    assert_equal(empty.grpc_message, "")


def test_a_body_that_is_no_single_envelope_is_internal() raises:
    """An empty body, a truncated envelope and two envelopes are INTERNAL
    (13) for a client that is admitted."""
    var binding = _binding(ManualClock())
    var bodies = List[List[UInt8]]()
    bodies.append(List[UInt8]())
    var short = List[UInt8]()
    short.append(UInt8(0))
    short.append(UInt8(0))
    bodies.append(short^)
    var two = _envelope(GetJobRequest(job_id="j1"))
    two.extend(_envelope(GetJobRequest(job_id="j1")))
    bodies.append(two^)
    for i in range(len(bodies)):
        var answered = _call(binding, _bearer(String(TOKEN_CI)), _path("GetJob"), bodies[i])
        assert_equal(Int(answered.grpc_status), 13)
        assert_equal(len(answered.body), 0)


def test_the_serve_loops_clock_is_the_one_the_binding_was_given() raises:
    """`grpc_now_ns` reads the clock it was given, and follows it."""
    var clock = ManualClock(5)
    var binding = _binding(clock)
    assert_equal(binding.grpc_now_ns(), UInt64(5))
    clock.advance_ns(7)
    assert_equal(binding.grpc_now_ns(), UInt64(12))


def test_a_request_of_another_content_type_is_401_with_no_token_and_415_with_one() raises:
    """A JSON request over h2 is not served: 401 with no client's token, 415
    with one, no trailer; `is_grpc` is the prefix `application/grpc`."""
    var binding = _binding(ManualClock())
    var none = binding.dispatch_grpc(
        _path("GetJob"), String("application/json"), _metadata(None), List[UInt8]()
    )
    assert_equal(Int(none.http_status), 401)
    assert_false(none.emit_trailer)
    assert_equal(len(none.body), 0)
    var some = binding.dispatch_grpc(
        _path("GetJob"), String("application/json"), _metadata(_bearer(String(TOKEN_CI))), List[UInt8]()
    )
    assert_equal(Int(some.http_status), 415)
    assert_false(some.emit_trailer)
    assert_true(is_grpc("application/grpc"))
    assert_true(is_grpc("application/grpc+proto"))
    assert_false(is_grpc("application/json"))
    assert_false(is_grpc(""))


def test_a_streaming_call_is_unimplemented() raises:
    """The service streams nothing: every path is unary and a streaming
    dispatch answers UNIMPLEMENTED (12)."""
    var binding = _binding(ManualClock())
    assert_equal(Int(binding.grpc_stream_kind(_path("GetLogs"))), Int(GRPC_KIND_UNARY))
    var answered = binding.dispatch_grpc_stream(
        _path("GetLogs"), String(_CT), UInt8(1), _metadata(_bearer(String(TOKEN_CI))), List[UInt8]()
    )
    assert_equal(Int(answered.grpc_status), 12)


def main() raises:
    test_the_authorization_metadata_names_the_caller_as_the_bearer_check_does()
    test_a_call_with_no_token_or_a_wrong_one_is_unauthenticated_with_an_empty_message()
    test_a_call_with_a_clients_token_is_made_as_that_client_and_answered_in_an_envelope()
    test_a_refused_submit_answers_its_code_message_and_details()
    test_a_status_with_no_refusal_has_no_details_and_its_message_is_percent_encoded()
    test_a_body_that_is_no_single_envelope_is_internal()
    test_the_serve_loops_clock_is_the_one_the_binding_was_given()
    test_a_request_of_another_content_type_is_401_with_no_token_and_415_with_one()
    test_a_streaming_call_is_unimplemented()
    print("test_grpc: PASS")
