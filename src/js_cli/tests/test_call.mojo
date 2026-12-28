# =============================================================================
# test_call.mojo: `js call`, one call named in full with its request read from
# a file or standard input and sent as read, its answer printed as one JSON
# line whatever `--json` says.
#
# The port of crates/js-cli/tests/cli/call.rs: the answer, the name checks,
# the refusal of a request that cannot be read, the id that is not drawn, and
# the failures.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_client import CODE_INVALID_ARGUMENT, CODE_NOT_FOUND, JobError
from js_proto.service import GetJobRequest, GetJobResponse, SubmitJobRequest, SubmitJobResponse
from proto_codec import Serializable, decode_json, encode_proto

from js_cli import MemoryOutput, Reply, ScriptedClient, ScriptedServices, called, run_with

comptime _BASE = "--server http://localhost:7070 --token-file tok"
comptime _ANSWER = '{"job":{"id":"j-1","state":"JOB_STATE_RUNNING"}}\n'
comptime _NOT_A_CALL = " is not a call of the job service: name one as PACKAGE.SERVICE/METHOD, such as jobscheduler.v1.JobService/GetJob"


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


def _of[M: Serializable & Deinitable](json: String) raises -> List[UInt8]:
    return encode_proto(decode_json[M](json))


def _one(var reply: Reply) -> List[Reply]:
    var replies = List[Reply]()
    replies.append(reply^)
    return replies^


def _serving(rpc: String, var reply: Reply) -> ScriptedClient:
    var client = ScriptedClient()
    client.script(rpc, _one(reply^))
    return client^


def _services(client: ScriptedClient) -> ScriptedServices:
    var services = ScriptedServices()
    services.clients.append(client.copy())
    return services^


def _get_job() raises -> Reply:
    return Reply.of[GetJobResponse]('{"job":{"id":"j-1","state":"JOB_STATE_RUNNING"}}')


def test_a_call_sends_the_request_as_read_and_prints_one_json_line() raises:
    """The request of a file in either spelling of its field is sent as that
    message on that call, and the answer is one line of proto3 JSON with or
    without `--json`; nothing else is printed."""
    var client = _serving("GetJob", _get_job())
    var services = _services(client)
    services.add_file("camel.json", '{"jobId":"j-1"}')
    services.add_file("snake.json", '{"job_id":"j-1"}')
    var camel = _run(_words("call jobscheduler.v1.JobService/GetJob --request camel.json " + String(_BASE)), services)
    assert_equal(camel.status, 0)
    assert_equal(camel.out, _ANSWER)
    assert_equal(camel.err, "")
    var snake = _run(_words("call --json jobscheduler.v1.JobService/GetJob --request snake.json " + String(_BASE)), services)
    assert_equal(snake.out, _ANSWER)
    var expected = _of[GetJobRequest]('{"jobId":"j-1"}')
    assert_true(client.request("GetJob", 0) == expected, "the first request")
    assert_true(client.request("GetJob", 1) == expected, "the second request")
    assert_equal(services.servers[0], "http://localhost:7070")


