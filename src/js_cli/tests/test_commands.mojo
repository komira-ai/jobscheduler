# =============================================================================
# test_commands.mojo: the commands generated from the job service's table, run
# through `run_with` over scripted services: the flags become one request, the
# call is made once, the answer is printed, and every failure ends with its
# own line and exit status.
#
# The port of the cases of crates/js-cli/tests/cli/{jobs,call}.rs that need no
# network: the request a flag set builds, the drawn id and where it is printed,
# `--request` in place of the flags, the answer as text and as JSON, and what
# each kind of failure prints.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_client import (
    CODE_FAILED_PRECONDITION,
    CODE_INVALID_ARGUMENT,
    CODE_NOT_FOUND,
    CODE_UNAUTHENTICATED,
    FollowError,
    JobError,
)
from js_proto.service import (
    CordonHostRequest,
    CordonHostResponse,
    GetJobRequest,
    GetJobResponse,
    GetUsageRequest,
    GetUsageResponse,
    ListJobsRequest,
    ListJobsResponse,
    SubmitJobRequest,
    SubmitJobResponse,
)
from proto_codec import Serializable, decode_json, encode_proto

from js_cli import (
    MemoryOutput,
    Reply,
    ScriptedClient,
    ScriptedServices,
    failure_of,
    follow_failure,
    run_with,
)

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


def _same(a: List[UInt8], b: List[UInt8]) raises:
    """That two requests are the same bytes."""
    assert_true(a == b, "the request is not the expected message")


def _joined(names: List[String]) -> String:
    var text = String()
    for k in range(len(names)):
        if k > 0:
            text += ","
        text += names[k]
    return text^


def _drawn_bytes() -> List[UInt8]:
    var bytes = List[UInt8]()
    for k in range(16):
        bytes.append(UInt8(k))
    return bytes^


def _of[M: Serializable & Deinitable](json: String) raises -> List[UInt8]:
    """The wire bytes of the message `json` names."""
    return encode_proto(decode_json[M](json))


def _with(var client: ScriptedClient) -> ScriptedServices:
    var services = ScriptedServices()
    services.clients.append(client^)
    services.random = _drawn_bytes()
    return services^


def _client(rpc: String, var replies: List[Reply]) -> ScriptedClient:
    var client = ScriptedClient()
    client.script(rpc, replies^)
    return client^


def _one(var reply: Reply) -> List[Reply]:
    var replies = List[Reply]()
    replies.append(reply^)
    return replies^


def _running() raises -> Reply:
    return Reply.of[GetJobResponse]('{"job":{"id":"j-1","state":"JOB_STATE_RUNNING"}}')


