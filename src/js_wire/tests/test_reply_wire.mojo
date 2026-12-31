# =============================================================================
# test_reply_wire.mojo: how a `HeartbeatReply` reads and writes: the exact
# text of each member, what an absent member reads as, the commands that read
# as unknown, the grant that reads as absent, and the size of a full reply.
#
# The port of the reply parts of crates/js-agent-wire/tests/golden.rs
# (heartbeat_reply_wire_form, held_reply_wire_form, exclusive_wire_form,
# taint_cleared_ack_wire_form, host_taint_wire_form), per_job.rs,
# stop_reason.rs, start_classes.rs, log_fields.rs, round_trip.rs, vm_start.rs,
# host_start.rs and rootfs.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.codec import DecodeError
from js_wire.command import Command
from js_wire.limits import (
    MAX_ID_LEN,
    MAX_LOG_BUCKET_LEN,
    MAX_LOG_CREDENTIAL_FIELD,
    MAX_LOG_ENDPOINT_LEN,
    MAX_LOG_REGION_LEN,
    MAX_LOG_SESSION_TOKEN,
    REPLY_BODY_BUDGET,
)
from js_wire.log_sink import LogGrant, LogSink
from js_wire.per_job import JobResultAck
from js_wire.reply import HeartbeatReply
from js_wire.run_result import ResultAck, Taint
from js_wire.start import BookedResources, JobStartSpec
from js_wire.vocab import Ack, StopReason

comptime DIGEST = "sha256:0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
comptime EMPTY = '{"commands":[],"result_acks":[],"taint_ack":false'


def _spec(job: String) -> JobStartSpec:
    var command = List[String]()
    command.append("make")
    return JobStartSpec(
        job,
        "0123456789abcdef0123456789abcdef",
        BookedResources(1000, UInt64(1) << 30),
        60000,
        image=String("ubuntu:24.04@") + DIGEST,
        command=command^,
    )


def _all(*texts: String) -> List[String]:
    var out = List[String]()
    for t in texts:
        out.append(t)
    return out^


def _refused(text: String) -> Bool:
    try:
        _ = HeartbeatReply.decode(text)
    except:
        return True
    return False


def test_heartbeat_reply_wire_form() raises:
    """A reply with a job stop, an unknown command, an acknowledgement and a
    taint acknowledgement is exactly this text, and each verdict has its
    spelling."""
    var body = HeartbeatReply()
    body.commands.append(Command.job_stop("j1"))
    body.commands.append(Command.unknown())
    body.result_acks.append(ResultAck("r1", Ack.Unknown))
    body.taint_ack = True
    assert_equal(
        body.encode(),
        '{"commands":[{"type":"job_stop","job_id":"j1"},{"type":"unknown"}],'
        '"result_acks":[{"run_id":"r1","ack":"UNKNOWN"}],"taint_ack":true}',
    )
    var verdicts = HeartbeatReply()
    verdicts.result_acks.append(ResultAck("a", Ack.Accepted))
    verdicts.result_acks.append(ResultAck("b", Ack.Duplicate))
    verdicts.result_acks.append(ResultAck("c", Ack.Stale))
    verdicts.result_acks.append(ResultAck("d", Ack.Mismatch))
    verdicts.result_acks.append(ResultAck("e", Ack.Unknown))
    assert_equal(
        verdicts.encode(),
        '{"commands":[],"result_acks":['
        '{"run_id":"a","ack":"ACCEPTED"},{"run_id":"b","ack":"DUPLICATE"},{"run_id":"c","ack":"STALE"},'
        '{"run_id":"d","ack":"MISMATCH"},{"run_id":"e","ack":"UNKNOWN"}],"taint_ack":false}',
    )


def test_held_reply_wire_form() raises:
    """A held reply with nothing else to say writes `beat_now`, and a reply
    that was not held leaves it out."""
    assert_equal(HeartbeatReply(beat_now=True).encode(), String(EMPTY) + ',"beat_now":true}')
    assert_equal(HeartbeatReply().encode(), String(EMPTY) + "}")


