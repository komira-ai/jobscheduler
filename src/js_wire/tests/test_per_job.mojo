# =============================================================================
# test_per_job.mojo: the result, the listing and the acknowledgement of a job
# (per_job.mojo): their wire form, the rules of a result, of a listing and of
# the lists of a heartbeat and a reply.
#
# Ports the result and held parts of crates/js-agent-wire/tests/per_job.rs, the
# held parts of tests/held_memory.rs, the result parts of tests/log_fields.rs
# and the job result of tests/golden.rs.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.check import At
from js_wire.codec import DecodeError, parse_document
from js_wire.error import Rule, ValidationError
from js_wire.limits import MAX_DETAIL_LEN, MAX_HELD, MAX_LOG_STREAM_LEN, MAX_RESULTS
from js_wire.log_sink import LogReport
from js_wire.per_job import HeldJob, JobResult, JobResultAck, check_ids, check_job_acks, check_jobs
from js_wire.refusal import INVALID_HEARTBEAT, INVALID_REPLY, TREE_READ_FAILED
from js_wire.vocab import Ack, HeldState, LogTail, Outcome

comptime ALLOC = "0123456789abcdef0123456789abcdef"


def _long(n: Int) -> String:
    return String("x") * n


def _result() -> JobResult:
    return JobResult(
        "job-1",
        ALLOC,
        Outcome.Failed,
        Optional[Int32](Int32(2)),
        Optional[String](String("make failed")),
        Optional[LogTail](LogTail("out", "err", False)),
        None,
        None,
        None,
        None,
        None,
        False,
    )


def _bare(job: String, outcome: Outcome, code: Optional[Int32]) -> JobResult:
    return JobResult(job, ALLOC, outcome, code, None, None, None, None, None, None, None, False)


def _held() -> HeldJob:
    return HeldJob("job-1", HeldState.ExitedUnacked, Optional[JobResult](_result()), None)


def _running(job: String) -> HeldJob:
    return HeldJob(job, HeldState.Running, None, None)


def _result_error(r: JobResult) -> Optional[ValidationError]:
    try:
        r.validate()
    except e:
        return e
    return None


def _held_error(h: HeldJob) -> Optional[ValidationError]:
    try:
        h.validate()
    except e:
        return e
    return None


def _expect(e: Optional[ValidationError], field: String, rule: Rule, code: String) raises:
    assert_true(Bool(e), field + ": accepted")
    assert_equal(e.value().field, field)
    assert_true(e.value().rule == rule)
    assert_equal(e.value().code, code)


def _jobs_error(jobs: List[HeldJob]) -> Optional[ValidationError]:
    try:
        check_jobs(At("jobs", INVALID_HEARTBEAT), jobs)
    except e:
        return e
    return None


def _ids_error(field: String, ids: List[String]) -> Optional[ValidationError]:
    try:
        check_ids(At("retired_jobs", INVALID_HEARTBEAT), ids)
    except e:
        return e
    return None


def _acks_error(acks: List[JobResultAck]) -> Optional[ValidationError]:
    try:
        check_job_acks(At("reply", INVALID_REPLY), acks)
    except e:
        return e
    return None


def _ids(n: Int) -> List[String]:
    var out = List[String]()
    for i in range(n):
        out.append("j" + String(i))
    return out^


def test_job_messages_have_the_documented_wire_form() raises:
    """A held job with a result writes the exact documented text (members in
    order, absent options and a false flag left out), a listing without a
    result writes id and state alone, an acknowledgement writes its verdict in
    capitals, and each reads back as written. Catches a renamed member, an
    absent option written as null and a lost case of a verdict."""
    var expected = (
        '{"job_id":"job-1","state":"exited_unacked","result":{"job_id":"job-1","allocation_id":"'
        + ALLOC
        + '","outcome":"failed","exit_code":2,"detail":"make failed","log_tail":{"stdout":"out","stderr":"err","truncated":false}}}'
    )
    assert_equal(_held().encode(), expected)
    var back = HeldJob.from_json(parse_document(expected))
    assert_equal(back.encode(), expected)
    assert_equal(_running("job-2").encode(), '{"job_id":"job-2","state":"running"}')
    var ack = JobResultAck("job-1", Ack.Accepted)
    assert_equal(ack.encode(), '{"job_id":"job-1","ack":"ACCEPTED"}')
    assert_equal(JobResultAck.from_json(parse_document(ack.encode())).encode(), ack.encode())


