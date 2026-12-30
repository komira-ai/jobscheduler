# =============================================================================
# test_answer.mojo: the error table (js_gateway.answer).
#
# The port of the `answer.rs` cases of crates/js-api-gateway/tests/gateway.rs
# (the table of the crate documentation, its refusal rows and the rule that an
# answer never holds the status message) and of the `Answer` cases of
# src/tests.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from connect import (
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNIMPLEMENTED,
)

from js_job_service.status import CallStatus
from js_proto.job import RefusalCode

from js_gateway import Answer, answer_of
from js_gateway.testing import text_of


def _of(code: UInt8, message: String) -> Answer:
    return Answer.of_status(CallStatus(code, message.copy()))


def test_a_refusal_is_answered_by_its_code() raises:
    var conflict = Answer.of_refusal(RefusalCode(RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT))
    assert_equal(conflict.status, 409)
    assert_equal(conflict.code, "job-id-conflict")
    assert_false(Bool(conflict.field))
    var capable = Answer.of_refusal(RefusalCode(RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST))
    assert_equal(capable.status, 422)
    assert_equal(capable.code, "no-capable-host")
    var zero = Answer.of_refusal(RefusalCode(RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE))
    assert_equal(zero.status, 400)
    assert_equal(zero.code, "wall-time-not-positive")
    assert_equal(zero.field.value(), "spec.wallLimitSeconds")
    var high = Answer.of_refusal(RefusalCode(RefusalCode.REFUSAL_CODE_WALL_TIME_ABOVE_CEILING))
    assert_equal(high.status, 400)
    assert_equal(high.code, "wall-time-above-ceiling")
    assert_equal(high.field.value(), "spec.wallLimitSeconds")


def test_an_unspecified_or_unknown_refusal_is_internal() raises:
    assert_equal(Answer.of_refusal(RefusalCode(RefusalCode.REFUSAL_CODE_UNSPECIFIED)), Answer.internal())
    assert_equal(Answer.of_refusal(RefusalCode(99)), Answer.internal())


def test_a_status_with_a_refusal_is_answered_by_the_refusal() raises:
    var status = CallStatus.refused(
        RefusalCode(RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST), String("no host serves linux/x86_64")
    )
    var answer = Answer.of_status(status)
    assert_equal(answer.status, 422)
    assert_equal(answer.code, "no-capable-host")
    # The refusal's detail is never in the body.
    assert_equal(text_of(answer_of(status)), '{"error":"no-capable-host"}')


def test_a_status_is_answered_by_its_code_and_message() raises:
    assert_equal(_of(GRPC_STATUS_NOT_FOUND, "unknown-job"), Answer(404, "unknown-job"))
    assert_equal(_of(GRPC_STATUS_NOT_FOUND, "expired"), Answer(410, "expired"))
    assert_equal(_of(GRPC_STATUS_FAILED_PRECONDITION, "not-finished"), Answer(409, "not-finished"))
    assert_equal(_of(GRPC_STATUS_FAILED_PRECONDITION, "no-log-sink"), Answer(409, "no-log-sink"))
    assert_equal(_of(GRPC_STATUS_FAILED_PRECONDITION, "no-live-logs"), Answer(409, "no-live-logs"))
    assert_equal(_of(GRPC_STATUS_INTERNAL, "state-write-failed"), Answer(500, "state-write-failed"))
    assert_equal(_of(GRPC_STATUS_PERMISSION_DENIED, "operator-only"), Answer(403, "operator-only"))
    assert_equal(_of(GRPC_STATUS_PERMISSION_DENIED, "read-only"), Answer(403, "read-only"))
    assert_equal(_of(GRPC_STATUS_UNIMPLEMENTED, "whatever"), Answer(501, "unimplemented"))
    assert_equal(_of(GRPC_STATUS_RESOURCE_EXHAUSTED, "too-many-follows"), Answer(429, "too-many-follows"))
    assert_equal(
        _of(GRPC_STATUS_UNAVAILABLE, "log-store-unavailable"), Answer(503, "log-store-unavailable")
    )
    assert_equal(_of(GRPC_STATUS_UNAVAILABLE, "store-unavailable"), Answer(503, "store-unavailable"))
    assert_equal(_of(GRPC_STATUS_UNAVAILABLE, "state-write-failed"), Answer(503, "state-write-failed"))


def test_a_status_the_table_does_not_name_is_internal() raises:
    assert_equal(_of(GRPC_STATUS_NOT_FOUND, "something else"), Answer.internal())
    assert_equal(_of(GRPC_STATUS_FAILED_PRECONDITION, "expired"), Answer.internal())
    assert_equal(_of(GRPC_STATUS_INTERNAL, "unknown-job"), Answer.internal())
    assert_equal(_of(GRPC_STATUS_PERMISSION_DENIED, "x"), Answer.internal())
    assert_equal(_of(GRPC_STATUS_RESOURCE_EXHAUSTED, "x"), Answer.internal())
    assert_equal(_of(GRPC_STATUS_UNAVAILABLE, "x"), Answer.internal())
    assert_equal(_of(GRPC_STATUS_OUT_OF_RANGE, "x"), Answer.internal())
    assert_equal(_of(0, "unknown-job"), Answer.internal())