def test_a_request_read_from_standard_input_is_the_same_request() raises:
    """`--request -` reads standard input and sends what a file would."""
    var client = _serving("GetJob", _get_job())
    var services = _services(client)
    services.stdin = '{"jobId":"j-1"}'
    var ran = _run(_words("call jobscheduler.v1.JobService/GetJob --request - " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, _ANSWER)
    assert_true(client.request("GetJob", 0) == _of[GetJobRequest]('{"jobId":"j-1"}'), "the request")


def test_a_name_that_is_not_a_call_of_the_service_is_refused_before_anything_is_read() raises:
    """Seven names that are not `jobscheduler.v1.JobService/<Call>` are a usage
    failure quoting the name, exit 2, nothing on stdout and nothing dialled; as
    JSON it is an object."""
    var names = List[String]()
    names.append("jobscheduler.v1.JobService/NoSuchCall")
    names.append("jobscheduler.v1.NoService/GetJob")
    names.append("GetJob")
    names.append("/jobscheduler.v1.JobService/GetJob")
    names.append("jobscheduler.v1.JobService/GetJob/more")
    names.append("jobscheduler.provider.v1.MountProvider/Mount")
    names.append("")
    var services = _services(ScriptedClient())
    for k in range(len(names)):
        var args = List[String]()
        args.append("call")
        args.append(names[k].copy())
        args.extend(_words("--request nope.json " + String(_BASE)))
        var ran = _run(args, services)
        assert_equal(ran.status, 2)
        assert_equal(ran.out, "")
        assert_equal(ran.err, 'js: "' + names[k] + '"' + String(_NOT_A_CALL) + "\n")
    var json = List[String]()
    json.append("call")
    json.append("--json")
    json.append("GetJob")
    json.extend(_words("--request nope.json " + String(_BASE)))
    assert_equal(
        _run(json, services).err,
        '{"error":"usage","message":"\\"GetJob\\"' + String(_NOT_A_CALL) + '"}\n',
    )
    assert_equal(services.connected, 0)


def test_called_finds_each_call_of_the_job_service_by_its_full_name() raises:
    """`called` is the command of the call a full name names."""
    assert_equal(called("jobscheduler.v1.JobService/SubmitJob").rpc, "SubmitJob")
    assert_equal(called("jobscheduler.v1.JobService/GetUsage").rpc, "GetUsage")


def test_a_request_that_cannot_be_read_or_is_not_the_message_is_refused_by_name() raises:
    """JSON that is not complete, not one value, a message with a field the
    request does not have, a file that is missing and standard input that is
    not text are each `--request: <source>: <why>`, exit 2, nothing sent."""
    var services = _services(ScriptedClient())
    services.add_file("open.json", '{')
    services.add_file("empty.json", "")
    services.add_file("two.json", '{"jobId": "j-1"} {}')
    services.add_file("typo.json", '{"jobIdd":"j-1"}')
    var prefix = "call jobscheduler.v1.JobService/GetJob --request "
    var suffix = " " + String(_BASE)
    assert_equal(
        _run(_words(prefix + "open.json" + suffix), services).err,
        "js: --request: open.json: is not JSON: EOF while parsing an object at line 1 column 1\n",
    )
    assert_equal(
        _run(_words(prefix + "empty.json" + suffix), services).err,
        "js: --request: empty.json: is not JSON: EOF while parsing a value at line 1 column 0\n",
    )
    assert_equal(
        _run(_words(prefix + "two.json" + suffix), services).err,
        "js: --request: two.json: is not JSON: trailing characters at line 1 column 18\n",
    )
    var typo = _run(_words(prefix + "typo.json" + suffix), services)
    assert_equal(typo.status, 2)
    assert_true(typo.err.startswith("js: --request: typo.json: is not a jobscheduler.v1.GetJobRequest: "), typo.err)
    assert_equal(
        _run(_words(prefix + "nope.json" + suffix), services).err,
        "js: --request: nope.json: No such file or directory (os error 2)\n",
    )
    services.stdin_error = Optional[String]("stream did not contain valid UTF-8")
    assert_equal(
        _run(_words(prefix + "-" + suffix), services).err,
        "js: --request: standard input: stream did not contain valid UTF-8\n",
    )
    assert_equal(services.connected, 0)


def test_a_call_needs_its_method_and_its_request() raises:
    """A call with no method or no `--request` is a usage error of the command
    line (exit 2); nothing is sent."""
    var services = _services(ScriptedClient())
    var no_method = _run(_words("call --request x.json " + String(_BASE)), services)
    assert_equal(no_method.status, 2)
    assert_true(no_method.err.startswith("error: the following required arguments were not provided:"), no_method.err)
    var no_request = _run(_words("call jobscheduler.v1.JobService/GetJob " + String(_BASE)), services)
    assert_equal(no_request.status, 2)
    assert_true(no_request.err.startswith("error: the following required arguments were not provided:"), no_request.err)
    assert_equal(services.connected, 0)


def test_a_submit_is_sent_as_read_with_no_id_drawn() raises:
    """`call` of SubmitJob does not draw an id, and prints no line of its
    own."""
    var client = _serving("SubmitJob", Reply.of[SubmitJobResponse]('{"job":{"id":""}}'))
    var services = _services(client)
    services.random.append(1)
    services.add_file("bare.json", '{"spec":{"image":"i"}}')
    var ran = _run(_words("call jobscheduler.v1.JobService/SubmitJob --request bare.json " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.err, "")
    assert_true(client.request("SubmitJob", 0) == _of[SubmitJobRequest]('{"spec":{"image":"i"}}'), "the request")


def test_a_lost_answer_is_exit_9_and_other_failures_exit_as_a_command_does() raises:
    """A lost answer says the call may have taken effect (exit 9); a refusal
    is exit 3, invalid-argument exit 4, an unreachable server exit 1; nothing
    is printed on stdout."""
    var lost = _services(_serving("GetJob", Reply.failure(JobError.may_have_acted_error("no answer from http://localhost:7070 after the request was sent: busy"))))
    lost.add_file("r.json", '{"jobId":"j-1"}')
    var args = "call jobscheduler.v1.JobService/GetJob --request r.json " + String(_BASE)
    var unconfirmed = _run(_words(args), lost)
    assert_equal(unconfirmed.status, 9)
    assert_equal(
        unconfirmed.err,
        "js: no answer from http://localhost:7070 after the request was sent: busy; the call may have taken effect\n",
    )
    var json = _services(_serving("GetJob", Reply.failure(JobError.may_have_acted_error("no answer"))))
    json.add_file("r.json", '{"jobId":"j-1"}')
    assert_equal(
        _run(_words("call --json jobscheduler.v1.JobService/GetJob --request r.json " + String(_BASE)), json).err,
        '{"error":"unconfirmed","message":"no answer; the call may have taken effect"}\n',
    )
    var missing = _services(_serving("GetJob", Reply.failure(JobError.rejected(CODE_NOT_FOUND, "no job j-1"))))
    missing.add_file("r.json", '{"jobId":"j-1"}')
    var refused = _run(_words(args), missing)
    assert_equal(refused.status, 3)
    assert_equal(refused.out, "")
    assert_equal(refused.err, "js: refused: no job j-1\n")
    var invalid = _services(_serving("GetJob", Reply.failure(JobError.rejected(CODE_INVALID_ARGUMENT, "job id too long"))))
    invalid.add_file("r.json", '{"jobId":"j-1"}')
    assert_equal(_run(_words(args), invalid).status, 4)
    var down = _services(_serving("GetJob", Reply.failure(JobError.unreached("cannot reach http://localhost:7070: nothing listens"))))
    down.add_file("r.json", '{"jobId":"j-1"}')
    var unreached = _run(_words(args), down)
    assert_equal(unreached.status, 1)
    assert_equal(unreached.err, "js: cannot reach http://localhost:7070: nothing listens\n")


def test_an_answer_the_table_does_not_know_and_an_unwritable_stdout_are_server_failures() raises:
    """Bytes that are not the response name the message; a stdout that cannot
    be written says so; both exit 1."""
    var bytes = List[UInt8]()
    bytes.append(0xFF)
    bytes.append(0xFF)
    var stale = _services(_serving("GetJob", Reply.raw(bytes^)))
    stale.add_file("r.json", '{"jobId":"j-1"}')
    var args = "call jobscheduler.v1.JobService/GetJob --request r.json " + String(_BASE)
    var ran = _run(_words(args), stale)
    assert_equal(ran.status, 1)
    assert_true(ran.err.startswith("js: the job command table does not match the job service (jobscheduler.v1.GetJobResponse: "), ran.err)
    var closed = _services(_serving("GetJob", _get_job()))
    closed.add_file("r.json", '{"jobId":"j-1"}')
    var stderr = MemoryOutput()
    var status = run_with(_words(args), MemoryOutput.closed("closed"), stderr.copy(), closed)
    assert_equal(status, 1)
    assert_equal(stderr.text(), "js: cannot write the answer: closed\n")


def main() raises:
    test_a_call_sends_the_request_as_read_and_prints_one_json_line()
    test_a_request_read_from_standard_input_is_the_same_request()
    test_a_name_that_is_not_a_call_of_the_service_is_refused_before_anything_is_read()
    test_called_finds_each_call_of_the_job_service_by_its_full_name()
    test_a_request_that_cannot_be_read_or_is_not_the_message_is_refused_by_name()
    test_a_call_needs_its_method_and_its_request()
    test_a_submit_is_sent_as_read_with_no_id_drawn()
    test_a_lost_answer_is_exit_9_and_other_failures_exit_as_a_command_does()
    test_an_answer_the_table_does_not_know_and_an_unwritable_stdout_are_server_failures()
