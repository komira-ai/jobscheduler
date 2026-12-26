# =============================================================================
# test_answers.mojo: an answer of the job service as text lines and as proto3
# JSON, as `js` prints it (crates/js-cli/tests/cli/jobs.rs, queue_status.rs
# and the unit test of jobs/text.rs).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_cli import answer, answer_json, answer_text
from js_proto.service import (
    CancelJobResponse,
    GetJobResponse,
    GetLogsResponse,
    GetResultResponse,
    ListHostsResponse,
)
from proto_codec import decode_json, encode_proto


def _wire(rpc: String, json: String) raises -> List[UInt8]:
    """The wire bytes of the response of `rpc` that `json` names."""
    if rpc == "GetJob":
        return encode_proto(decode_json[GetJobResponse](json))
    if rpc == "GetLogs":
        return encode_proto(decode_json[GetLogsResponse](json))
    if rpc == "GetResult":
        return encode_proto(decode_json[GetResultResponse](json))
    if rpc == "ListHosts":
        return encode_proto(decode_json[ListHostsResponse](json))
    return encode_proto(decode_json[CancelJobResponse](json))


def _utf8(codes: List[Int]) -> String:
    """The string of the UTF-8 bytes `codes`."""
    var bytes = List[UInt8]()
    for i in range(len(codes)):
        bytes.append(UInt8(codes[i]))
    return String(unsafe_from_utf8=Span(bytes))


def _text(rpc: String, json: String) raises -> String:
    return answer(rpc, _wire(rpc, json), False)


def _json(rpc: String, json: String) raises -> String:
    return answer(rpc, _wire(rpc, json), True)


comptime _JOB = '{"job":{"id":"j-1","spec":{"image":"img","args":["a","b"],"labels":{"team":"core","app":"x\\u0007y"}},"state":"JOB_STATE_FAILED_TO_START","hostId":"h-1","times":{"queuedAtMs":"5","startedAtMs":"7"}}}'


def test_a_job_prints_one_line_per_field_set_in_definition_order() raises:
    assert_equal(
        _text("GetJob", _JOB),
        "job.id: j-1\njob.spec.image: img\njob.spec.args[0]: a\njob.spec.args[1]: b\njob.spec.labels.app: xy\njob.spec.labels.team: core\njob.state: failed-to-start\njob.host_id: h-1\njob.times.queued_at_ms: 5\njob.times.started_at_ms: 7\n",
    )


def test_a_job_prints_as_proto3_json_on_one_line_with_map_keys_in_order() raises:
    assert_equal(
        _json("GetJob", _JOB),
        '{"job":{"id":"j-1","spec":{"image":"img","args":["a","b"],"labels":{"app":"x\\u0007y","team":"core"}},"state":"JOB_STATE_FAILED_TO_START","hostId":"h-1","times":{"queuedAtMs":"5","startedAtMs":"7"}}}\n',
    )


def test_a_log_tail_prints_both_tails_under_their_labels_without_control_characters() raises:
    # stdout "line one\nline two\n", stderr "oo\x1bps".
    var json = '{"state":"JOB_STATE_RUNNING","stdoutTail":"bGluZSBvbmUKbGluZSB0d28K","stderrTail":"b28bcHM=","truncated":true}'
    assert_equal(
        _text("GetLogs", json),
        "state: running\nstdout_tail:\nline one\nline two\nstderr_tail:\noops\ntruncated: true\n",
    )


def test_an_empty_log_tail_keeps_its_label_and_bytes_that_are_not_utf8_print_as_the_replacement_character() raises:
    # stdout empty, stderr "o\xffk".
    var json = '{"state":"JOB_STATE_RUNNING","stderrTail":"b/9r"}'
    assert_equal(
        _text("GetLogs", json),
        "state: running\nstdout_tail:\n\nstderr_tail:\no" + _utf8([0xEF, 0xBF, 0xBD]) + "k\n",
    )
    assert_equal(
        _json("GetLogs", json),
        '{"state":"JOB_STATE_RUNNING","stderrTail":"b/9r"}\n',
    )


def test_only_one_line_feed_ends_a_tail_and_tabs_and_inner_line_feeds_stay() raises:
    # stderr "a\t\n\n": the last line feed goes, the one before stays.
    var json = '{"stderrTail":"YQkKCg=="}'
    assert_equal(
        _text("GetLogs", json),
        "stdout_tail:\n\nstderr_tail:\na\t\n\n",
    )


