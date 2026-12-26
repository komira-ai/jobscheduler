# =============================================================================
# test_run.mojo: `js job run` through `run_with` over scripted services: the
# submit with its id, the three readers (the wait and the two follows) on three
# threads, the end line after both streams, the cancel at a first signal, the
# end at a second, and the failures.
#
# The port of the run cases of crates/js-cli/tests/cli/job_loops.rs. Each
# reader has a client of its own, scripted apart, so what each asked is read
# per client; a signal is a number in a list.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_client import CODE_FAILED_PRECONDITION, JobError
from js_proto.job import JobState
from js_proto.service import (
    CancelJobResponse,
    GetJobResponse,
    GetLogsResponse,
    GetResultResponse,
    SubmitJobRequest,
    SubmitJobResponse,
)
from proto_codec import decode_json, encode_proto

from js_cli import MemoryOutput, Reply, ScriptedClient, ScriptedServices, run_with, text_bytes

comptime _BASE = "--server http://localhost:7070 --token-file tok"
comptime _ID = "000102030405060708090a0b0c0d0e0f"
comptime _LOST = "no answer from http://localhost:7070 after the request was sent: busy"


struct _Ran(Movable):
    var status: Int
    var out: String
    var err: String

    def __init__(out self, status: Int, var out_: String, var err: String):
        self.status = status
        self.out = out_^
        self.err = err^


struct _Rig(Movable):
    """The three clients of a run and the services holding them."""

    var control: ScriptedClient
    var from_stdout: ScriptedClient
    var from_stderr: ScriptedClient
    var services: ScriptedServices

    def __init__(out self):
        self.control = ScriptedClient()
        self.from_stdout = ScriptedClient()
        self.from_stderr = ScriptedClient()
        self.services = ScriptedServices()
        self.services.random = _drawn_bytes()

    def hand_out(mut self):
        """Makes the three clients the ones `connect` hands out, in order."""
        self.services.clients.append(self.control.copy())
        self.services.clients.append(self.from_stdout.copy())
        self.services.clients.append(self.from_stderr.copy())


def _drawn_bytes() -> List[UInt8]:
    var bytes = List[UInt8]()
    for k in range(16):
        bytes.append(UInt8(k))
    return bytes^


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


def _ints(numbers: List[Int]) -> String:
    var text = String()
    for k in range(len(numbers)):
        if k > 0:
            text += ","
        text += String(numbers[k])
    return text^


def _replies(first: Reply, *more: Reply) -> List[Reply]:
    var replies = List[Reply]()
    replies.append(first.copy())
    for k in range(len(more)):
        replies.append(more[k].copy())
    return replies^


def _state(name: String) raises -> Reply:
    return Reply.of[GetJobResponse]('{"job":{"id":"j-1","state":"JOB_STATE_' + name + '"}}')


def _page(data: String, next_offset: Int, eof: Bool) raises -> Reply:
    var page = decode_json[GetLogsResponse]("{}")
    page.data = text_bytes(data)
    page.next_offset = UInt64(next_offset)
    page.eof = eof
    return Reply.message(page)


def _gap_page(data: String, next_offset: Int) raises -> Reply:
    var page = decode_json[GetLogsResponse]('{"gaps":[{"offset":"0","length":"3"}]}')
    page.data = text_bytes(data)
    page.next_offset = UInt64(next_offset)
    page.eof = True
    return Reply.message(page)


def _submitted(id: String) raises -> Reply:
    return Reply.of[SubmitJobResponse]('{"job":{"id":"' + id + '"}}')


def _quick(mut rig: _Rig, states: List[Reply], submit: Bool = True) raises:
    """A run whose streams end at once with `out` and `oops`, and whose job is
    read as `states` says."""
    if submit:
        rig.control.script("SubmitJob", _replies(_submitted("j-1")))
    rig.control.script("GetJob", states.copy())
    rig.from_stdout.script("GetLogs", _replies(_page("out\n", 4, True)))
    rig.from_stderr.script("GetLogs", _replies(_page("oops\n", 5, True)))
    rig.hand_out()


