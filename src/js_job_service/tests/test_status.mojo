# =============================================================================
# test_status.mojo: a call the job service refused (js_job_service.status).
#
# The cases of crates/js-proto/src/refusal.rs (`refusal_status`: the gRPC code
# each refusal picks, and the refusal in the status's details) and of the
# statuses the job service answers (the texts of roles.rs, mod.rs and read.rs,
# word for word). The details are the bytes of an encoded `google.rpc.Status`
# whose one detail is a `google.protobuf.Any` holding the `Refusal`; the cases
# write the expected bytes by hand, field by field.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from connect import (
    GRPC_STATUS_ALREADY_EXISTS,
    GRPC_STATUS_FAILED_PRECONDITION,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_NOT_FOUND,
    GRPC_STATUS_OUT_OF_RANGE,
    GRPC_STATUS_PERMISSION_DENIED,
    GRPC_STATUS_RESOURCE_EXHAUSTED,
    GRPC_STATUS_UNAUTHENTICATED,
    GRPC_STATUS_UNAVAILABLE,
    GRPC_STATUS_UNIMPLEMENTED,
    GRPC_STATUS_UNKNOWN,
)

from js_proto.job import RefusalCode

from js_job_service.status import (
    CallStatus,
    REFUSAL_TYPE_URL,
    UNIMPLEMENTED,
    UNKNOWN_JOB,
    refusal_grpc_code,
)


def _code(value: Int) -> RefusalCode:
    return RefusalCode(value)


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def test_each_refusal_picks_its_grpc_code() raises:
    """The refusals map to the gRPC codes of refusal.rs: the id conflict
    ALREADY_EXISTS, no capable host FAILED_PRECONDITION, the two wall limits
    INVALID_ARGUMENT, and the value that is no refusal (or one this build does
    not know) UNKNOWN."""
    assert_equal(
        refusal_grpc_code(_code(RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT)),
        GRPC_STATUS_ALREADY_EXISTS,
    )
    assert_equal(
        refusal_grpc_code(_code(RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST)),
        GRPC_STATUS_FAILED_PRECONDITION,
    )
    assert_equal(
        refusal_grpc_code(_code(RefusalCode.REFUSAL_CODE_WALL_TIME_NOT_POSITIVE)),
        GRPC_STATUS_INVALID_ARGUMENT,
    )
    assert_equal(
        refusal_grpc_code(_code(RefusalCode.REFUSAL_CODE_WALL_TIME_ABOVE_CEILING)),
        GRPC_STATUS_INVALID_ARGUMENT,
    )
    assert_equal(
        refusal_grpc_code(_code(RefusalCode.REFUSAL_CODE_UNSPECIFIED)),
        GRPC_STATUS_UNKNOWN,
    )
    assert_equal(refusal_grpc_code(_code(99)), GRPC_STATUS_UNKNOWN)


def test_a_refused_submit_carries_its_refusal_and_its_detail_as_the_message() raises:
    """`refused` is the refusal's code, the detail as the message, and the
    refusal itself; it is not hidden."""
    var status = CallStatus.refused(
        _code(RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST), String("nothing")
    )
    assert_equal(status.code, GRPC_STATUS_FAILED_PRECONDITION)
    assert_equal(status.message, "nothing")
    assert_true(Bool(status.refusal))
    assert_equal(status.refusal.value().detail, "nothing")
    assert_equal(
        status.refusal.value().code.value, RefusalCode.REFUSAL_CODE_NO_CAPABLE_HOST
    )
    assert_false(status.hidden)


def test_a_status_with_no_refusal_has_no_details() raises:
    """The details of a status that is no refusal are empty."""
    assert_equal(len(CallStatus.not_found(String("x")).details()), 0)
    assert_equal(len(CallStatus.unauthenticated().details()), 0)


def test_the_details_are_the_status_that_holds_the_refusal_in_an_any() raises:
    """The details of a refused submit are an encoded `google.rpc.Status`: the
    gRPC code (field 1), the message (2) and one detail (3), an `Any` of the
    type URL (1) and the encoded `Refusal` (2): its code (1) and its detail
    (2). The bytes are those of prost, a field at its default not written."""
    var status = CallStatus.refused(
        _code(RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT), String("x")
    )
    var url = _bytes(String(REFUSAL_TYPE_URL))
    var refusal = List[UInt8]()
    refusal.append(0x08)
    refusal.append(0x01)
    refusal.append(0x12)
    refusal.append(0x01)
    refusal.append(UInt8(ord("x")))
    var any = List[UInt8]()
    any.append(0x0A)
    any.append(UInt8(len(url)))
    any.extend(url.copy())
    any.append(0x12)
    any.append(UInt8(len(refusal)))
    any.extend(refusal.copy())
    var want = List[UInt8]()
    want.append(0x08)
    want.append(UInt8(GRPC_STATUS_ALREADY_EXISTS))
    want.append(0x12)
    want.append(0x01)
    want.append(UInt8(ord("x")))
    want.append(0x1A)
    want.append(UInt8(len(any)))
    want.extend(any.copy())
    assert_equal(status.details(), want)