def test_a_stream_page_prints_its_data_as_a_block_and_the_rest_when_set() raises:
    # data "tail".
    var json = '{"data":"dGFpbA==","offset":"4","nextOffset":"8","gaps":[{"offset":"0","length":"4"}],"eof":true,"firstByteAtMs":"0"}'
    assert_equal(
        _text("GetLogs", json),
        "stdout_tail:\n\nstderr_tail:\n\ndata:\ntail\noffset: 4\nnext_offset: 8\ngaps[0].length: 4\neof: true\nfirst_byte_at_ms: 0\n",
    )


def test_a_page_without_a_stream_prints_as_before_streams() raises:
    assert_equal(
        _text("GetLogs", '{"state":"JOB_STATE_RUNNING"}'),
        "state: running\nstdout_tail:\n\nstderr_tail:\n\n",
    )


def test_a_present_result_prints_its_tails_and_an_absent_one_prints_nothing() raises:
    assert_equal(
        _text("GetResult", '{"result":{}}'),
        "result.stdout_tail:\n\nresult.stderr_tail:\n\n",
    )
    assert_equal(_text("GetResult", "{}"), "")
    assert_equal(
        _text("GetResult", '{"result":{"state":"JOB_STATE_FAILED","exitCode":0,"stdoutTail":"b2s="}}'),
        "result.state: failed\nresult.exit_code: 0\nresult.stdout_tail:\nok\nresult.stderr_tail:\n\n",
    )


def test_an_empty_answer_prints_nothing_as_text_and_braces_as_json() raises:
    assert_equal(_text("CancelJob", "{}"), "")
    assert_equal(_json("CancelJob", "{}"), "{}\n")


def test_an_unknown_enum_number_prints_as_the_number_and_a_known_one_by_its_short_name() raises:
    # A job whose state is 99, then 4.
    var unknown = List[UInt8]()
    unknown.append(0x0A)
    unknown.append(0x02)
    unknown.append(0x18)
    unknown.append(99)
    assert_equal(answer("GetJob", unknown, False), "job.state: 99\n")
    assert_equal(answer("GetJob", unknown, True), '{"job":{"state":99}}\n')
    assert_equal(_text("GetJob", '{"job":{"state":"JOB_STATE_RUNNING"}}'), "job.state: running\n")
    assert_equal(_text("GetJob", '{"job":{"state":4}}'), "job.state: running\n")


def test_a_queue_status_attempts_and_events_print_in_descriptor_order() raises:
    var json = '{"job":{"id":"j-1","state":"JOB_STATE_QUEUED","queueStatus":{"code":"QUEUE_STATUS_CODE_WAITING_FOR_WHOLE_HOST","detail":"host a is being emptied for the job","sinceMs":"9"},"attempts":2,"events":[{"atMs":"3","kind":"JOB_EVENT_KIND_PLACED","detail":"placed on host a","hostId":"a"},{"atMs":"9","kind":"JOB_EVENT_KIND_REQUEUED","detail":"queued again"}],"droppedEvents":1}}'
    assert_equal(
        _text("GetJob", json),
        "job.id: j-1\njob.state: queued\njob.queue_status.code: waiting-for-whole-host\njob.queue_status.detail: host a is being emptied for the job\njob.queue_status.since_ms: 9\njob.attempts: 2\njob.events[0].at_ms: 3\njob.events[0].kind: placed\njob.events[0].detail: placed on host a\njob.events[0].host_id: a\njob.events[1].at_ms: 9\njob.events[1].kind: requeued\njob.events[1].detail: queued again\njob.dropped_events: 1\n",
    )
    assert_equal(
        _json("GetJob", json),
        '{"job":{"id":"j-1","state":"JOB_STATE_QUEUED","queueStatus":{"code":"QUEUE_STATUS_CODE_WAITING_FOR_WHOLE_HOST","detail":"host a is being emptied for the job","sinceMs":"9"},"attempts":2,"events":[{"atMs":"3","kind":"JOB_EVENT_KIND_PLACED","detail":"placed on host a","hostId":"a"},{"atMs":"9","kind":"JOB_EVENT_KIND_REQUEUED","detail":"queued again"}],"droppedEvents":1}}\n',
    )