def test_a_job_result_with_input_failure_has_the_wire_form() raises:
    """A result that carries an input failure beside its outcome and exit
    status writes the `input_failure` member, reads back, and a result without
    one writes no such key. Catches a renamed member and one written as null
    when absent."""
    var failed = JobResult(
        "job-1", ALLOC, Outcome.Succeeded, Optional[Int32](Int32(0)), None, None, None, Optional[String](String(TREE_READ_FAILED)), None, None, None, False
    )
    var wire = '{"job_id":"job-1","allocation_id":"' + ALLOC + '","outcome":"succeeded","exit_code":0,"input_failure":"tree-read-failed"}'
    assert_equal(failed.encode(), wire)
    assert_equal(JobResult.from_json(parse_document(wire)).encode(), wire)
    var clean = _bare("job-1", Outcome.Succeeded, Optional[Int32](Int32(0)))
    assert_equal(clean.encode(), '{"job_id":"job-1","allocation_id":"' + ALLOC + '","outcome":"succeeded","exit_code":0}')


def test_a_result_reads_each_member_and_refuses_a_bad_required_one() raises:
    """A result needs a job id, an allocation id and an outcome; a negative or
    oversized exit status, a detail of the wrong type and a log tail that is
    not an object are refused, while an unknown outcome reads as `Unknown` and
    `null` options read as absent. Catches a required member made optional and
    a strict member read leniently."""
    var base = '"job_id":"job-1","allocation_id":"' + ALLOC + '"'
    for text in [
        "{" + base + "}",
        '{"allocation_id":"a","outcome":"failed"}',
        '{"job_id":"a","outcome":"failed"}',
        "{" + base + ',"outcome":"failed","exit_code":2147483648}',
        "{" + base + ',"outcome":"failed","detail":5}',
        "{" + base + ',"outcome":"failed","log_tail":3}',
        "{" + base + ',"outcome":null}',
        "[]",
    ]:
        var refused = False
        try:
            _ = JobResult.from_json(parse_document(text))
        except e:
            refused = True
        assert_true(refused, text)
    var read = JobResult.from_json(
        parse_document("{" + base + ',"outcome":"hibernating","exit_code":-1,"detail":null,"log_tail":null,"input_failure":null}')
    )
    assert_true(read.outcome == Outcome.Unknown)
    assert_equal(read.exit_code.value(), Int32(-1))
    assert_false(Bool(read.detail))
    assert_false(Bool(read.log_tail))
    assert_false(Bool(read.input_failure))
    assert_equal(read.encode(), "{" + base + ',"outcome":"unknown","exit_code":-1}')
    var tail = JobResult.from_json(parse_document("{" + base + ',"outcome":"killed","log_tail":{}}'))
    assert_equal(tail.log_tail.value().stdout, "")
    assert_false(tail.log_tail.value().truncated)