def test_exclusive_wire_form() raises:
    """A reply with `exclusive` encodes to fixed bytes and reads back; the
    member is left out when none."""
    var body = HeartbeatReply(exclusive=Optional[String]("7-1"))
    assert_equal(body.encode(), String(EMPTY) + ',"exclusive":"7-1"}')
    assert_equal(String(HeartbeatReply.decode(body.encode()).exclusive.value()), "7-1")
    var old = HeartbeatReply.decode('{"commands":[],"result_acks":[],"taint_ack":true}')
    assert_false(Bool(old.exclusive))
    assert_equal(old.encode(), '{"commands":[],"result_acks":[],"taint_ack":true}')


def test_taint_cleared_ack_wire_form() raises:
    """A reply that acknowledges a cleared taint is exactly this text, the
    member is left out when false, and a reply from before it reads it
    false."""
    assert_equal(HeartbeatReply(taint_cleared_ack=True).encode(), String(EMPTY) + ',"taint_cleared_ack":true}')
    assert_equal(HeartbeatReply().encode(), String(EMPTY) + "}")
    var old = HeartbeatReply.decode('{"commands":[],"result_acks":[],"taint_ack":true}')
    assert_true(old.taint_ack and not old.taint_cleared_ack)
    assert_true(HeartbeatReply.decode(String(EMPTY) + ',"taint_cleared_ack":true}').taint_cleared_ack)


def test_host_taint_wire_form() raises:
    """A reply that carries the taint the server holds is exactly this text
    and reads back; a reply from before the field reads it none."""
    var taint = Taint("host-job", Optional[String]("run-1"), None)
    var body = HeartbeatReply(host_taint=Optional[Taint](taint^))
    assert_equal(body.encode(), String(EMPTY) + ',"host_taint":{"reason":"host-job","run_id":"run-1"}}')
    var back = HeartbeatReply.decode(body.encode())
    assert_equal(back.host_taint.value().reason, "host-job")
    assert_equal(back.host_taint.value().run_id.value(), "run-1")
    assert_false(Bool(back.host_taint.value().check))
    assert_equal(back.encode(), body.encode())
    var old = HeartbeatReply.decode('{"commands":[],"result_acks":[],"taint_ack":true}')
    assert_false(Bool(old.host_taint))
    var null_taint = HeartbeatReply.decode('{"host_taint":null}')
    assert_false(Bool(null_taint.host_taint))


def test_per_job_members_wire_form() raises:
    """`job_acks`, `retired_acks` and `unknown_jobs` are written in that
    order after `taint_ack` when set, left out when empty, and read back."""
    var body = HeartbeatReply()
    body.job_acks.append(JobResultAck("job-1", Ack.Accepted))
    body.retired_acks.append("job-0")
    var text = String(EMPTY) + ',"job_acks":[{"job_id":"job-1","ack":"ACCEPTED"}],"retired_acks":["job-0"]}'
    assert_equal(body.encode(), text)
    var back = HeartbeatReply.decode(text)
    assert_equal(len(back.job_acks), 1)
    assert_equal(back.job_acks[0].job_id, "job-1")
    assert_true(back.job_acks[0].ack == Ack.Accepted)
    assert_equal(len(back.retired_acks), 1)
    assert_equal(back.retired_acks[0], "job-0")
    assert_equal(len(back.unknown_jobs), 0)

    var named = HeartbeatReply()
    named.unknown_jobs.append("j4")
    assert_equal(named.encode(), String(EMPTY) + ',"unknown_jobs":["j4"]}')
    assert_equal(HeartbeatReply.decode(named.encode()).unknown_jobs[0], "j4")


def test_a_reply_without_unknown_jobs_names_none_and_writes_none() raises:
    """A reply from a server from before the field names no unknown job, and
    an empty list is left out of the body."""
    var old = HeartbeatReply.decode('{"commands":[]}')
    assert_equal(len(old.unknown_jobs), 0)
    assert_equal(HeartbeatReply().encode().find("unknown_jobs").or_else(-1), -1)


