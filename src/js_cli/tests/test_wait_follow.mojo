# =============================================================================
# test_wait_follow.mojo: `js job wait` and `js job follow` through `run_with`
# over scripted services: the reads and pauses of the loops, the end each state
# is, the output of a follow byte for byte, and the failures.
#
# The port of the wait and follow cases of crates/js-cli/tests/cli/
# job_loops.rs.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_client import CODE_FAILED_PRECONDITION, CODE_RESOURCE_EXHAUSTED, JobError
from js_proto.job import JobState
from js_proto.service import GetJobResponse, GetLogsRequest, GetLogsResponse, GetResultResponse
from proto_codec import decode_json, encode_proto

from js_cli import MemoryOutput, Reply, ScriptedClient, ScriptedServices, run_with, text_bytes

comptime _BASE = "--server http://localhost:7070 --token-file tok"
comptime _DOWN = "no answer from http://localhost:7070 after the request was sent: down"


struct _Ran(Movable):
    var status: Int
    var out: String
    var err: String

    def __init__(out self, status: Int, var out_: String, var err: String):
        self.status = status
        self.out = out_^
        self.err = err^


def _words(text: String) -> List[String]:
    var words = List[String]()
    for part in text.split(" "):
        words.append(String(part))
    return words^


def _run(args: List[String], mut services: ScriptedServices) -> _Ran:
    var stdout = MemoryOutput()
    var stderr = MemoryOutput()
    var status = run_with(args, stdout.copy(), stderr.copy(), services)
    return _Ran(status, stdout.text(), stderr.text())


def _run_with(args: List[String], client: ScriptedClient) -> _Ran:
    var services = ScriptedServices()
    services.clients.append(client.copy())
    return _run(args, services)


def _ints(numbers: List[Int]) -> String:
    var text = String()
    for k in range(len(numbers)):
        if k > 0:
            text += ","
        text += String(numbers[k])
    return text^


def _state(name: String) raises -> Reply:
    return Reply.of[GetJobResponse]('{"job":{"id":"j-1","state":"JOB_STATE_' + name + '"}}')


def _replies(first: Reply, *more: Reply) -> List[Reply]:
    var replies = List[Reply]()
    replies.append(first.copy())
    for k in range(len(more)):
        replies.append(more[k].copy())
    return replies^


def _services(client: ScriptedClient) -> ScriptedServices:
    var services = ScriptedServices()
    services.clients.append(client.copy())
    return services^


def _page(data: String, next_offset: Int, eof: Bool) raises -> Reply:
    var page = decode_json[GetLogsResponse]("{}")
    page.data = text_bytes(data)
    page.next_offset = UInt64(next_offset)
    page.eof = eof
    return Reply.message(page)


def _gap_page(data: String, next_offset: Int) raises -> Reply:
    var page = decode_json[GetLogsResponse]('{"gaps":[{"offset":"0","length":"4"}]}')
    page.data = text_bytes(data)
    page.next_offset = UInt64(next_offset)
    page.eof = True
    return Reply.message(page)


def _read(stream: String, from_offset: String) raises -> List[UInt8]:
    return encode_proto(
        decode_json[GetLogsRequest](
            '{"jobId":"j-1","stream":"' + stream + '","fromOffset":"' + from_offset + '","follow":true}'
        )
    )