def test_a_job_result_is_held_to_the_rules_of_a_run_result() raises:
    """A result is refused `invalid-heartbeat` under the field of the broken
    part: an empty id, an overlong detail, an overlong log stream on either
    side, an exit status that disagrees with the outcome; a result at every cap
    and a killed one without status pass. Catches a result held to weaker
    rules than a run's."""
    var r = _result()
    r.job_id = String()
    _expect(_result_error(r), "jobs.result.job_id", Rule.Empty, INVALID_HEARTBEAT)
    r = _result()
    r.allocation_id = String()
    _expect(_result_error(r), "jobs.result.allocation_id", Rule.Empty, INVALID_HEARTBEAT)
    r = _result()
    r.detail = Optional[String](_long(MAX_DETAIL_LEN + 1))
    _expect(_result_error(r), "jobs.result.detail", Rule.TooLong, INVALID_HEARTBEAT)
    r = _result()
    r.log_tail = Optional[LogTail](LogTail(_long(MAX_LOG_STREAM_LEN + 1), "", False))
    _expect(_result_error(r), "jobs.result.log_tail.stdout", Rule.TooLong, INVALID_HEARTBEAT)
    r = _result()
    r.log_tail = Optional[LogTail](LogTail("", _long(MAX_LOG_STREAM_LEN + 1), False))
    _expect(_result_error(r), "jobs.result.log_tail.stderr", Rule.TooLong, INVALID_HEARTBEAT)
    r = _result()
    r.outcome = Outcome.Succeeded
    r.exit_code = Optional[Int32](Int32(1))
    _expect(_result_error(r), "jobs.result.exit_code", Rule.Inconsistent, INVALID_HEARTBEAT)
    r = _result()
    r.exit_code = Optional[Int32](Int32(0))
    _expect(_result_error(r), "jobs.result.exit_code", Rule.Inconsistent, INVALID_HEARTBEAT)
    r = _result()
    r.outcome = Outcome.FailedToStart
    r.exit_code = Optional[Int32](Int32(0))
    _expect(_result_error(r), "jobs.result.exit_code", Rule.Inconsistent, INVALID_HEARTBEAT)
    var at_cap = _result()
    at_cap.outcome = Outcome.Succeeded
    at_cap.exit_code = Optional[Int32](Int32(0))
    at_cap.detail = None
    at_cap.log_tail = Optional[LogTail](LogTail(_long(MAX_LOG_STREAM_LEN), _long(MAX_LOG_STREAM_LEN), True))
    assert_false(Bool(_result_error(at_cap)))
    var killed = _result()
    killed.outcome = Outcome.Killed
    killed.exit_code = None
    killed.log_tail = None
    assert_false(Bool(_result_error(killed)))
    assert_false(Bool(_result_error(_bare("j", Outcome.Failed, Optional[Int32](Int32(137))))))
    assert_false(Bool(_result_error(_bare("j", Outcome.Succeeded, Optional[Int32](Int32(0))))))
    assert_false(Bool(_result_error(_bare("j", Outcome.TimedOut, Optional[Int32](Int32(0))))))


def test_a_job_results_input_failure_is_bounded_as_its_detail() raises:
    """An input failure is refused when empty, over the detail cap or holding
    a control character, and any other code, a later agent's included, passes
    beside any outcome and exit status. Catches an input failure that could
    fill a heartbeat or forge a log line, and a refusal of a code not yet
    known."""
    var r = _result()
    r.input_failure = Optional[String](String())
    _expect(_result_error(r), "jobs.result.input_failure", Rule.Empty, INVALID_HEARTBEAT)
    r.input_failure = Optional[String](_long(MAX_DETAIL_LEN + 1))
    _expect(_result_error(r), "jobs.result.input_failure", Rule.TooLong, INVALID_HEARTBEAT)
    r.input_failure = Optional[String](String("tree-read-failed\nforged"))
    _expect(_result_error(r), "jobs.result.input_failure", Rule.BadChars, INVALID_HEARTBEAT)
    for code in [TREE_READ_FAILED, "tree-stalled", "input-unreadable", "host-port-lost", "tree-later", _long(MAX_DETAIL_LEN)]:
        var succeeded = _bare("job-1", Outcome.Succeeded, Optional[Int32](Int32(0)))
        succeeded.input_failure = Optional[String](code)
        assert_false(Bool(_result_error(succeeded)), code)
        var failed = _result()
        failed.input_failure = Optional[String](code)
        assert_false(Bool(_result_error(failed)), code)


