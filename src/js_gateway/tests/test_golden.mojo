# =============================================================================
# test_golden.mojo: the error table against the golden files of the Rust
# crate (crates/js-api-gateway/tests/golden).
#
# The port of `refusal_to_status_table_matches_golden` and
# `status_table_matches_golden` of crates/js-api-gateway/tests/gateway.rs: every
# gRPC code (0 to 16) with each of the fifteen messages, and every refusal
# code, is answered with the status, code and field of its golden line. The
# golden files are the Rust crate's, staged under `golden/` in the directory the
# test runs in; the test fails when they are not staged.
#
# Differences from the Rust test: the refusal of a status is the refusal the
# `CallStatus` holds, not details bytes, so the golden's rows for a status that
# carries a refusal are read through `CallStatus.refused`.
# =============================================================================

from std.os.path import exists
from std.testing import assert_equal, assert_true

from js_job_service.status import CallStatus
from js_proto.job import RefusalCode

from js_gateway import Answer

comptime CODES = "Ok Cancelled Unknown InvalidArgument DeadlineExceeded NotFound AlreadyExists PermissionDenied ResourceExhausted FailedPrecondition Aborted OutOfRange Unimplemented Internal Unavailable DataLoss Unauthenticated"

comptime MESSAGES = "unknown-job|expired|not-finished|state-write-failed|field: spec.image|operator-only|read-only|something else|no-log-sink|no-live-logs|too-many-follows|log-store-unavailable|field: fromOffset|field: attempt|store-unavailable"

comptime REFUSALS = "REFUSAL_CODE_UNSPECIFIED REFUSAL_CODE_JOB_ID_CONFLICT REFUSAL_CODE_NO_CAPABLE_HOST REFUSAL_CODE_WALL_TIME_NOT_POSITIVE REFUSAL_CODE_WALL_TIME_ABOVE_CEILING"


def _words(text: String, delimiter: String) -> List[String]:
    var out = List[String]()
    for part in text.split(delimiter):
        out.append(String(part))
    return out^


def _golden(name: String) raises -> List[String]:
    """The lines of the golden file `name` that are not comments."""
    var path = "golden/" + name
    if not exists(path):
        raise Error("the golden files are not staged: " + path + " is missing")
    var text = String()
    with open(path, "r") as f:
        text = f.read()
    var lines = List[String]()
    for line in text.split("\n"):
        if line.byte_length() > 0 and not String(line).startswith("#"):
            lines.append(String(line))
    return lines^


def _line(answer: Answer) -> String:
    var out = String(answer.status) + " " + answer.code
    if answer.field:
        out += " " + answer.field.value()
    return out^


def test_every_status_and_message_is_answered_as_the_golden_says() raises:
    var golden = _golden("statuses.txt")
    var codes = _words(CODES, " ")
    var messages = _words(MESSAGES, "|")
    assert_equal(len(codes), 17)
    assert_equal(len(messages), 15)
    assert_equal(len(golden), 17 * 15)
    var at = 0
    for c in range(len(codes)):
        for m in range(len(messages)):
            var answer = Answer.of_status(CallStatus(UInt8(c), messages[m].copy()))
            var line = codes[c] + ' "' + messages[m] + '" = ' + _line(answer)
            assert_equal(line, golden[at])
            at += 1


def test_every_refusal_is_answered_as_the_golden_says() raises:
    var golden = _golden("refusals.txt")
    var names = _words(REFUSALS, " ")
    assert_equal(len(golden), len(names))
    for i in range(len(names)):
        var code = RefusalCode(i)
        var direct = Answer.of_refusal(code)
        var through_status = Answer.of_status(CallStatus.refused(code, String("detail")))
        assert_equal(direct, through_status)
        assert_equal(names[i] + " = " + _line(direct), golden[i])


def main() raises:
    test_every_status_and_message_is_answered_as_the_golden_says()
    print("test_every_status_and_message_is_answered_as_the_golden_says: PASS")
    test_every_refusal_is_answered_as_the_golden_says()
    print("test_every_refusal_is_answered_as_the_golden_says: PASS")