def test_stop_reasons_ride_in_the_reply() raises:
    """Each stop of a reply keeps its reason through a write and a read; a
    stop without one reads none."""
    var body = HeartbeatReply()
    body.commands.append(Command.job_stop("j1", Optional[StopReason](StopReason.Cancelled)))
    body.commands.append(Command.job_stop("j2", Optional[StopReason](StopReason.Replaced)))
    body.commands.append(Command.job_stop("j3"))
    var back = HeartbeatReply.decode(body.encode())
    assert_equal(len(back.commands), 3)
    assert_true(back.commands[0].reason.value() == StopReason.Cancelled)
    assert_true(back.commands[1].reason.value() == StopReason.Replaced)
    assert_false(Bool(back.commands[2].reason))
    assert_equal(back.encode(), body.encode())


def test_an_empty_object_is_an_empty_reply() raises:
    """Every member may be left out: `{}` reads as no commands, no
    acknowledgements and every flag false; unknown members are ignored."""
    var empty = HeartbeatReply.decode("{}")
    assert_equal(len(empty.commands), 0)
    assert_equal(len(empty.result_acks), 0)
    assert_false(empty.taint_ack or empty.taint_cleared_ack or empty.beat_now)
    assert_false(Bool(empty.host_taint) or Bool(empty.exclusive) or Bool(empty.log_grant))
    assert_equal(len(empty.job_acks) + len(empty.retired_acks) + len(empty.unknown_jobs), 0)
    var future = HeartbeatReply.decode('{"from_the_future":{"a":[1]},"taint_ack":true}')
    assert_true(future.taint_ack)


def test_a_member_of_the_wrong_type_is_refused() raises:
    """A body that is not an object, a member of the wrong JSON type, a
    `null` for a member with a default, a commands member that is not an
    array, and a known member given twice are refused."""
    for text in _all(
        "[]",
        "5",
        '{"commands":null}',
        '{"commands":5}',
        '{"commands":{}}',
        '{"result_acks":null}',
        '{"result_acks":[5]}',
        '{"result_acks":[{"run_id":"r"}]}',
        '{"taint_ack":"yes"}',
        '{"taint_ack":null}',
        '{"taint_cleared_ack":1}',
        '{"beat_now":"true"}',
        '{"exclusive":5}',
        '{"host_taint":5}',
        '{"host_taint":{}}',
        '{"job_acks":{}}',
        '{"job_acks":[{"job_id":"j"}]}',
        '{"retired_acks":[1]}',
        '{"unknown_jobs":"j"}',
        '{"taint_ack":true,"taint_ack":false}',
    ):
        assert_true(_refused(text), text)


def test_a_null_exclusive_reads_as_none() raises:
    """`exclusive` and `host_taint` are optional: `null` reads as none."""
    assert_false(Bool(HeartbeatReply.decode('{"exclusive":null}').exclusive))


def test_a_command_that_does_not_decode_reads_as_unknown() raises:
    """A command of a kind this version does not know, a start missing its
    required members, a start of a kind or isolation or principal it cannot
    classify, and a value that is not an object each read as one unknown
    command, and the commands around them still arrive."""
    var base = Command.job_start(_spec("job-1")).encode()
    assert_true(HeartbeatReply.decode(String('{"commands":[') + base + "]}").commands[0].is_job_start())
    var cut = String(base[byte=0 : base.byte_length() - 1])
    var items = List[String]()
    items.append('{"type":"launch","run_id":"r"}')
    items.append('{"type":"job_start","job_id":"j1"}')
    items.append('{"type":"job_stop"}')
    items.append("5")
    items.append("null")
    for member in _all('"kind":"pod"', '"isolation":"privileged"', '"principal":"admin"', '"egress_class":"open"'):
        assert_equal(base.find(String(member[byte = 0 : member.find(":").or_else(-1)])).or_else(-1), -1)
        items.append(cut + "," + member + "}")
    var text = String('{"commands":[')
    for i in range(len(items)):
        text += items[i] + ","
    text += '{"type":"job_stop","job_id":"r"}]}'
    var body = HeartbeatReply.decode(text)
    assert_equal(len(body.commands), len(items) + 1)
    for i in range(len(items)):
        assert_true(body.commands[i].is_unknown(), items[i])
    assert_true(body.commands[len(items)].is_job_stop())
    assert_equal(body.commands[len(items)].job_id, "r")