def test_an_inconsistent_logs_report_does_not_refuse_the_result() raises:
    """A result whose report drops more than a stream had still validates and
    gives no report; a report that drops all or none of a stream is given
    back, and a result without a report gives none. Catches an inconsistent
    report that refuses the heartbeat or reaches a store."""
    for bad in [LogReport(10, 0, 11, 0), LogReport(0, 5, 0, 6)]:
        var r = _bare("build-42", Outcome.Succeeded, Optional[Int32](Int32(0)))
        r.logs = Optional[LogReport](bad.copy())
        assert_false(Bool(_result_error(r)))
        assert_false(Bool(r.logs_report()))
        var job = HeldJob("build-42", HeldState.ExitedUnacked, Optional[JobResult](r.copy()), None)
        assert_false(Bool(_held_error(job)))
    for good in [LogReport(10, 5, 10, 0), LogReport(0, 0, 0, 0)]:
        var r = _bare("build-42", Outcome.Succeeded, Optional[Int32](Int32(0)))
        r.logs = Optional[LogReport](good.copy())
        assert_equal(r.logs_report().value().encode(), good.encode())
    assert_false(Bool(_bare("build-42", Outcome.Succeeded, None).logs_report()))


def test_a_malformed_logs_report_reads_as_absent() raises:
    """A `logs` member that does not decode (a negative count, a missing
    member, a string, null) reads as absent and keeps the rest of the result.
    Catches a bad report failing the result."""
    var head = '{"job_id":"build-42","allocation_id":"' + ALLOC + '","outcome":"succeeded","exit_code":0,"logs":'
    for bad in [
        '{"stdout_bytes":-1,"stderr_bytes":0,"stdout_dropped":0,"stderr_dropped":0}',
        '{"stdout_bytes":1}',
        '"all of it"',
        "null",
    ]:
        var read = JobResult.from_json(parse_document(head + bad + "}"))
        assert_false(Bool(read.logs), bad)
        assert_equal(read.exit_code.value(), Int32(0))
    var good = JobResult.from_json(parse_document(head + '{"stdout_bytes":2621440,"stderr_bytes":100,"stdout_dropped":0,"stderr_dropped":0}}'))
    assert_equal(good.logs.value().stdout_bytes, 2621440)


def test_a_job_listing_names_each_job_once_and_its_own_result() raises:
    """A listing is refused for a bad id, for a result that names another job
    and for a result broken inside it; two listings of one job are refused
    `Duplicate` under `jobs`; a listing with or without a result passes.
    Catches a listing a server would file under the wrong job."""
    var h = _held()
    h.job_id = "-x"
    _expect(_held_error(h), "jobs.job_id", Rule.BadChars, INVALID_HEARTBEAT)
    h = _held()
    h.result.value().job_id = "job-2"
    _expect(_held_error(h), "jobs.result.job_id", Rule.Inconsistent, INVALID_HEARTBEAT)
    h = _held()
    h.result.value().detail = Optional[String](_long(MAX_DETAIL_LEN + 1))
    _expect(_held_error(h), "jobs.result.detail", Rule.TooLong, INVALID_HEARTBEAT)
    assert_false(Bool(_held_error(_held())))
    assert_false(Bool(_held_error(_running("job-1"))))
    var twice: List[HeldJob] = [_held(), _held()]
    _expect(_jobs_error(twice), "jobs", Rule.Duplicate, INVALID_HEARTBEAT)
    var broken: List[HeldJob] = [_running("a"), HeldJob("b", HeldState.Running, Optional[JobResult](_bare("c", Outcome.Killed, None)), None)]
    _expect(_jobs_error(broken), "jobs.result.job_id", Rule.Inconsistent, INVALID_HEARTBEAT)
    assert_false(Bool(_jobs_error([_running("a"), _held()])))
    assert_false(Bool(_jobs_error(List[HeldJob]())))


