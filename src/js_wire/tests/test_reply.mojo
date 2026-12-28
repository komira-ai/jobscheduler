# =============================================================================
# test_reply.mojo: `HeartbeatReply.validate`: a reply is checked command by
# command, and every other part of it has a verdict of its own.
#
# The port of crates/js-agent-wire/tests/reply.rs and the validate parts of
# tests/log_fields.rs, tests/per_job.rs, tests/stop_reason.rs and
# tests/golden.rs (reply_is_valid), plus a case for every branch of
# reply.mojo's checks.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_wire.command import Command
from js_wire.error import Rule, ValidationError
from js_wire.limits import (
    MAX_COMMANDS,
    MAX_HELD,
    MAX_ID_LEN,
    MAX_IMAGE_LEN,
    MAX_LOG_CREDENTIAL_FIELD,
    MAX_LOG_SESSION_TOKEN,
    MAX_RESULTS,
    MAX_TAINT_TEXT_LEN,
)
from js_wire.log_sink import LogGrant
from js_wire.per_job import JobResultAck
from js_wire.refusal import INVALID_IMAGE, INVALID_LOG_CREDENTIAL, INVALID_REPLY
from js_wire.reply import HeartbeatReply, ReplyCheck
from js_wire.run_result import ResultAck, Taint
from js_wire.start import BookedResources, JobStartSpec
from js_wire.vocab import Ack, StopReason

comptime DIGEST = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"