def test_an_invalid_argument_names_its_field_and_never_its_message() raises:
    var named = _of(GRPC_STATUS_INVALID_ARGUMENT, "field: spec.image")
    assert_equal(named.status, 400)
    assert_equal(named.code, "invalid-argument")
    assert_equal(named.field.value(), "spec.image")
    assert_equal(named.reason.value(), "the service refused an argument of the request")
    var plain = _of(GRPC_STATUS_INVALID_ARGUMENT, "secret detail")
    assert_false(Bool(plain.field))
    assert_equal(
        text_of(answer_of(CallStatus(GRPC_STATUS_INVALID_ARGUMENT, String("secret detail")))),
        '{"error":"invalid-argument","reason":"the service refused an argument of the request"}',
    )


def test_an_out_of_range_names_the_offset_or_the_attempt() raises:
    var offset = _of(GRPC_STATUS_OUT_OF_RANGE, "field: fromOffset")
    assert_equal(offset.status, 400)
    assert_equal(offset.code, "out-of-range")
    assert_equal(offset.field.value(), "fromOffset")
    assert_equal(offset.reason.value(), "the offset is past the end of the stream")
    var attempt = _of(GRPC_STATUS_OUT_OF_RANGE, "field: attempt")
    assert_equal(attempt.field.value(), "attempt")
    assert_equal(attempt.reason.value(), "the job has no such attempt yet")


def test_the_body_holds_the_error_then_the_field_then_the_reason() raises:
    assert_equal(Answer(404, "unknown-job").body(), '{"error":"unknown-job"}')
    assert_equal(
        Answer.invalid_at("pageSize", "the field is set twice").body(),
        '{"error":"invalid-argument","field":"pageSize","reason":"the field is set twice"}',
    )
    assert_equal(
        Answer.invalid_with("the body is not valid JSON").body(),
        '{"error":"invalid-argument","reason":"the body is not valid JSON"}',
    )


def test_a_response_has_its_status_headers_and_allow() raises:
    var response = Answer(404, "unknown-job").response()
    assert_equal(Int(response.status), 404)
    assert_equal(response.headers[String("content-type")], "application/json")
    assert_equal(response.headers[String("content-length")], String(len(response.body)))
    var allow = List[String]()
    allow.append("POST")
    allow.append("GET")
    var blocked = Answer.method_not_allowed(allow^).response()
    assert_equal(Int(blocked.status), 405)
    assert_equal(blocked.headers[String("allow")], "POST, GET")
    assert_equal(text_of(blocked), '{"error":"method-not-allowed"}')
    assert_equal(Int(Answer.too_large().response().status), 413)
    assert_equal(Answer.too_large().code, "request-too-large")
    assert_equal(Answer.not_found().code, "not-found")


def test_answers_compare_by_every_part() raises:
    assert_equal(Answer(404, "a"), Answer(404, "a"))
    assert_true(Answer(404, "a") != Answer(404, "b"))
    assert_true(Answer(404, "a") != Answer(410, "a"))
    assert_true(Answer.invalid_at("f", "r") != Answer.invalid_at("g", "r"))
    assert_true(Answer.invalid_at("f", "r") != Answer.invalid_at("f", "s"))
    assert_true(Answer.invalid_at("f", "r") != Answer.invalid_with("r"))
    assert_true(Answer.invalid_with("r") != Answer.invalid_at("f", "r"))
    var one = List[String]()
    one.append("GET")
    var two = List[String]()
    two.append("POST")
    assert_true(Answer.method_not_allowed(one.copy()) != Answer.method_not_allowed(two^))
    assert_true(Answer.method_not_allowed(one.copy()) != Answer.not_found())
    assert_equal(String(Answer(404, "a")), '404 {"error":"a"}')


def test_answers_that_allow_different_numbers_of_methods_differ() raises:
    var one = List[String]()
    one.append("GET")
    var two = List[String]()
    two.append("GET")
    two.append("POST")
    assert_true(Answer.method_not_allowed(one.copy()) != Answer.method_not_allowed(two.copy()))
    assert_true(Answer.method_not_allowed(two.copy()) == Answer.method_not_allowed(two.copy()))


def main() raises:
    test_a_refusal_is_answered_by_its_code()
    print("test_a_refusal_is_answered_by_its_code: PASS")
    test_an_unspecified_or_unknown_refusal_is_internal()
    print("test_an_unspecified_or_unknown_refusal_is_internal: PASS")
    test_a_status_with_a_refusal_is_answered_by_the_refusal()
    print("test_a_status_with_a_refusal_is_answered_by_the_refusal: PASS")
    test_a_status_is_answered_by_its_code_and_message()
    print("test_a_status_is_answered_by_its_code_and_message: PASS")
    test_a_status_the_table_does_not_name_is_internal()
    print("test_a_status_the_table_does_not_name_is_internal: PASS")
    test_an_invalid_argument_names_its_field_and_never_its_message()
    print("test_an_invalid_argument_names_its_field_and_never_its_message: PASS")
    test_an_out_of_range_names_the_offset_or_the_attempt()
    print("test_an_out_of_range_names_the_offset_or_the_attempt: PASS")
    test_the_body_holds_the_error_then_the_field_then_the_reason()
    print("test_the_body_holds_the_error_then_the_field_then_the_reason: PASS")
    test_a_response_has_its_status_headers_and_allow()
    print("test_a_response_has_its_status_headers_and_allow: PASS")
    test_answers_compare_by_every_part()
    print("test_answers_compare_by_every_part: PASS")
    test_answers_that_allow_different_numbers_of_methods_differ()
    print("test_answers_that_allow_different_numbers_of_methods_differ: PASS")