def test_an_overlong_job_listing_is_refused() raises:
    """A listing of `MAX_HELD` jobs passes and one more is refused `TooMany`
    under `jobs`; the same for a list of retired ids (under the field it is
    given), and a reply's `job_acks` at `MAX_RESULTS`. Catches a list a peer
    could grow without bound."""
    var jobs = List[HeldJob]()
    for i in range(MAX_HELD):
        jobs.append(_running("j" + String(i)))
    assert_false(Bool(_jobs_error(jobs)))
    jobs.append(_running("extra"))
    _expect(_jobs_error(jobs), "jobs", Rule.TooMany, INVALID_HEARTBEAT)
    assert_false(Bool(_ids_error("retired_jobs", _ids(MAX_HELD))))
    _expect(_ids_error("retired_jobs", _ids(MAX_HELD + 1)), "retired_jobs", Rule.TooMany, INVALID_HEARTBEAT)
    var acks = List[JobResultAck]()
    for i in range(MAX_RESULTS):
        acks.append(JobResultAck("j" + String(i), Ack.Accepted))
    assert_false(Bool(_acks_error(acks)))
    acks.append(JobResultAck("extra", Ack.Accepted))
    _expect(_acks_error(acks), "job_acks", Rule.TooMany, INVALID_REPLY)


def test_retired_ids_and_acks_are_good_and_distinct() raises:
    """A retired id that is empty or repeated is refused under the field given,
    and an ack of a bad or repeated job id is refused under `job_acks`. Catches
    a list that lets a bad or doubled id through."""
    _expect(_ids_error("r", [String()]), "retired_jobs", Rule.Empty, INVALID_HEARTBEAT)
    _expect(_ids_error("r", ["a", "a"]), "retired_jobs", Rule.Duplicate, INVALID_HEARTBEAT)
    assert_false(Bool(_ids_error("r", ["a", "b"])))
    _expect(_acks_error([JobResultAck("-x", Ack.Stale)]), "job_acks", Rule.BadChars, INVALID_REPLY)
    _expect(
        _acks_error([JobResultAck("a", Ack.Stale), JobResultAck("a", Ack.Duplicate)]),
        "job_acks",
        Rule.Duplicate,
        INVALID_REPLY,
    )
    assert_false(Bool(_acks_error([JobResultAck("a", Ack.Stale), JobResultAck("b", Ack.Mismatch)])))


def test_per_job_messages_ignore_what_they_do_not_know() raises:
    """A listing and an acknowledgement ignore a member they do not name, a
    listing with a state this version does not know reads as `Unknown`, an
    unknown verdict reads as `Unknown`, and a member named twice or a missing
    required member is refused. Catches a message a newer peer could break."""
    var held = HeldJob.from_json(parse_document('{"job_id":"j","state":"hibernating","field_from_the_future":1}'))
    assert_true(held.state == HeldState.Unknown)
    var ack = JobResultAck.from_json(parse_document('{"job_id":"j","ack":"LATER","x":[]}'))
    assert_true(ack.ack == Ack.Unknown)
    for text in [
        '{"job_id":"j"}',
        '{"state":"running"}',
        '{"job_id":"j","job_id":"k","state":"running"}',
        '{"job_id":"j","state":"running","result":5}',
        "7",
    ]:
        var refused = False
        try:
            _ = HeldJob.from_json(parse_document(text))
        except e:
            refused = True
        assert_true(refused, text)
    for text in ['{"job_id":"j"}', '{"ack":"STALE"}', '{"job_id":3,"ack":"STALE"}', "[]"]:
        var refused = False
        try:
            _ = JobResultAck.from_json(parse_document(text))
        except e:
            refused = True
        assert_true(refused, text)


def test_a_listing_has_the_exact_wire_form_with_memory() raises:
    """A listing with memory writes `memory_bytes` after the state, one without
    writes no key, and both read back. Catches a renamed key and a null or 0
    sent for a job whose memory is not known."""
    var running = HeldJob("job-1", HeldState.Running, None, Optional[UInt64](UInt64(30) << 30))
    var wire = '{"job_id":"job-1","state":"running","memory_bytes":32212254720}'
    assert_equal(running.encode(), wire)
    assert_equal(HeldJob.from_json(parse_document(wire)).encode(), wire)
    var none = '{"job_id":"job-1","state":"running"}'
    assert_equal(_running("job-1").encode(), none)
    assert_false(Bool(HeldJob.from_json(parse_document(none)).memory_bytes))