def test_a_malformed_log_sink_costs_neither_the_start_nor_the_reply() raises:
    """A `log_sink` that does not decode reads as absent: the start is still a
    job start and the stop beside it still arrives."""
    var base = Command.job_start(_spec("build-42")).encode()
    var cut = String(base[byte=0 : base.byte_length() - 1])
    for sink in _all('"nope"', '{"endpoint":"https://store.example"}', "null"):
        var text = String('{"commands":[') + cut + ',"log_sink":' + sink + '},{"type":"job_stop","job_id":"r1"}]}'
        var body = HeartbeatReply.decode(text)
        assert_equal(len(body.commands), 2)
        assert_true(body.commands[0].is_job_start())
        assert_false(Bool(body.commands[0].start.value().log_sink))
        assert_true(body.commands[1].is_job_stop())


def test_a_malformed_log_grant_reads_as_absent() raises:
    """A `log_grant` that does not decode (a wrong type, a missing member, an
    array) or is `null` reads as absent, and the commands beside it stay."""
    for grant in _all('{"access_key_id":1}', '{"access_key_id":"A","secret_access_key":"s"}', "[]", "null"):
        var body = HeartbeatReply.decode(
            String('{"commands":[{"type":"job_stop","job_id":"r1"}],"log_grant":') + grant + "}"
        )
        assert_false(Bool(body.log_grant), grant)
        assert_equal(len(body.commands), 1)
        assert_equal(len(body.validate().commands), 1)


def _grant() -> LogGrant:
    return LogGrant("testkeyid-0001", "test-secret/+=value", Optional[String]("test-token/+=value"), 1800000000000)


def test_a_log_grant_round_trips_in_a_reply() raises:
    """A grant is written after `unknown_jobs` with its members in order, the
    token left out when none, and reads back to the same text."""
    var body = HeartbeatReply(log_grant=Optional[LogGrant](_grant()))
    var text = (
        EMPTY
        + ',"log_grant":{"access_key_id":"testkeyid-0001","secret_access_key":"test-secret/+=value",'
        '"session_token":"test-token/+=value","expires_at_ms":1800000000000}}'
    )
    assert_equal(body.encode(), text)
    assert_equal(HeartbeatReply.decode(text).encode(), text)
    var tokenless = _grant()
    tokenless.session_token = None
    var plain = HeartbeatReply(log_grant=Optional[LogGrant](tokenless^))
    assert_equal(plain.encode().find("session_token").or_else(-1), -1)
    assert_equal(HeartbeatReply.decode(plain.encode()).encode(), plain.encode())


def test_a_reply_is_a_whole_document() raises:
    """Bytes after the body are refused and white space after it is not; a
    reply cut anywhere is refused."""
    assert_true(_refused(HeartbeatReply().encode() + HeartbeatReply().encode()))
    assert_true(_refused(HeartbeatReply().encode() + "x"))
    assert_equal(HeartbeatReply.decode(HeartbeatReply().encode() + " \n\t").encode(), HeartbeatReply().encode())
    var body = HeartbeatReply(exclusive=Optional[String]("7-1"))
    body.commands.append(Command.job_stop("r1"))
    body.result_acks.append(ResultAck("r1", Ack.Accepted))
    var text = body.encode()
    for cut in range(text.byte_length()):
        assert_true(_refused(String(text[byte=0:cut])), String(cut))
    assert_false(_refused(text))