def _gpus(*indices: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in indices:
        out.append(i)
    return out^


def _spec(job: String, var gpus: List[UInt32]) -> JobStartSpec:
    var command = List[String]()
    command.append("make")
    command.append("all")
    return JobStartSpec(
        job,
        "0123456789abcdef0123456789abcdef",
        BookedResources(2000, UInt64(1) << 30, None, gpus^),
        60000,
        image=String("ubuntu:24.04@") + DIGEST,
        command=command^,
    )


def _start(job: String, var gpus: List[UInt32]) -> Command:
    return Command.job_start(_spec(job, gpus^))


def _stop(job: String) -> Command:
    return Command.job_stop(job)


def _reply1(var a: Command) -> HeartbeatReply:
    var commands = List[Command]()
    commands.append(a^)
    return HeartbeatReply(commands^)


def _reply2(var a: Command, var b: Command) -> HeartbeatReply:
    var commands = List[Command]()
    commands.append(a^)
    commands.append(b^)
    return HeartbeatReply(commands^)


def _stop_reply() -> HeartbeatReply:
    return _reply1(_stop("r1"))


def _passed(check: ReplyCheck, *want: Int) -> Bool:
    if len(check.commands) != len(want):
        return False
    for i in range(len(want)):
        if check.commands[i] != want[i]:
            return False
    return True


def _expect(e: Optional[ValidationError], field: String, rule: Rule, code: String) raises:
    assert_true(Bool(e))
    var err = e.value()
    assert_equal(String(err.field), field)
    assert_true(err.rule == rule)
    assert_equal(String(err.code), code)


def _refused_error(check: ReplyCheck, index: Int) raises -> ValidationError:
    for r in check.refused:
        if r.index == index:
            return r.error
    raise Error("the command was refused")


def _ack(run: String) -> ResultAck:
    return ResultAck(run, Ack.Stale)


def _job_ack(job: String) -> JobResultAck:
    return JobResultAck(job, Ack.Accepted)


def _no_other_verdict(check: ReplyCheck) raises:
    assert_true(not Bool(check.acks))
    assert_true(not Bool(check.exclusive))
    assert_true(not Bool(check.job_acks))
    assert_true(not Bool(check.retired_acks))
    assert_true(not Bool(check.unknown_jobs))
    assert_true(not Bool(check.log_grant))
    assert_true(not Bool(check.host_taint))


def test_a_refused_start_does_not_cost_the_stop_beside_it() raises:
    """A stop beside a start whose image is over the cap keeps the stop: the
    start is refused by index and code, and the stop is among the commands the
    agent acts on."""
    var over = _spec("job-1", _gpus(0))
    over.image = String("a") * (MAX_IMAGE_LEN + 1)
    var body = _reply2(_stop("r1"), Command.job_start(over^))
    var check = body.validate()
    assert_true(_passed(check, 0))
    assert_equal(len(check.refused), 1)
    assert_equal(check.refused[0].index, 1)
    var e = check.refused[0].error
    assert_equal(String(e.field), "image")
    assert_true(e.rule == Rule.TooLong)
    assert_equal(String(e.code), INVALID_IMAGE)
    assert_true(not Bool(check.acks))


def test_a_newer_servers_raised_cap_does_not_cost_the_stop() raises:
    """The raw JSON a newer server sends, with an image over this version's
    cap between two stops: the start is refused and the two stops stay."""
    var start = _start("job-1", _gpus(0)).encode()
    var image = String("ubuntu:24.04@") + DIGEST
    var long_image = String("a") * (MAX_IMAGE_LEN + 1) + "/x"
    var text = (
        String('{"commands":[{"type":"job_stop","job_id":"r1"},')
        + start.replace(image, long_image)
        + ',{"type":"job_stop","job_id":"r2"}]}'
    )
    var body = HeartbeatReply.decode(text)
    var check = body.validate()
    assert_true(_passed(check, 0, 2))
    assert_equal(len(check.refused), 1)
    assert_equal(check.refused[0].index, 1)
    assert_equal(String(check.refused[0].error.code), INVALID_IMAGE)


def test_each_command_is_judged_alone() raises:
    """Every refused command is named by its own index and code, valid ones
    keep their order, and an unknown command passes."""
    var commands = List[Command]()
    commands.append(_stop("../x"))
    commands.append(Command.unknown())
    commands.append(_stop("r2"))
    commands.append(_stop(""))
    commands.append(_start("s1", _gpus(0)))
    var check = HeartbeatReply(commands^).validate()
    assert_true(_passed(check, 1, 2, 4))
    assert_equal(len(check.refused), 2)
    assert_equal(check.refused[0].index, 0)
    assert_equal(check.refused[1].index, 3)
    var first = _refused_error(check, 0)
    assert_equal(String(first.field), "job_id")
    assert_true(first.rule == Rule.BadChars)
    assert_equal(String(first.code), INVALID_REPLY)
    var second = _refused_error(check, 3)
    assert_equal(String(second.field), "job_id")
    assert_true(second.rule == Rule.Empty)
    assert_equal(String(second.code), INVALID_REPLY)


def test_commands_past_the_cap_are_refused_and_the_rest_are_read() raises:
    """The first `MAX_COMMANDS` commands are read, so a stop at the head of a
    longer reply is acted on; each command from the cap on is refused by index
    as `commands` / `TooMany`; a reply of exactly the cap passes whole."""
    var commands = List[Command]()
    commands.append(_stop("a"))
    commands.append(_stop("b"))
    for _ in range(MAX_COMMANDS):
        commands.append(Command.unknown())
    var check = HeartbeatReply(commands^).validate()
    assert_equal(len(check.commands), MAX_COMMANDS)
    assert_equal(check.commands[0], 0)
    assert_equal(check.commands[1], 1)
    assert_equal(check.commands[MAX_COMMANDS - 1], MAX_COMMANDS - 1)
    assert_equal(len(check.refused), 2)
    assert_equal(check.refused[0].index, MAX_COMMANDS)
    assert_equal(check.refused[1].index, MAX_COMMANDS + 1)
    var e = _refused_error(check, MAX_COMMANDS)
    assert_equal(String(e.field), "commands")
    assert_true(e.rule == Rule.TooMany)
    assert_equal(String(e.code), INVALID_REPLY)
    var at_cap = List[Command]()
    for _ in range(MAX_COMMANDS):
        at_cap.append(Command.unknown())
    assert_equal(len(HeartbeatReply(at_cap^).validate().commands), MAX_COMMANDS)
    assert_equal(len(HeartbeatReply().validate().refused), 0)


def test_starts_in_one_reply_do_not_overlap() raises:
    """A second start naming a job id or a GPU an earlier accepted start
    names is refused (the later one, by index); the first stays; a start
    refused for another reason names nothing, so it blocks nobody."""
    var same_run = List[Command]()
    same_run.append(_start("a", _gpus(0)))
    same_run.append(_stop("a"))
    same_run.append(_start("a", _gpus(1)))
    var check = HeartbeatReply(same_run^).validate()
    assert_true(_passed(check, 0, 1))
    var e = _refused_error(check, 2)
    assert_equal(String(e.field), "commands")
    assert_true(e.rule == Rule.Duplicate)
    assert_equal(String(e.code), INVALID_REPLY)

    var same_gpu = _reply2(_start("a", _gpus(0, 1)), _start("b", _gpus(1)))
    var check2 = same_gpu.validate()
    assert_true(_passed(check2, 0))
    assert_equal(len(check2.refused), 1)
    assert_equal(check2.refused[0].index, 1)
    assert_true(check2.refused[0].error.rule == Rule.Duplicate)

    var bad = _spec("a", _gpus(0))
    bad.image = "--x"
    var freed = _reply2(Command.job_start(bad^), _start("b", _gpus(0)))
    var check3 = freed.validate()
    assert_true(_passed(check3, 1))
    assert_equal(len(check3.refused), 1)
    assert_equal(check3.refused[0].index, 0)
    assert_equal(String(check3.refused[0].error.code), INVALID_IMAGE)

    var apart = _reply2(_start("a", _gpus(0)), _start("b", _gpus(1)))
    assert_equal(len(apart.validate().commands), 2)


def test_a_start_that_takes_a_job_id_or_a_gpu_twice_is_refused_by_either() raises:
    """The same job id on other devices, and the same device under other job
    ids, are each a duplicate; the same job id with no device is a duplicate
    too."""
    var by_job = _reply2(_start("j1", _gpus()), _start("j1", _gpus()))
    assert_true(_passed(by_job.validate(), 0))
    var by_gpu = _reply2(_start("j1", _gpus(3)), _start("j2", _gpus(3)))
    assert_true(_passed(by_gpu.validate(), 0))
    var neither = _reply2(_start("j1", _gpus()), _start("j2", _gpus()))
    assert_true(_passed(neither.validate(), 0, 1))


def _acks_reply(var acks: List[ResultAck]) -> HeartbeatReply:
    var body = _stop_reply()
    body.result_acks = acks^
    return body^


def test_bad_acknowledgements_do_not_cost_the_commands() raises:
    """Acknowledgements over the cap, with a bad run id or repeating a run,
    make `acks` an error while the commands still come through; the cap
    passes."""
    var many = List[ResultAck]()
    for _ in range(MAX_RESULTS + 1):
        many.append(_ack("r"))
    var check = _acks_reply(many^).validate()
    assert_true(_passed(check, 0))
    _expect(check.acks, "result_acks", Rule.TooMany, INVALID_REPLY)

    var bad = List[ResultAck]()
    bad.append(_ack("a b"))
    var check2 = _acks_reply(bad^).validate()
    assert_true(_passed(check2, 0))
    _expect(check2.acks, "result_acks.run_id", Rule.BadChars, INVALID_REPLY)

    var twice = List[ResultAck]()
    twice.append(_ack("a"))
    twice.append(_ack("a"))
    var check3 = _acks_reply(twice^).validate()
    assert_true(_passed(check3, 0))
    _expect(check3.acks, "result_acks", Rule.Duplicate, INVALID_REPLY)

    var at_cap = List[ResultAck]()
    for i in range(MAX_RESULTS):
        at_cap.append(_ack(String("r") + String(i)))
    assert_true(not Bool(_acks_reply(at_cap^).validate().acks))


def test_a_single_acknowledgement_is_checked() raises:
    """A good run id passes and an empty or path-like one is refused with the
    reply code."""
    _ack("r").validate()
    var empty = False
    try:
        _ack("").validate()
    except e:
        empty = True
        assert_equal(String(e.field), "result_acks.run_id")
        assert_true(e.rule == Rule.Empty)
        assert_equal(String(e.code), INVALID_REPLY)
    assert_true(empty)
    var path = False
    try:
        _ack("../x").validate()
    except e:
        path = True
        assert_equal(String(e.field), "result_acks.run_id")
        assert_true(e.rule == Rule.BadChars)
    assert_true(path)


def _exclusive_reply(id: Optional[String]) -> HeartbeatReply:
    var body = _stop_reply()
    body.exclusive = id.copy()
    return body^


def test_reply_exclusive_lease_id_is_checked() raises:
    """A good lease id, one at the cap and none pass; an empty, path-like or
    over-long one fails `exclusive` and leaves the commands and
    acknowledgements alone."""
    assert_true(not Bool(_exclusive_reply(None).validate().exclusive))
    assert_true(not Bool(_exclusive_reply(String("1-1")).validate().exclusive))
    assert_true(not Bool(_exclusive_reply(String("a") * MAX_ID_LEN).validate().exclusive))
    var check = _exclusive_reply(String("")).validate()
    assert_true(_passed(check, 0))
    assert_true(not Bool(check.acks))
    _expect(check.exclusive, "exclusive", Rule.Empty, INVALID_REPLY)
    _expect(_exclusive_reply(String("../x")).validate().exclusive, "exclusive", Rule.BadChars, INVALID_REPLY)
    _expect(
        _exclusive_reply(String("a") * (MAX_ID_LEN + 1)).validate().exclusive, "exclusive", Rule.TooLong, INVALID_REPLY
    )


def _taint_of(reason: String) -> Taint:
    return Taint(reason, Optional[String](String("a") * MAX_ID_LEN), Optional[String](String("a") * MAX_TAINT_TEXT_LEN))


def _taint() -> Taint:
    return _taint_of(String("a") * MAX_TAINT_TEXT_LEN)


def _taint_reply(var taint: Optional[Taint]) -> HeartbeatReply:
    var body = _stop_reply()
    body.host_taint = taint^
    body.taint_ack = True
    return body^


def test_reply_host_taint_is_checked() raises:
    """None and a good taint (reason, run id and check at their caps) pass; an
    empty reason, a reason over the cap, a path-like run id and a check with a
    control character fail `host_taint` under the reply code, and leave the
    commands and acknowledgements alone."""
    assert_true(not Bool(_taint_reply(None).validate().host_taint))
    assert_true(not Bool(_taint_reply(_taint()).validate().host_taint))

    var empty = _taint_reply(_taint_of(String("")))
    var check = empty.validate()
    assert_true(_passed(check, 0))
    assert_true(not Bool(check.acks))
    _expect(check.host_taint, "taint.reason", Rule.Empty, INVALID_REPLY)

    var long = _taint_reply(_taint_of(String("a") * (MAX_TAINT_TEXT_LEN + 1)))
    _expect(long.validate().host_taint, "taint.reason", Rule.TooLong, INVALID_REPLY)

    var path = _taint()
    path.run_id = Optional[String]("../x")
    _expect(_taint_reply(path^).validate().host_taint, "taint.run_id", Rule.BadChars, INVALID_REPLY)

    var control = _taint()
    control.check = Optional[String]("a\nb")
    _expect(_taint_reply(control^).validate().host_taint, "taint.check", Rule.BadChars, INVALID_REPLY)


def _grant() -> LogGrant:
    return LogGrant("testkeyid-0001", "test-secret/+=value", Optional[String]("test-token/+=value"), 1800000000000)


def _grant_reply(var grant: Optional[LogGrant]) -> HeartbeatReply:
    return HeartbeatReply(log_grant=grant^)


def test_a_log_grant_is_checked_under_its_own_code() raises:
    """None, a good grant, a tokenless one and one at every cap pass; an
    empty, over-long or non-printable field and a zero expiry fail `log_grant`
    under `invalid-log-credential` naming the field."""
    assert_true(not Bool(HeartbeatReply().validate().log_grant))
    assert_true(not Bool(_grant_reply(_grant()).validate().log_grant))
    var tokenless = _grant()
    tokenless.session_token = None
    assert_true(not Bool(_grant_reply(tokenless^).validate().log_grant))
    var maximal = LogGrant(
        String("A") * MAX_LOG_CREDENTIAL_FIELD,
        String("k") * MAX_LOG_CREDENTIAL_FIELD,
        Optional[String](String("t") * MAX_LOG_SESSION_TOKEN),
        UInt64.MAX,
    )
    assert_true(not Bool(_grant_reply(maximal^).validate().log_grant))

    var key_long = _grant()
    key_long.access_key_id = String("A") * (MAX_LOG_CREDENTIAL_FIELD + 1)
    _expect(
        _grant_reply(key_long^).validate().log_grant,
        "log_grant.access_key_id",
        Rule.TooLong,
        INVALID_LOG_CREDENTIAL,
    )
    var secret_empty = _grant()
    secret_empty.secret_access_key = String()
    _expect(
        _grant_reply(secret_empty^).validate().log_grant,
        "log_grant.secret_access_key",
        Rule.Empty,
        INVALID_LOG_CREDENTIAL,
    )
    var token_space = _grant()
    token_space.session_token = Optional[String]("a b")
    _expect(
        _grant_reply(token_space^).validate().log_grant,
        "log_grant.session_token",
        Rule.BadChars,
        INVALID_LOG_CREDENTIAL,
    )
    var token_long = _grant()
    token_long.session_token = Optional[String](String("t") * (MAX_LOG_SESSION_TOKEN + 1))
    _expect(
        _grant_reply(token_long^).validate().log_grant,
        "log_grant.session_token",
        Rule.TooLong,
        INVALID_LOG_CREDENTIAL,
    )
    var expired = _grant()
    expired.expires_at_ms = 0
    _expect(
        _grant_reply(expired^).validate().log_grant,
        "log_grant.expires_at_ms",
        Rule.OutOfRange,
        INVALID_LOG_CREDENTIAL,
    )


def test_a_bad_log_grant_costs_neither_the_commands_nor_the_acks() raises:
    """A grant with an empty secret fails alone: the stop, the result
    acknowledgement and the job acknowledgement beside it pass."""
    var bad = _grant()
    bad.secret_access_key = String()
    var body = _stop_reply()
    body.result_acks.append(ResultAck("r2", Ack.Accepted))
    body.job_acks.append(_job_ack("build-41"))
    body.log_grant = Optional[LogGrant](bad^)
    var check = body.validate()
    assert_true(_passed(check, 0))
    assert_equal(len(check.refused), 0)
    assert_true(not Bool(check.acks))
    assert_true(not Bool(check.job_acks))
    _expect(check.log_grant, "log_grant.secret_access_key", Rule.Empty, INVALID_LOG_CREDENTIAL)


def _ids(n: Int, prefix: String = "j") -> List[String]:
    var out = List[String]()
    for i in range(n):
        out.append(prefix + String(i))
    return out^


def test_job_acks_and_retired_acks_are_bounded() raises:
    """`job_acks` and `retired_acks` at their caps pass; one over fails each
    with `TooMany` under its own field, and the stop beside them stays."""
    var fine = _stop_reply()
    for i in range(MAX_RESULTS):
        fine.job_acks.append(_job_ack(String("j") + String(i)))
    fine.retired_acks = _ids(MAX_HELD)
    var check = fine.validate()
    assert_true(not Bool(check.job_acks))
    assert_true(not Bool(check.retired_acks))

    var long = _stop_reply()
    for i in range(MAX_RESULTS + 1):
        long.job_acks.append(_job_ack(String("j") + String(i)))
    long.retired_acks = _ids(MAX_HELD + 1)
    var check2 = long.validate()
    _expect(check2.job_acks, "job_acks", Rule.TooMany, INVALID_REPLY)
    _expect(check2.retired_acks, "retired_acks", Rule.TooMany, INVALID_REPLY)
    assert_true(_passed(check2, 0))


def test_a_reply_names_each_job_ack_and_each_retired_ack_once() raises:
    """A repeated job acknowledgement, a bad retired id and an empty job
    acknowledgement id are refused without costing a command."""
    var body = _reply1(_start("j1", _gpus()))
    body.job_acks.append(JobResultAck("j1", Ack.Accepted))
    body.job_acks.append(JobResultAck("j1", Ack.Stale))
    body.retired_acks.append("-x")
    var check = body.validate()
    _expect(check.job_acks, "job_acks", Rule.Duplicate, INVALID_REPLY)
    _expect(check.retired_acks, "retired_acks", Rule.BadChars, INVALID_REPLY)
    assert_equal(len(check.commands), 1)

    var bad_id = HeartbeatReply()
    bad_id.job_acks.append(_job_ack(""))
    _expect(bad_id.validate().job_acks, "job_acks", Rule.Empty, INVALID_REPLY)


def _unknown_reply(var unknown: List[String]) -> HeartbeatReply:
    var body = _reply1(Command.job_stop("j1", Optional[StopReason](StopReason.Ended)))
    body.unknown_jobs = unknown^
    return body^


def test_a_bad_unknown_jobs_list_is_refused_alone() raises:
    """A bad id, an id twice and more than `MAX_HELD` ids each fail
    `unknown_jobs` alone, and the stop beside it still passes; a good list
    passes."""
    var bad = List[String]()
    bad.append("-x")
    var check = _unknown_reply(bad^).validate()
    _expect(check.unknown_jobs, "unknown_jobs", Rule.BadChars, INVALID_REPLY)
    assert_equal(len(check.commands), 1)
    assert_equal(len(check.refused), 0)

    var twice = List[String]()
    twice.append("j2")
    twice.append("j2")
    _expect(_unknown_reply(twice^).validate().unknown_jobs, "unknown_jobs", Rule.Duplicate, INVALID_REPLY)
    _expect(_unknown_reply(_ids(MAX_HELD + 1)).validate().unknown_jobs, "unknown_jobs", Rule.TooMany, INVALID_REPLY)

    var good = List[String]()
    good.append("j2")
    good.append("j3")
    assert_true(not Bool(_unknown_reply(good^).validate().unknown_jobs))


def test_a_default_reply_is_valid_and_every_part_is_accepted() raises:
    """A reply with nothing in it, and one with every part good, have no
    refusal and no verdict (the shared `reply_is_valid` of the golden
    tests)."""
    var empty = HeartbeatReply().validate()
    assert_equal(len(empty.commands), 0)
    assert_equal(len(empty.refused), 0)
    _no_other_verdict(empty)

    var body = _reply2(_start("j1", _gpus(0)), _stop("j2"))
    body.commands.append(Command.unknown())
    body.result_acks.append(_ack("r1"))
    body.exclusive = Optional[String]("7-1")
    body.job_acks.append(_job_ack("j1"))
    body.retired_acks.append("j0")
    body.unknown_jobs.append("j8")
    body.host_taint = Optional[Taint](_taint())
    body.log_grant = Optional[LogGrant](_grant())
    var check = body.validate()
    assert_true(_passed(check, 0, 1, 2))
    assert_equal(len(check.refused), 0)
    _no_other_verdict(check)


def main() raises:
    test_a_refused_start_does_not_cost_the_stop_beside_it()
    test_a_newer_servers_raised_cap_does_not_cost_the_stop()
    test_each_command_is_judged_alone()
    test_commands_past_the_cap_are_refused_and_the_rest_are_read()
    test_starts_in_one_reply_do_not_overlap()
    test_a_start_that_takes_a_job_id_or_a_gpu_twice_is_refused_by_either()
    test_bad_acknowledgements_do_not_cost_the_commands()
    test_a_single_acknowledgement_is_checked()
    test_reply_exclusive_lease_id_is_checked()
    test_reply_host_taint_is_checked()
    test_a_log_grant_is_checked_under_its_own_code()
    test_a_bad_log_grant_costs_neither_the_commands_nor_the_acks()
    test_job_acks_and_retired_acks_are_bounded()
    test_a_reply_names_each_job_ack_and_each_retired_ack_once()
    test_a_bad_unknown_jobs_list_is_refused_alone()
    test_a_default_reply_is_valid_and_every_part_is_accepted()
    print("test_reply: PASS")