def test_a_wait_pauses_after_each_read_of_a_live_job_and_prints_its_end() raises:
    """A job read running twice and then succeeded is read three times with a
    pause of two seconds after each live read; the end is `job <id>
    succeeded` on stdout and the status is 0."""
    var client = ScriptedClient()
    client.script("GetJob", _replies(_state("RUNNING"), _state("RUNNING"), _state("SUCCEEDED")))
    var services = _services(client)
    var ran = _run(_words("job wait --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "job j-1 succeeded\n")
    assert_equal(ran.err, "")
    assert_equal(client.count("GetJob"), 3)
    assert_equal(client.count("GetResult"), 0)
    assert_equal(_ints(services.pauses[0].asked[]), "2,2")


def test_each_end_of_a_job_has_its_own_status_and_name() raises:
    """Failed, timed out (a failed job whose result says its wall limit),
    cancelled, lost and failed to start are statuses 10, 12, 11, 13 and 14,
    and only a failed job's result is read; with `--json` the end is an
    object."""
    var states = ["FAILED", "FAILED", "CANCELLED", "LOST", "FAILED_TO_START"]
    var reasons = ["EXIT", "WALL_LIMIT", "EXIT", "EXIT", "EXIT"]
    var codes = [10, 12, 11, 13, 14]
    var names = ["failed", "timed-out", "cancelled", "lost", "failed-to-start"]
    for k in range(len(states)):
        var client = ScriptedClient()
        client.script("GetJob", _replies(_state(states[k])))
        client.script(
            "GetResult",
            _replies(Reply.of[GetResultResponse]('{"result":{"reason":"RESULT_REASON_' + reasons[k] + '"}}')),
        )
        var services = _services(client)
        var ran = _run(_words("job wait --job-id j-1 " + String(_BASE)), services)
        assert_equal(ran.status, codes[k])
        assert_equal(ran.out, "job j-1 " + names[k] + "\n")
        assert_equal(ran.err, "")
        var results = 1 if states[k] == "FAILED" else 0
        assert_equal(client.count("GetResult"), results)
    var timed_out = ScriptedClient()
    timed_out.script("GetJob", _replies(_state("FAILED")))
    timed_out.script("GetResult", _replies(Reply.of[GetResultResponse]('{"result":{"reason":"RESULT_REASON_WALL_LIMIT"}}')))
    var json = _run_with(_words("job wait --json --job-id j-1 " + String(_BASE)), timed_out)
    assert_equal(json.out, '{"id":"j-1","outcome":"timed-out"}\n')


def test_a_failed_call_or_an_unknown_state_is_undetermined_and_prints_no_end() raises:
    """A call that fails ends the wait with status 15 and `cannot tell how job
    <id> ended: <why>`, as does a state this client does not know; nothing is
    printed on stdout."""
    var down = ScriptedClient()
    down.script("GetJob", _replies(Reply.failure(JobError.may_have_acted_error(String(_DOWN)))))
    var failed = _run_with(_words("job wait --job-id j-1 " + String(_BASE)), down)
    assert_equal(failed.status, 15)
    assert_equal(failed.out, "")
    assert_equal(failed.err, "js: cannot tell how job j-1 ended: " + String(_DOWN) + "\n")
    var odd = decode_json[GetJobResponse]('{"job":{"id":"j-1"}}')
    odd.job.value().state = JobState(99)
    var unknown = ScriptedClient()
    unknown.script("GetJob", _replies(Reply.message(odd)))
    var json = _run_with(_words("job wait --json --job-id j-1 " + String(_BASE)), unknown)
    assert_equal(json.status, 15)
    assert_equal(json.out, "")
    assert_equal(
        json.err,
        '{"error":"undetermined","message":"cannot tell how job j-1 ended: job j-1 is in a state this client does not know (99)"}\n',
    )


def test_a_wait_with_an_unusable_flag_is_a_usage_failure_not_undetermined() raises:
    """A flag the client refuses is exit 2 naming it, and so is a missing
    `--server`."""
    var services = _services(ScriptedClient())
    services.connect_error = Optional[JobError](JobError.flag_error("--token-file", "is empty"))
    var ran = _run(_words("job wait --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 2)
    assert_equal(ran.err, "js: --token-file: is empty\n")
    var none = _run_with(_words("job wait --job-id j-1"), ScriptedClient())
    assert_equal(none.err, "js: --server: is required\n")


def test_a_follow_writes_each_byte_once_and_ends_at_the_end_of_the_stream() raises:
    """Pages are written as they come, each read starts where the last
    ended and asks for the stream named with `follow`, an empty page that is
    not the end is followed by a pause of a second, and the status is 0."""
    var client = ScriptedClient()
    client.script("GetLogs", _replies(_page("he", 2, False), _page("", 2, False), _page("llo", 5, True)))
    var services = _services(client)
    var ran = _run(_words("job follow --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "hello")
    assert_equal(ran.err, "")
    assert_equal(client.count("GetLogs"), 3)
    assert_true(client.request("GetLogs", 0) == _read("LOG_STREAM_STDOUT", "0"), "the first read")
    assert_true(client.request("GetLogs", 1) == _read("LOG_STREAM_STDOUT", "2"), "the second read")
    assert_true(client.request("GetLogs", 2) == _read("LOG_STREAM_STDOUT", "2"), "the third read")
    assert_equal(_ints(services.pauses[0].asked[]), "1")


def test_a_follow_of_stderr_writes_its_bytes_to_stdout_and_says_its_gaps_on_stderr() raises:
    """`--stream stderr` reads stderr and writes its bytes to stdout; bytes the
    log store does not hold are a line on stderr, as text or as JSON."""
    var client = ScriptedClient()
    client.script("GetLogs", _replies(_gap_page("ok", 6)))
    var services = _services(client)
    var ran = _run(_words("job follow --stream stderr --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "ok")
    assert_equal(ran.err, "js: stderr bytes 0 to 4 are not in the log store\n")
    assert_true(client.request("GetLogs", 0) == _read("LOG_STREAM_STDERR", "0"), "the read")
    var json_client = ScriptedClient()
    json_client.script("GetLogs", _replies(_gap_page("ok", 6)))
    var json = _run_with(_words("job follow --json --stream stderr --job-id j-1 " + String(_BASE)), json_client)
    assert_equal(json.err, '{"gap":{"length":4,"offset":0,"stream":"stderr"}}\n')


def test_a_busy_server_is_asked_again_after_five_seconds() raises:
    """A follow the server refuses as busy is read again from the same offset
    after a pause of five seconds."""
    var client = ScriptedClient()
    client.script(
        "GetLogs",
        _replies(Reply.failure(JobError.rejected(CODE_RESOURCE_EXHAUSTED, "busy")), _page("a", 1, True)),
    )
    var services = _services(client)
    var ran = _run(_words("job follow --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "a")
    assert_equal(_ints(services.pauses[0].asked[]), "5")


def test_a_lost_read_is_sent_again_three_times_in_a_row_at_most() raises:
    """A read whose answer is lost is sent again after two seconds; a third
    loss in a row ends the follow with status 9; an answer in between starts
    the count again."""
    var lost = Reply.failure(JobError.may_have_acted_error("no answer from http://localhost:7070 after the request was sent: log-store-unavailable"))
    var client = ScriptedClient()
    client.script("GetLogs", _replies(lost))
    var services = _services(client)
    var ran = _run(_words("job follow --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 9)
    assert_equal(ran.out, "")
    assert_equal(
        ran.err,
        "js: no answer from http://localhost:7070 after the request was sent: log-store-unavailable\n",
    )
    assert_equal(client.count("GetLogs"), 3)
    assert_equal(_ints(services.pauses[0].asked[]), "2,2")
    var steady = ScriptedClient()
    steady.script(
        "GetLogs",
        _replies(lost, lost, _page("a", 1, False), lost, lost, _page("b", 2, True)),
    )
    var again = _services(steady)
    var done = _run(_words("job follow --job-id j-1 " + String(_BASE)), again)
    assert_equal(done.status, 0)
    assert_equal(done.out, "ab")
    assert_equal(_ints(again.pauses[0].asked[]), "2,2,2,2")


def test_a_refused_follow_and_an_unwritable_stdout_end_it_with_their_statuses() raises:
    """A refusal is status 3 and writes nothing; a stdout that cannot be
    written is `cannot write the log: <why>`, status 1."""
    var refused = ScriptedClient()
    refused.script(
        "GetLogs",
        _replies(Reply.failure(JobError.rejected(CODE_FAILED_PRECONDITION, "no-live-logs"))),
    )
    var ran = _run_with(_words("job follow --job-id j-1 " + String(_BASE)), refused)
    assert_equal(ran.status, 3)
    assert_equal(ran.out, "")
    assert_equal(ran.err, "js: refused: no-live-logs\n")
    var written = ScriptedClient()
    written.script("GetLogs", _replies(_page("x", 1, True)))
    var stderr = MemoryOutput()
    var closed = _services(written)
    var status = run_with(
        _words("job follow --job-id j-1 " + String(_BASE)),
        MemoryOutput.closed("closed"),
        stderr.copy(),
        closed,
    )
    assert_equal(status, 1)
    assert_equal(stderr.text(), "js: cannot write the log: closed\n")


def main() raises:
    test_a_wait_pauses_after_each_read_of_a_live_job_and_prints_its_end()
    test_each_end_of_a_job_has_its_own_status_and_name()
    test_a_failed_call_or_an_unknown_state_is_undetermined_and_prints_no_end()
    test_a_wait_with_an_unusable_flag_is_a_usage_failure_not_undetermined()
    test_a_follow_writes_each_byte_once_and_ends_at_the_end_of_the_stream()
    test_a_follow_of_stderr_writes_its_bytes_to_stdout_and_says_its_gaps_on_stderr()
    test_a_busy_server_is_asked_again_after_five_seconds()
    test_a_lost_read_is_sent_again_three_times_in_a_row_at_most()
    test_a_refused_follow_and_an_unwritable_stdout_end_it_with_their_statuses()