def _wide(i: Int) -> String:
    var digits = String(i)
    return String("0") * (MAX_ID_LEN - digits.byte_length()) + digits


def _maximal_sink(job: String) -> LogSink:
    return LogSink(
        String("https://") + String("e") * (MAX_LOG_ENDPOINT_LEN - 8),
        String("r") * MAX_LOG_REGION_LEN,
        String("b") * MAX_LOG_BUCKET_LEN,
        String("p") * 512 + "/" + job + "/",
        False,
    )


def _busy_reply() raises -> HeartbeatReply:
    var body = HeartbeatReply()
    for i in range(8):
        var digits = String(i)
        var job = String("0") * (63 - digits.byte_length()) + digits
        var spec = _spec(job)
        spec.log_sink = Optional[LogSink](_maximal_sink(job))
        body.commands.append(Command.job_start(spec^))
    for i in range(96):
        body.commands.append(Command.job_stop(_wide(i)))
    for i in range(100, 196):
        body.commands.append(Command.job_stop(_wide(i)))
    for i in range(96):
        body.result_acks.append(ResultAck(_wide(i), Ack.Accepted))
    body.taint_ack = True
    for i in range(200, 296):
        body.job_acks.append(JobResultAck(_wide(i), Ack.Accepted))
    for i in range(300, 396):
        body.retired_acks.append(_wide(i))
    for i in range(400, 496):
        body.unknown_jobs.append(_wide(i))
    body.beat_now = True
    return body^


def test_a_reply_with_a_maximum_credential_fits_the_reply_bound() raises:
    """A grant at every cap adds exactly 4,464 bytes of JSON to a reply and a
    sink at every cap exactly 1,298 to a start, and a busy reply with such a
    grant, every command valid, stays within a quarter of
    `REPLY_BODY_BUDGET`."""
    var busy = _busy_reply()
    var check = busy.validate()
    assert_equal(len(check.refused), 0)
    assert_equal(len(check.commands), 8 + 96 + 96)
    var busy_len = busy.encode().byte_length()
    busy.log_grant = Optional[LogGrant](
        LogGrant(
            String("A") * MAX_LOG_CREDENTIAL_FIELD,
            String("s") * MAX_LOG_CREDENTIAL_FIELD,
            Optional[String](String("t") * MAX_LOG_SESSION_TOKEN),
            UInt64.MAX,
        )
    )
    assert_true(not Bool(busy.validate().log_grant))
    var maximal_len = busy.encode().byte_length()
    assert_equal(maximal_len - busy_len, 4464)
    assert_true(maximal_len * 4 <= REPLY_BODY_BUDGET)
    assert_equal(REPLY_BODY_BUDGET, 1048576)

    var job = String("j") * 63
    var bare = _spec(job)
    var with_sink = _spec(job)
    with_sink.log_sink = Optional[LogSink](_maximal_sink(job))
    assert_equal(with_sink.encode().byte_length() - bare.encode().byte_length(), 1298)


def main() raises:
    test_heartbeat_reply_wire_form()
    test_held_reply_wire_form()
    test_exclusive_wire_form()
    test_taint_cleared_ack_wire_form()
    test_host_taint_wire_form()
    test_per_job_members_wire_form()
    test_a_reply_without_unknown_jobs_names_none_and_writes_none()
    test_stop_reasons_ride_in_the_reply()
    test_an_empty_object_is_an_empty_reply()
    test_a_member_of_the_wrong_type_is_refused()
    test_a_null_exclusive_reads_as_none()
    test_a_command_that_does_not_decode_reads_as_unknown()
    test_a_malformed_log_sink_costs_neither_the_start_nor_the_reply()
    test_a_malformed_log_grant_reads_as_absent()
    test_a_log_grant_round_trips_in_a_reply()
    test_a_reply_is_a_whole_document()
    test_a_reply_with_a_maximum_credential_fits_the_reply_bound()
    print("test_reply_wire: PASS")