def test_a_run_writes_both_streams_and_prints_the_end_last_on_stderr() raises:
    """The submit names its id; the job is read until it has ended with a pause
    of two seconds after each live read; the job's stdout goes to stdout and
    its stderr to stderr, and `job <id> <end>` is the last line on stderr; the
    status is the job's."""
    var rig = _Rig()
    _quick(rig, _replies(_state("RUNNING"), _state("SUCCEEDED")))
    var ran = _run(_words("job run --id j-1 --spec.image img " + String(_BASE)), rig.services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "out\n")
    assert_equal(ran.err, "oops\njob j-1 succeeded\n")
    assert_equal(rig.control.count("SubmitJob"), 1)
    assert_equal(rig.control.count("GetJob"), 2)
    assert_equal(rig.from_stdout.count("GetLogs"), 1)
    assert_equal(rig.from_stderr.count("GetLogs"), 1)
    assert_equal(_ints(rig.services.pauses[0].asked[]), "2")
    assert_equal(rig.services.connected, 3)
    assert_equal(rig.services.servers[2], "http://localhost:7070")


def test_a_run_exits_with_the_status_of_the_end_of_its_job() raises:
    """A job stopped at its wall limit is status 12 with `job <id> timed-out`
    on stderr, and `--json` writes the end as an object."""
    var rig = _Rig()
    _quick(rig, _replies(_state("FAILED")))
    rig.control.script(
        "GetResult", _replies(Reply.of[GetResultResponse]('{"result":{"reason":"RESULT_REASON_WALL_LIMIT"}}'))
    )
    var ran = _run(_words("job run --json --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 12)
    assert_equal(ran.out, "out\n")
    assert_equal(ran.err, 'oops\n{"id":"j-1","outcome":"timed-out"}\n')


def test_a_run_without_an_id_draws_one_prints_it_first_and_submits_with_it() raises:
    """With no `--id` the drawn id is the first line on stderr, before
    anything is sent, and it is the job the run reads."""
    var rig = _Rig()
    rig.control.script("SubmitJob", _replies(_submitted(String(_ID))))
    rig.control.script("GetJob", _replies(_state("SUCCEEDED")))
    rig.from_stdout.script("GetLogs", _replies(_page("", 0, True)))
    rig.from_stderr.script("GetLogs", _replies(_page("", 0, True)))
    rig.hand_out()
    var ran = _run(_words("job run --spec.image img " + String(_BASE)), rig.services)
    assert_equal(ran.status, 0)
    assert_equal(ran.err, "js: job id " + String(_ID) + "\njob " + String(_ID) + " succeeded\n")
    var sent = decode_json[SubmitJobRequest]('{"spec":{"image":"img","jobId":"' + String(_ID) + '"}}')
    assert_true(rig.control.request("SubmitJob", 0) == encode_proto(sent), "the submit")


def test_a_lost_submit_answer_is_sent_again_with_the_same_id_after_two_seconds() raises:
    """A submit whose answer is lost is sent again, the same bytes, after a
    pause of two seconds, and makes the one job."""
    var rig = _Rig()
    _quick(rig, _replies(_state("SUCCEEDED")), False)
    rig.control.script(
        "SubmitJob", _replies(Reply.failure(JobError.may_have_acted_error(String(_LOST))), _submitted("j-1"))
    )
    var ran = _run(_words("job run --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 0)
    assert_equal(rig.control.count("SubmitJob"), 2)
    assert_true(rig.control.request("SubmitJob", 0) == rig.control.request("SubmitJob", 1), "the same request")
    assert_equal(_ints(rig.services.pauses[0].asked[]), "2")


def test_a_submit_that_fails_ends_the_run_before_anything_is_read() raises:
    """A refused submit is status 3; one lost on every try is sent three times
    and is status 9 naming the id to run the command again with; neither reads
    the job or its streams."""
    var refused = _Rig()
    refused.control.script(
        "SubmitJob", _replies(Reply.failure(JobError.rejected(CODE_FAILED_PRECONDITION, "no-capable-host")))
    )
    refused.hand_out()
    var ran = _run(_words("job run --id j-1 " + String(_BASE)), refused.services)
    assert_equal(ran.status, 3)
    assert_equal(ran.err, "js: refused: no-capable-host\n")
    assert_equal(refused.control.count("GetJob"), 0)
    var lost = _Rig()
    lost.control.script("SubmitJob", _replies(Reply.failure(JobError.may_have_acted_error(String(_LOST)))))
    lost.hand_out()
    var unconfirmed = _run(_words("job run --id j-1 " + String(_BASE)), lost.services)
    assert_equal(unconfirmed.status, 9)
    assert_equal(unconfirmed.err, "js: the job may exist; run the same command again with --id j-1\n")
    assert_equal(lost.control.count("SubmitJob"), 3)
    assert_equal(lost.control.count("GetJob"), 0)


def test_a_signal_source_that_cannot_be_installed_stops_the_run_before_it_sends() raises:
    """`cannot watch for signals: <why>` is a server failure, exit 1, and
    nothing is dialled."""
    var rig = _Rig()
    _quick(rig, _replies(_state("SUCCEEDED")))
    rig.services.signals_error = Optional[String]("no handlers")
    var ran = _run(_words("job run --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 1)
    assert_equal(ran.err, "js: cannot watch for signals: no handlers\n")
    assert_equal(rig.services.connected, 0)


def test_a_wait_that_fails_ends_the_run_at_once_with_status_15() raises:
    """A state this client does not know ends the run with status 15 and its
    message, though the streams are still open."""
    var rig = _Rig()
    var odd = decode_json[GetJobResponse]('{"job":{"id":"j-1"}}')
    odd.job.value().state = JobState(99)
    rig.control.script("SubmitJob", _replies(_submitted("j-1")))
    rig.control.script("GetJob", _replies(Reply.message(odd)))
    rig.from_stdout.script("GetLogs", _replies(_page("", 0, False)))
    rig.from_stderr.script("GetLogs", _replies(_page("", 0, False)))
    rig.hand_out()
    var ran = _run(_words("job run --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 15)
    assert_equal(ran.err, "js: cannot tell how job j-1 ended: job j-1 is in a state this client does not know (99)\n")


def test_a_stream_that_cannot_be_followed_is_said_and_does_not_change_the_status() raises:
    """A follow the server refuses is one line on stderr naming the stream
    and the job; the end is still printed and the status is the job's."""
    var rig = _Rig()
    rig.control.script("SubmitJob", _replies(_submitted("j-1")))
    rig.control.script("GetJob", _replies(_state("SUCCEEDED")))
    var refusal = Reply.failure(JobError.rejected(CODE_FAILED_PRECONDITION, "no-live-logs"))
    rig.from_stdout.script("GetLogs", _replies(refusal))
    rig.from_stderr.script("GetLogs", _replies(refusal))
    rig.hand_out()
    var ran = _run(_words("job run --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 0)
    var first = "js: cannot follow the stdout of job j-1: refused: no-live-logs\n"
    var second = "js: cannot follow the stderr of job j-1: refused: no-live-logs\n"
    var ends = "job j-1 succeeded\n"
    assert_equal(ran.err.byte_length(), first.byte_length() + second.byte_length() + ends.byte_length())
    assert_true(first in ran.err, ran.err)
    assert_true(second in ran.err, ran.err)
    assert_true(ran.err.endswith(ends), ran.err)


def test_a_gap_of_either_stream_is_a_line_on_stderr() raises:
    """Bytes the log store does not hold are a line on stderr, whichever
    stream they belong to."""
    var rig = _Rig()
    rig.control.script("SubmitJob", _replies(_submitted("j-1")))
    rig.control.script("GetJob", _replies(_state("SUCCEEDED")))
    rig.from_stdout.script("GetLogs", _replies(_gap_page("b", 4)))
    rig.from_stderr.script("GetLogs", _replies(_page("", 0, True)))
    rig.hand_out()
    var ran = _run(_words("job run --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "b")
    assert_equal(ran.err, "js: stdout bytes 0 to 3 are not in the log store\njob j-1 succeeded\n")


def test_a_first_signal_cancels_the_job_once_and_the_run_waits_for_its_end() raises:
    """The first signal prints the cancelling line, the job is cancelled once,
    and the run reads on until the job has ended: status 11, and the end line
    last."""
    var rig = _Rig()
    rig.control.script("SubmitJob", _replies(_submitted("j-1")))
    rig.control.script("GetJob", _replies(_state("RUNNING"), _state("RUNNING"), _state("CANCELLED")))
    rig.from_stdout.script("GetLogs", _replies(_page("", 0, True)))
    rig.from_stderr.script("GetLogs", _replies(_page("", 0, True)))
    rig.control.script("CancelJob", _replies(Reply.of[CancelJobResponse]("{}")))
    rig.hand_out()
    rig.services.signal_script.append(2)
    var ran = _run(_words("job run --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 11)
    assert_equal(
        ran.err,
        "js: SIGINT: cancelling job j-1 and waiting for it to end; another signal stops the wait\n"
        "job j-1 cancelled\n",
    )
    assert_equal(rig.control.count("CancelJob"), 1)
    assert_equal(rig.control.count("GetJob"), 3)


def test_a_second_signal_ends_the_run_at_once_with_128_plus_its_number() raises:
    """A second signal ends the run with status 130 for SIGINT and the line
    that says the job may still be running; no second cancel is sent; as JSON
    the two lines are objects."""
    var rig = _Rig()
    rig.control.script("SubmitJob", _replies(_submitted("j-1")))
    rig.control.script("GetJob", _replies(_state("RUNNING")))
    rig.from_stdout.script("GetLogs", _replies(_page("", 0, True)))
    rig.from_stderr.script("GetLogs", _replies(_page("", 0, True)))
    rig.control.script("CancelJob", _replies(Reply.of[CancelJobResponse]("{}")))
    rig.hand_out()
    rig.services.signal_script.append(2)
    rig.services.signal_script.append(2)
    var ran = _run(_words("job run --json --id j-1 " + String(_BASE)), rig.services)
    assert_equal(ran.status, 130)
    assert_equal(
        ran.err,
        '{"cancelling":"j-1","signal":"SIGINT"}\n'
        '{"error":"interrupted","message":"SIGINT again: stopped waiting; job j-1 may still be running (js job cancel --job-id j-1)"}\n',
    )
    assert_equal(rig.control.count("CancelJob"), 1)


def main() raises:
    test_a_run_writes_both_streams_and_prints_the_end_last_on_stderr()
    test_a_run_exits_with_the_status_of_the_end_of_its_job()
    test_a_run_without_an_id_draws_one_prints_it_first_and_submits_with_it()
    test_a_lost_submit_answer_is_sent_again_with_the_same_id_after_two_seconds()
    test_a_submit_that_fails_ends_the_run_before_anything_is_read()
    test_a_signal_source_that_cannot_be_installed_stops_the_run_before_it_sends()
    test_a_wait_that_fails_ends_the_run_at_once_with_status_15()
    test_a_stream_that_cannot_be_followed_is_said_and_does_not_change_the_status()
    test_a_gap_of_either_stream_is_a_line_on_stderr()
    test_a_first_signal_cancels_the_job_once_and_the_run_waits_for_its_end()
    test_a_second_signal_ends_the_run_at_once_with_128_plus_its_number()