def test_a_oneof_member_prints_in_the_place_the_definition_names_it() raises:
    # `Mount.host_path` is declared before `target`, though encode writes a oneof last.
    var json = '{"job":{"spec":{"layers":[{"image":"i@sha256:00"},{"hostPath":"/l"}],"mounts":[{"target":"/t","mode":"MOUNT_MODE_READ_WRITE","hostPath":"/h","noExec":true},{"provider":{"provider":"p","ref":"r"},"target":"/u"}]}}}'
    assert_equal(
        _text("GetJob", json),
        "job.spec.layers[0].image: i@sha256:00\njob.spec.layers[1].host_path: /l\njob.spec.mounts[0].host_path: /h\njob.spec.mounts[0].target: /t\njob.spec.mounts[0].mode: read-write\njob.spec.mounts[0].no_exec: true\njob.spec.mounts[1].provider.provider: p\njob.spec.mounts[1].provider.ref: r\njob.spec.mounts[1].target: /u\n",
    )


def test_the_entries_of_a_map_print_in_byte_order_and_by_the_key_without_control_characters() raises:
    # Keys "b", "a", "B" and "k\u0001": by bytes B, a, b, k.
    var json = '{"hosts":[{"id":"h","capabilities":{"b":"1","a":"2","B":"3","k\\u0001":"4"},"labels":{"z":"","y":"v"}}]}'
    assert_equal(
        _text("ListHosts", json),
        "hosts[0].id: h\nhosts[0].capabilities.B: 3\nhosts[0].capabilities.a: 2\nhosts[0].capabilities.b: 1\nhosts[0].capabilities.k: 4\nhosts[0].labels.y: v\nhosts[0].labels.z: \n",
    )
    assert_equal(
        _json("ListHosts", json),
        '{"hosts":[{"id":"h","capabilities":{"B":"3","a":"2","b":"1","k\\u0001":"4"},"labels":{"y":"v","z":""}}]}\n',
    )


def test_a_string_loses_its_control_characters_and_keeps_other_characters() raises:
    var json = '{"job":{"id":"a\\nb\\tc\\u0085d\\u007fe\\u00a0f\\u00e9"}}'
    assert_equal(_text("GetJob", json), "job.id: abcde" + _utf8([0xC2, 0xA0]) + "f" + _utf8([0xC3, 0xA9]) + "\n")


def test_a_set_optional_scalar_at_its_default_prints_and_an_implicit_one_does_not() raises:
    assert_equal(
        _text("GetLogs", '{"gaps":[{"offset":"0","length":"0"}],"firstByteAtMs":"0"}'),
        "stdout_tail:\n\nstderr_tail:\n\nfirst_byte_at_ms: 0\n",
    )


def test_answer_text_and_answer_json_read_a_message_directly() raises:
    var message = decode_json[GetJobResponse]('{"job":{"id":"j-9"}}')
    assert_equal(answer_text(message), "job.id: j-9\n")
    assert_equal(answer_json(message), '{"job":{"id":"j-9"}}\n')


def main() raises:
    test_a_job_prints_one_line_per_field_set_in_definition_order()
    test_a_job_prints_as_proto3_json_on_one_line_with_map_keys_in_order()
    test_a_log_tail_prints_both_tails_under_their_labels_without_control_characters()
    test_an_empty_log_tail_keeps_its_label_and_bytes_that_are_not_utf8_print_as_the_replacement_character()
    test_only_one_line_feed_ends_a_tail_and_tabs_and_inner_line_feeds_stay()
    test_a_stream_page_prints_its_data_as_a_block_and_the_rest_when_set()
    test_a_page_without_a_stream_prints_as_before_streams()
    test_a_present_result_prints_its_tails_and_an_absent_one_prints_nothing()
    test_an_empty_answer_prints_nothing_as_text_and_braces_as_json()
    test_an_unknown_enum_number_prints_as_the_number_and_a_known_one_by_its_short_name()
    test_a_queue_status_attempts_and_events_print_in_descriptor_order()
    test_a_oneof_member_prints_in_the_place_the_definition_names_it()
    test_the_entries_of_a_map_print_in_byte_order_and_by_the_key_without_control_characters()
    test_a_string_loses_its_control_characters_and_keeps_other_characters()
    test_a_set_optional_scalar_at_its_default_prints_and_an_implicit_one_does_not()
    test_answer_text_and_answer_json_read_a_message_directly()
    print("test_answers: PASS")