def test_job_get_prints_its_answer_as_text_lines_and_as_one_json_line() raises:
    """`job get` sends one GetJob for the job id, to the server and with the
    token file given, and prints the answer as lines, or with `--json` as one
    line of proto3 JSON."""
    var client = _client("GetJob", _one(_running()))
    var services = _with(client.copy())
    var ran = _run(_words("job get --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "job.id: j-1\njob.state: running\n")
    assert_equal(ran.err, "")
    assert_equal(_joined(client.calls()), "GetJob")
    _same(client.request("GetJob", 0), _of[GetJobRequest]('{"jobId":"j-1"}'))
    assert_equal(services.servers[0], "http://localhost:7070")
    assert_equal(services.token_files[0], "tok")
    assert_false(Bool(services.ca_certs[0]))
    var json = _run(_words("job get --json --job-id j-1 " + String(_BASE)), services)
    assert_equal(json.status, 0)
    assert_equal(json.out, '{"job":{"id":"j-1","state":"JOB_STATE_RUNNING"}}\n')


def test_an_answer_with_nothing_set_prints_nothing_as_text_and_braces_as_json() raises:
    """An empty answer prints no line in text and `{}` with `--json`."""
    var client = _client("ListJobs", _one(Reply.of[ListJobsResponse]("{}")))
    var services = _with(client.copy())
    var text = _run(_words("job list " + String(_BASE)), services)
    assert_equal(text.status, 0)
    assert_equal(text.out, "")
    var json = _run(_words("job list --json " + String(_BASE)), services)
    assert_equal(json.out, "{}\n")


def test_repeated_flags_and_pairs_become_one_request() raises:
    """An enum flag given twice is two values of its list; `KEY=VALUE` flags
    are merged into one map."""
    var client = _client("ListJobs", _one(Reply.of[ListJobsResponse]("{}")))
    var services = _with(client.copy())
    var ran = _run(_words("job list --states queued --states running --labels app=x --labels env=y " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    _same(
        client.request("ListJobs", 0),
        _of[ListJobsRequest]('{"states":["JOB_STATE_QUEUED","JOB_STATE_RUNNING"],"labels":{"app":"x","env":"y"}}'),
    )


def test_a_one_word_command_and_its_u64_flag() raises:
    """`usage` is one word; a 64-bit flag is a JSON string in the request."""
    var client = _client("GetUsage", _one(Reply.of[GetUsageResponse]("{}")))
    var services = _with(client.copy())
    var ran = _run(_words("usage --from-ms 5 " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    _same(client.request("GetUsage", 0), _of[GetUsageRequest]('{"fromMs":"5"}'))


def test_the_server_and_the_token_file_are_required_in_that_order() raises:
    """A missing `--server` is refused first, then a missing `--token-file`,
    each before anything is read, drawn or dialled; with `--json` the failure
    is an object."""
    var services = _with(ScriptedClient())
    var none = _run(_words("job get --job-id j-1"), services)
    assert_equal(none.status, 2)
    assert_equal(none.out, "")
    assert_equal(none.err, "js: --server: is required\n")
    var no_token = _run(_words("job get --job-id j-1 --server http://localhost:7070"), services)
    assert_equal(no_token.status, 2)
    assert_equal(no_token.err, "js: --token-file: is required\n")
    var json = _run(_words("job get --json --job-id j-1"), services)
    assert_equal(json.err, '{"error":"usage","message":"--server: is required"}\n')
    assert_equal(services.connected, 0)


def test_a_flag_the_client_refuses_is_a_usage_failure_naming_it() raises:
    """The client's refusal of a flag is `js: <flag>: <why>`, exit 2, and
    nothing is called."""
    var services = _with(ScriptedClient())
    services.connect_error = Optional[JobError](JobError.flag_error("--ca-cert", "is not a certificate"))
    var ran = _run(_words("job get --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 2)
    assert_equal(ran.err, "js: --ca-cert: is not a certificate\n")


def test_a_submit_draws_an_id_prints_it_before_it_sends_and_sends_it() raises:
    """With no `--id` and no id in a request, `job submit` draws 32 hex digits
    from the random source, prints `js: job id <id>` on stderr and sends the
    id as the spec's job id with the other flags merged into one spec."""
    var client = _client("SubmitJob", _one(Reply.of[SubmitJobResponse]('{"job":{"id":"' + String(_ID) + '"}}')))
    var services = _with(client.copy())
    var ran = _run(
        _words("job submit --spec.image img --spec.args a --spec.args b --spec.labels team=core " + String(_BASE)),
        services,
    )
    assert_equal(ran.status, 0)
    assert_equal(ran.err, "js: job id " + String(_ID) + "\n")
    assert_equal(ran.out, "job.id: " + String(_ID) + "\n")
    _same(
        client.request("SubmitJob", 0),
        _of[SubmitJobRequest](
            '{"spec":{"image":"img","args":["a","b"],"labels":{"team":"core"},"jobId":"' + String(_ID) + '"}}'
        ),
    )
    var json = _run(_words("job submit --json --spec.image img " + String(_BASE)), services)
    assert_equal(json.err, '{"id":"' + String(_ID) + '"}\n')


def test_a_submit_with_its_id_prints_no_id() raises:
    """`--id` is the job id and nothing is drawn or printed."""
    var client = _client("SubmitJob", _one(Reply.of[SubmitJobResponse]('{"job":{"id":"mine-1"}}')))
    var services = _with(client.copy())
    var ran = _run(_words("job submit --id mine-1 --spec.image img " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.err, "")
    _same(
        client.request("SubmitJob", 0),
        _of[SubmitJobRequest]('{"spec":{"jobId":"mine-1","image":"img"}}'),
    )


def test_an_empty_id_is_refused_before_anything_is_sent() raises:
    """`--id ""` is refused by name; the service would choose an id, and a
    repeat after a lost answer would make a second job."""
    var services = _with(ScriptedClient())
    var args = _words("job submit --id")
    args.append("")
    args.extend(_words(_BASE))
    var ran = _run(args, services)
    assert_equal(ran.status, 2)
    assert_equal(ran.err, "js: --id: must not be empty: leave the flag out to have js draw an id\n")
    assert_equal(services.connected, 0)


def test_a_drawn_id_that_cannot_be_drawn_or_printed_stops_the_command() raises:
    """A random source that fails is `cannot draw a random id: <why>` (exit 1);
    an stderr that cannot be written is `cannot print the drawn id, so nothing
    was sent: <why>`, and nothing is called."""
    var services = _with(ScriptedClient())
    services.random_error = Optional[String]("no entropy")
    var drawn = _run(_words("job submit --spec.image img " + String(_BASE)), services)
    assert_equal(drawn.status, 1)
    assert_equal(drawn.err, "js: cannot draw a random id: no entropy\n")
    assert_equal(services.connected, 0)
    services.random_error = None
    var stdout = MemoryOutput()
    var status = run_with(
        _words("job submit --spec.image img " + String(_BASE)), stdout.copy(), MemoryOutput.closed("closed"), services
    )
    assert_equal(status, 1)
    assert_equal(services.connected, 0)


def test_a_request_file_stands_in_for_the_flags() raises:
    """`--request` is the whole request; a required flag is not needed, and
    the file's job id is kept (nothing drawn)."""
    var get = _client("GetJob", _one(_running()))
    var services = _with(get.copy())
    services.add_file("req.json", '{"job_id":"j-1"}')
    var ran = _run(_words("job get --request req.json " + String(_BASE)), services)
    assert_equal(ran.status, 0)
    assert_equal(ran.out, "job.id: j-1\njob.state: running\n")
    _same(get.request("GetJob", 0), _of[GetJobRequest]('{"jobId":"j-1"}'))
    var stdin = _with(_client("GetJob", _one(_running())))
    stdin.stdin = '{"jobId":"j-1"}'
    var piped = _run(_words("job get --request - " + String(_BASE)), stdin)
    assert_equal(piped.out, "job.id: j-1\njob.state: running\n")


def test_the_id_flag_replaces_the_id_of_a_request_and_a_request_without_one_draws_it() raises:
    """`--id` wins over the request's `spec.jobId` and the other fields stay;
    a request with no id, or an empty one, gets a drawn id, printed."""
    var keyed = _client("SubmitJob", _one(Reply.of[SubmitJobResponse]('{"job":{"id":"mine-2"}}')))
    var services = _with(keyed.copy())
    services.add_file("keyed.json", '{"spec":{"jobId":"mine-1","image":"keep"}}')
    services.add_file("bare.json", '{"spec":{"image":"keep","jobId":""}}')
    var replaced = _run(_words("job submit --request keyed.json --id mine-2 " + String(_BASE)), services)
    assert_equal(replaced.status, 0)
    assert_equal(replaced.err, "")
    _same(
        keyed.request("SubmitJob", 0), _of[SubmitJobRequest]('{"spec":{"jobId":"mine-2","image":"keep"}}')
    )
    var kept = _run(_words("job submit --request keyed.json " + String(_BASE)), services)
    assert_equal(kept.err, "")
    _same(
        keyed.request("SubmitJob", 1), _of[SubmitJobRequest]('{"spec":{"jobId":"mine-1","image":"keep"}}')
    )
    var drawn = _run(_words("job submit --request bare.json " + String(_BASE)), services)
    assert_equal(drawn.err, "js: job id " + String(_ID) + "\n")
    _same(
        keyed.request("SubmitJob", 2),
        _of[SubmitJobRequest]('{"spec":{"image":"keep","jobId":"' + String(_ID) + '"}}'),
    )


def test_a_request_with_another_flag_is_refused_by_the_parser() raises:
    """`--request` with any flag of its command but `--id` is a usage error
    of the command line (exit 2); nothing is sent."""
    var services = _with(ScriptedClient())
    services.add_file("req.json", '{"job_id":"j-1"}')
    var ran = _run(_words("job get --request req.json --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 2)
    assert_equal(ran.out, "")
    assert_true(ran.err.startswith("error: the argument '--"), ran.err)
    assert_true("' cannot be used with '--" in ran.err, ran.err)
    assert_equal(services.connected, 0)


def test_a_request_that_cannot_be_read_or_is_not_the_message_is_refused_by_name() raises:
    """A missing file, standard input that is not text, JSON that is not an
    object of the request: `--request: <source>: <why>`, exit 2, nothing
    called."""
    var services = _with(ScriptedClient())
    services.add_file("open.json", "{")
    services.add_file("typo.json", '{"jobIdd":"j-1"}')
    var missing = _run(_words("job get --request nope.json " + String(_BASE)), services)
    assert_equal(missing.status, 2)
    assert_equal(missing.err, "js: --request: nope.json: No such file or directory (os error 2)\n")
    var open = _run(_words("job get --request open.json " + String(_BASE)), services)
    assert_equal(open.err, "js: --request: open.json: is not JSON: EOF while parsing an object at line 1 column 1\n")
    var typo = _run(_words("job get --request typo.json " + String(_BASE)), services)
    assert_equal(typo.status, 2)
    assert_true(typo.err.startswith("js: --request: typo.json: is not a jobscheduler.v1.GetJobRequest: "), typo.err)
    services.stdin_error = Optional[String]("stream did not contain valid UTF-8")
    var stdin = _run(_words("job get --request - " + String(_BASE)), services)
    assert_equal(stdin.err, "js: --request: standard input: stream did not contain valid UTF-8\n")
    assert_equal(services.connected, 0)


def test_a_flag_the_message_refuses_names_the_flag() raises:
    """A duration that is a valid count of seconds but overflows its 32-bit
    field is refused naming the flag; one that fits is sent."""
    var client = _client("CordonHost", _one(Reply.of[CordonHostResponse]("{}")))
    var services = _with(client.copy())
    var refused = _run(_words("host cordon --host-id h-1 --cordon-secs 9999999h " + String(_BASE)), services)
    assert_equal(refused.status, 2)
    assert_true(refused.err.startswith("js: --cordon-secs: "), refused.err)
    assert_equal(services.connected, 0)
    var ok = _run(_words("host cordon --host-id h-1 --cordon-secs 2m " + String(_BASE)), services)
    assert_equal(ok.status, 0)
    _same(client.request("CordonHost", 0), _of[CordonHostRequest]('{"hostId":"h-1","cordonSecs":120}'))


def test_a_file_flag_reads_its_file_and_a_missing_one_is_refused_by_name() raises:
    """A `-file` flag puts the JSON of its file at its field; a file that is
    missing is `--<flag>: <path>: <why>`."""
    var client = _client("SubmitJob", _one(Reply.of[SubmitJobResponse]("{}")))
    var services = _with(client.copy())
    services.add_file("key.json", '"a2V5"')
    var ok = _run(_words("job submit --id j-1 --spec.callback.signing-key-file key.json " + String(_BASE)), services)
    assert_equal(ok.status, 0)
    _same(
        client.request("SubmitJob", 0),
        _of[SubmitJobRequest]('{"spec":{"jobId":"j-1","callback":{"signingKey":"a2V5"}}}'),
    )
    var missing = _run(_words("job submit --id j-1 --spec.callback.signing-key-file nope.json " + String(_BASE)), services)
    assert_equal(missing.status, 2)
    assert_equal(
        missing.err,
        "js: --spec.callback.signing-key-file: nope.json: No such file or directory (os error 2)\n",
    )


def test_a_lost_answer_says_whether_the_call_is_safe_to_repeat() raises:
    """A submit with an id says the job may exist and how to run the same
    command again; a call with no key says it may have taken effect; both are
    exit 9."""
    var lost = Reply.failure(JobError.may_have_acted_error(String(_LOST)))
    var services = _with(_client("SubmitJob", _one(lost.copy())))
    var submit = _run(_words("job submit --id j-1 " + String(_BASE)), services)
    assert_equal(submit.status, 9)
    assert_equal(submit.err, "js: the job may exist; run the same command again with --id j-1\n")
    var drawn = _with(_client("SubmitJob", _one(lost.copy())))
    var with_drawn = _run(_words("job submit " + String(_BASE)), drawn)
    assert_equal(
        with_drawn.err,
        "js: job id "
        + String(_ID)
        + "\njs: the job may exist; run the same command again with --id "
        + String(_ID)
        + "\n",
    )
    var cancel = _with(_client("CancelJob", _one(lost.copy())))
    var cancelled = _run(_words("job cancel --job-id j-1 " + String(_BASE)), cancel)
    assert_equal(cancelled.status, 9)
    assert_equal(cancelled.err, "js: " + String(_LOST) + "; the call may have taken effect\n")
    var json = _with(_client("CancelJob", _one(lost.copy())))
    var as_json = _run(_words("job cancel --json --job-id j-1 " + String(_BASE)), json)
    assert_equal(
        as_json.err,
        '{"error":"unconfirmed","message":"' + String(_LOST) + '; the call may have taken effect"}\n',
    )


def test_each_kind_of_failure_prints_its_own_line_and_exits_with_its_status() raises:
    """A refusal is exit 3 (`refused: <reason>`), invalid-argument is exit 4
    (`rejected: <reason>`), a call that never reached the server and a refused
    token are exit 1."""
    var not_found = _with(
        _client("GetJob", _one(Reply.failure(JobError.rejected(CODE_NOT_FOUND, "no job j-1"))))
    )
    var refused = _run(_words("job get --job-id j-1 " + String(_BASE)), not_found)
    assert_equal(refused.status, 3)
    assert_equal(refused.out, "")
    assert_equal(refused.err, "js: refused: no job j-1\n")
    var invalid = _with(
        _client("GetJob", _one(Reply.failure(JobError.rejected(CODE_INVALID_ARGUMENT, "job id too long"))))
    )
    var rejected = _run(_words("job get --job-id j-1 " + String(_BASE)), invalid)
    assert_equal(rejected.status, 4)
    assert_equal(rejected.err, "js: rejected: job id too long\n")
    var down = _with(
        _client(
            "GetJob",
            _one(Reply.failure(JobError.unreached("cannot reach http://localhost:7070: nothing listens"))),
        )
    )
    var unreached = _run(_words("job get --job-id j-1 " + String(_BASE)), down)
    assert_equal(unreached.status, 1)
    assert_equal(unreached.err, "js: cannot reach http://localhost:7070: nothing listens\n")
    var denied = _with(_client("GetJob", _one(Reply.failure(JobError.token(CODE_UNAUTHENTICATED)))))
    var token = _run(_words("job get --job-id j-1 " + String(_BASE)), denied)
    assert_equal(token.status, 1)
    assert_equal(token.err, "js: the server refused the token (unauthenticated)\n")
    var json = _with(_client("GetJob", _one(Reply.failure(JobError.rejected(CODE_NOT_FOUND, "no job j-1")))))
    var as_json = _run(_words("job get --json --job-id j-1 " + String(_BASE)), json)
    assert_equal(as_json.err, '{"error":"refused","message":"refused: no job j-1"}\n')


def test_the_failure_of_each_error_of_the_client() raises:
    """`failure_of` and `follow_failure` map the client's errors to the kinds
    the exit statuses name."""
    assert_equal(failure_of(JobError.flag_error("--server", "is required")).exit_status(), 2)
    assert_equal(failure_of(JobError.unreached("x")).exit_status(), 1)
    assert_equal(failure_of(JobError.token(CODE_UNAUTHENTICATED)).exit_status(), 1)
    assert_equal(failure_of(JobError.rejected(CODE_FAILED_PRECONDITION, "r")).exit_status(), 3)
    assert_equal(failure_of(JobError.rejected(CODE_INVALID_ARGUMENT, "r")).exit_status(), 4)
    assert_equal(failure_of(JobError.may_have_acted_error("x")).exit_status(), 9)
    assert_equal(follow_failure(FollowError.call_failed(JobError.rejected(CODE_NOT_FOUND, "no"))).exit_status(), 3)
    var write = follow_failure(FollowError.write_failed("closed"))
    assert_equal(write.exit_status(), 1)
    assert_equal(write.message(), "cannot write the log: closed")


def test_a_reply_that_is_not_the_response_says_the_table_is_stale() raises:
    """Bytes that are not the call's response are a server failure naming the
    message and telling to regenerate the table."""
    var bytes = List[UInt8]()
    bytes.append(0xFF)
    bytes.append(0xFF)
    var services = _with(_client("GetJob", _one(Reply.raw(bytes^))))
    var ran = _run(_words("job get --job-id j-1 " + String(_BASE)), services)
    assert_equal(ran.status, 1)
    assert_true(
        ran.err.startswith(
            "js: the job command table does not match the job service (jobscheduler.v1.GetJobResponse: "
        ),
        ran.err,
    )
    assert_true(ran.err.endswith("); regenerate it with cargo xtask gen-job-surface\n"), ran.err)


def test_an_answer_that_cannot_be_written_is_a_server_failure() raises:
    """A stdout that refuses the write is `cannot write the answer: <why>`,
    exit 1."""
    var services = _with(_client("GetJob", _one(_running())))
    var stderr = MemoryOutput()
    var status = run_with(
        _words("job get --job-id j-1 " + String(_BASE)), MemoryOutput.closed("closed"), stderr.copy(), services
    )
    assert_equal(status, 1)
    assert_equal(stderr.text(), "js: cannot write the answer: closed\n")


def main() raises:
    test_job_get_prints_its_answer_as_text_lines_and_as_one_json_line()
    test_an_answer_with_nothing_set_prints_nothing_as_text_and_braces_as_json()
    test_repeated_flags_and_pairs_become_one_request()
    test_a_one_word_command_and_its_u64_flag()
    test_the_server_and_the_token_file_are_required_in_that_order()
    test_a_flag_the_client_refuses_is_a_usage_failure_naming_it()
    test_a_submit_draws_an_id_prints_it_before_it_sends_and_sends_it()
    test_a_submit_with_its_id_prints_no_id()
    test_an_empty_id_is_refused_before_anything_is_sent()
    test_a_drawn_id_that_cannot_be_drawn_or_printed_stops_the_command()
    test_a_request_file_stands_in_for_the_flags()
    test_the_id_flag_replaces_the_id_of_a_request_and_a_request_without_one_draws_it()
    test_a_request_with_another_flag_is_refused_by_the_parser()
    test_a_request_that_cannot_be_read_or_is_not_the_message_is_refused_by_name()
    test_a_flag_the_message_refuses_names_the_flag()
    test_a_file_flag_reads_its_file_and_a_missing_one_is_refused_by_name()
    test_a_lost_answer_says_whether_the_call_is_safe_to_repeat()
    test_each_kind_of_failure_prints_its_own_line_and_exits_with_its_status()
    test_the_failure_of_each_error_of_the_client()
    test_a_reply_that_is_not_the_response_says_the_table_is_stale()
    test_an_answer_that_cannot_be_written_is_a_server_failure()