def test_the_details_of_a_refusal_with_no_detail_leave_the_message_out() raises:
    """A refusal with an empty detail writes no message field and no detail
    field inside the `Any`'s refusal, as prost writes a default."""
    var status = CallStatus.refused(
        _code(RefusalCode.REFUSAL_CODE_JOB_ID_CONFLICT), String("")
    )
    var details = status.details()
    assert_equal(details[0], UInt8(0x08))
    assert_equal(details[1], UInt8(GRPC_STATUS_ALREADY_EXISTS))
    assert_equal(details[2], UInt8(0x1A))


def test_the_refusal_type_url_is_the_job_services() raises:
    """The `Any` names the `Refusal` of the job service's package."""
    assert_equal(
        REFUSAL_TYPE_URL, "type.googleapis.com/jobscheduler.v1.Refusal"
    )


def test_the_statuses_the_service_answers_have_the_rust_texts() raises:
    """Each constructor's code and message, word for word: `unknown-job`,
    `unimplemented`, an empty message for UNAUTHENTICATED, and the rest as
    given."""
    var unknown = CallStatus.unknown_job()
    assert_equal(unknown.code, GRPC_STATUS_NOT_FOUND)
    assert_equal(unknown.message, UNKNOWN_JOB)
    assert_equal(unknown.message, "unknown-job")
    assert_false(unknown.hidden)
    var unimplemented = CallStatus.unimplemented()
    assert_equal(unimplemented.code, GRPC_STATUS_UNIMPLEMENTED)
    assert_equal(unimplemented.message, UNIMPLEMENTED)
    assert_equal(unimplemented.message, "unimplemented")
    var unauthenticated = CallStatus.unauthenticated()
    assert_equal(unauthenticated.code, GRPC_STATUS_UNAUTHENTICATED)
    assert_equal(unauthenticated.message, "")
    assert_equal(
        CallStatus.invalid_argument(String("field: jobId")).code,
        GRPC_STATUS_INVALID_ARGUMENT,
    )
    assert_equal(CallStatus.not_found(String("expired")).code, GRPC_STATUS_NOT_FOUND)
    assert_equal(
        CallStatus.failed_precondition(String("not-finished")).code,
        GRPC_STATUS_FAILED_PRECONDITION,
    )
    assert_equal(
        CallStatus.permission_denied(String("read-only")).code,
        GRPC_STATUS_PERMISSION_DENIED,
    )
    assert_equal(
        CallStatus.unavailable(String("store-unavailable")).code,
        GRPC_STATUS_UNAVAILABLE,
    )
    assert_equal(CallStatus.internal(String("internal")).code, GRPC_STATUS_INTERNAL)
    assert_equal(
        CallStatus.out_of_range(String("field: attempt")).code,
        GRPC_STATUS_OUT_OF_RANGE,
    )
    assert_equal(
        CallStatus.resource_exhausted(String("too-many-follows")).code,
        GRPC_STATUS_RESOURCE_EXHAUSTED,
    )


def test_a_hidden_job_is_unknown_on_the_wire_and_marked_for_the_log() raises:
    """The answer for a job of another client is NOT_FOUND `unknown-job`, the
    same as for a job with no row, and only the mark tells them apart."""
    var hidden = CallStatus.hidden_job()
    var unknown = CallStatus.unknown_job()
    assert_equal(hidden.code, unknown.code)
    assert_equal(hidden.message, unknown.message)
    assert_true(hidden.hidden)
    assert_false(unknown.hidden)


def test_a_status_writes_its_code_and_message() raises:
    """A status writes `[code] message`."""
    assert_equal(String(CallStatus.not_found(String("expired"))), "[5] expired")


def main() raises:
    test_each_refusal_picks_its_grpc_code()
    test_a_refused_submit_carries_its_refusal_and_its_detail_as_the_message()
    test_a_status_with_no_refusal_has_no_details()
    test_the_details_are_the_status_that_holds_the_refusal_in_an_any()
    test_the_details_of_a_refusal_with_no_detail_leave_the_message_out()
    test_the_refusal_type_url_is_the_job_services()
    test_the_statuses_the_service_answers_have_the_rust_texts()
    test_a_hidden_job_is_unknown_on_the_wire_and_marked_for_the_log()
    test_a_status_writes_its_code_and_message()
    print("test_status: PASS")