def test_a_malformed_memory_reads_as_absent_and_keeps_the_listing() raises:
    """A `memory_bytes` that is not a `u64` (text, negative, a fraction, past
    `u64::MAX`, null, an object) reads as absent and keeps the listing, and 0
    and `u64::MAX` read as sent. Catches a bad figure failing the heartbeat."""
    for bad in ["\"1024\"", "-1", "1.5", "18446744073709551616", "null", '{"bytes":1}']:
        var read = HeldJob.from_json(parse_document('{"job_id":"job-1","state":"running","memory_bytes":' + bad + "}"))
        assert_false(Bool(read.memory_bytes), bad)
        assert_equal(read.job_id, "job-1")
        assert_false(Bool(_held_error(read)), bad)
    var zero = HeldJob.from_json(parse_document('{"job_id":"j","state":"running","memory_bytes":0}'))
    assert_equal(zero.memory_bytes.value(), UInt64(0))
    var top = HeldJob.from_json(parse_document('{"job_id":"j","state":"running","memory_bytes":18446744073709551615}'))
    assert_equal(top.memory_bytes.value(), UInt64.MAX)


def test_the_host_memory_flag_is_additive_and_never_fails_a_result() raises:
    """A result with the flag set writes `"host_memory":true` last and reads
    back; one without writes no key and a result that leaves the key out reads
    as false; a value that is not a boolean (string, number, null, object)
    reads as false and keeps the rest of the result and its acceptance.
    Catches a renamed key, a flag written when false and a malformed flag
    failing the heartbeat."""
    var killed = _bare("job-1", Outcome.Failed, Optional[Int32](Int32(137)))
    killed.host_memory = True
    var wire = '{"job_id":"job-1","allocation_id":"' + ALLOC + '","outcome":"failed","exit_code":137,"host_memory":true}'
    assert_equal(killed.encode(), wire)
    var read = JobResult.from_json(parse_document(wire))
    assert_true(read.host_memory)
    assert_equal(read.encode(), wire)
    assert_false(Bool(_result_error(read)))
    var plain = '{"job_id":"job-1","allocation_id":"' + ALLOC + '","outcome":"failed","exit_code":137}'
    killed.host_memory = False
    assert_equal(killed.encode(), plain)
    assert_false(JobResult.from_json(parse_document(plain)).host_memory)
    for bad in ['"yes"', "1", "null", '{"kind":"host"}', "false"]:
        var text = JobResult.from_json(parse_document(plain[byte=0 : plain.byte_length() - 1] + ',"host_memory":' + bad + "}"))
        assert_false(text.host_memory, bad)
        assert_equal(text.encode(), plain)
        assert_false(Bool(_result_error(text)), bad)


def main() raises:
    test_job_messages_have_the_documented_wire_form()
    test_a_job_result_with_input_failure_has_the_wire_form()
    test_a_result_reads_each_member_and_refuses_a_bad_required_one()
    test_a_job_result_is_held_to_the_rules_of_a_run_result()
    test_a_job_results_input_failure_is_bounded_as_its_detail()
    test_an_inconsistent_logs_report_does_not_refuse_the_result()
    test_a_malformed_logs_report_reads_as_absent()
    test_a_job_listing_names_each_job_once_and_its_own_result()
    test_an_overlong_job_listing_is_refused()
    test_retired_ids_and_acks_are_good_and_distinct()
    test_per_job_messages_ignore_what_they_do_not_know()
    test_a_listing_has_the_exact_wire_form_with_memory()
    test_a_malformed_memory_reads_as_absent_and_keeps_the_listing()
    test_the_host_memory_flag_is_additive_and_never_fails_a_result()
    print("test_per_job: PASS")
