# =============================================================================
# test_dispatch.mojo: the calls of the job service by name: every call of the
# command table is served, a name outside the table is refused, a request's
# JSON becomes the request's wire bytes, and an answer's bytes become its text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_raises, assert_true

from js_cli import answer, request_bytes, serves
from js_job_surface import calls, commands
from js_proto.service import GetJobRequest, GetLogsRequest, LogStream
from proto_codec import encode_proto


def test_every_call_and_every_command_of_the_table_is_served() raises:
    var table = calls()
    assert_equal(len(table), 14)
    for i in range(len(table)):
        assert_true(serves(table[i].rpc), table[i].rpc)
    var all = commands()
    assert_equal(len(all), 14)
    for i in range(len(all)):
        assert_true(serves(all[i].rpc), all[i].rpc)


def test_every_call_builds_a_request_from_an_empty_object_and_prints_an_empty_answer() raises:
    var table = calls()
    var none = List[UInt8]()
    for i in range(len(table)):
        var rpc = table[i].rpc
        _ = request_bytes(rpc, "{}")
        _ = answer(rpc, none, False)
        assert_equal(answer(rpc, none, True), "{}\n", rpc)


def test_a_name_outside_the_table_is_not_served_and_is_refused_everywhere() raises:
    assert_false(serves("Nope"))
    assert_false(serves(""))
    assert_false(serves("job"))
    with assert_raises(contains="Nope is not a call of the job service"):
        _ = request_bytes("Nope", "{}")
    with assert_raises(contains="Nope is not a call of the job service"):
        _ = answer("Nope", List[UInt8](), False)


def test_the_json_of_a_get_job_request_is_the_bytes_of_the_message() raises:
    var got = request_bytes("GetJob", '{"jobId":"j-1"}')
    var want = encode_proto(GetJobRequest(String("j-1")))
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])
    assert_equal(len(got), 5)
    assert_equal(got[0], 0x0A)
    assert_equal(got[1], 3)


def test_a_request_names_its_fields_in_snake_case_too_and_a_page_request_keeps_its_options() raises:
    var got = request_bytes("GetLogs", '{"job_id":"job-1","stream":"LOG_STREAM_STDERR","maxBytes":4096}')
    var want = encode_proto(
        GetLogsRequest(
            String("job-1"),
            LogStream(LogStream.LOG_STREAM_STDERR),
            Optional[UInt64](),
            Optional[UInt32](4096),
            Optional[Bool](),
            Optional[UInt32](),
        )
    )
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def test_a_field_the_request_does_not_have_is_refused_by_name() raises:
    with assert_raises(contains="bogus"):
        _ = request_bytes("GetJob", '{"jobId":"j-1","bogus":1}')


def test_an_enum_name_the_request_does_not_know_is_refused() raises:
    with assert_raises(contains="LOG_STREAM_NOPE"):
        _ = request_bytes("GetLogs", '{"jobId":"j","stream":"LOG_STREAM_NOPE"}')


def test_text_that_is_not_json_is_refused() raises:
    with assert_raises(contains="JsonError"):
        _ = request_bytes("GetJob", "not json")


def test_bytes_that_are_not_the_response_are_refused_naming_the_response() raises:
    var bad = List[UInt8]()
    bad.append(0x0A)
    bad.append(0x09)
    with assert_raises(contains="jobscheduler.v1.GetJobResponse: "):
        _ = answer("GetJob", bad, False)


def main() raises:
    test_every_call_and_every_command_of_the_table_is_served()
    test_every_call_builds_a_request_from_an_empty_object_and_prints_an_empty_answer()
    test_a_name_outside_the_table_is_not_served_and_is_refused_everywhere()
    test_the_json_of_a_get_job_request_is_the_bytes_of_the_message()
    test_a_request_names_its_fields_in_snake_case_too_and_a_page_request_keeps_its_options()
    test_a_field_the_request_does_not_have_is_refused_by_name()
    test_an_enum_name_the_request_does_not_know_is_refused()
    test_text_that_is_not_json_is_refused()
    test_bytes_that_are_not_the_response_are_refused_naming_the_response()
    print("test_dispatch: PASS")
