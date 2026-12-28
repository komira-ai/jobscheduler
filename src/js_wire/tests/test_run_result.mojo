# =============================================================================
# test_run_result.mojo: the run result, taint, refusal reason, exclusive
# refusal and result acknowledgement (run_result.mojo): their wire forms, how
# each reads defaults, unknown members and wrong kinds, and each refusal of
# their checks.
#
# Ports the Rust cases of crates/js-agent-wire/tests/hostile_heartbeat.rs
# (results, taint and refusal detail bounds, the cut on decode),
# tests/decode.rs (refusal codes), tests/golden.rs (the member types' wire
# forms), tests/log_tail.rs, tests/round_trip.rs (an unknown outcome and ack)
# and tests/reply.rs (a result ack's run id).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_wire.check import At
from js_wire.codec import DecodeError, parse_document, text_of
from js_wire.error import Rule, ValidationError
from js_wire.limits import MAX_DETAIL_LEN, MAX_ID_LEN, MAX_LOG_STREAM_LEN, MAX_REFUSAL_DETAIL, MAX_TAINT_TEXT_LEN
from js_wire.refusal import INVALID_HEARTBEAT, INVALID_REPLY
from js_wire.run_result import ExclusiveRefusal, RefusalReason, ResultAck, RunResult, Taint, cut_detail
from js_wire.vocab import Ack, LogTail, Outcome


def _long(n: Int) -> String:
    var s = String()
    for _ in range(n):
        s += "a"
    return s


def _result() -> RunResult:
    return RunResult("run-1", "1-1", Outcome.Failed, Int32(2), None, None)


def _written_result(r: RunResult) -> String:
    var buf = List[UInt8]()
    r.write_json(buf)
    return text_of(buf)


def _written_taint(t: Taint) -> String:
    var buf = List[UInt8]()
    t.write_json(buf)
    return text_of(buf)


def _written_refusal(r: ExclusiveRefusal) -> String:
    var buf = List[UInt8]()
    r.write_json(buf)
    return text_of(buf)


def _written_ack(a: ResultAck) -> String:
    var buf = List[UInt8]()
    a.write_json(buf)
    return text_of(buf)


def _written_reason(r: RefusalReason) -> String:
    var buf = List[UInt8]()
    r.write_json(buf)
    return text_of(buf)


def _result_rule(r: RunResult, field: String) raises -> Rule:
    var got = False
    var rule = Rule.Empty
    try:
        r.validate()
    except e:
        got = True
        rule = e.rule
        assert_equal(e.field, field)
        assert_equal(e.code, INVALID_HEARTBEAT)
    assert_true(got)
    return rule


def _taint_rule(t: Taint, field: String) raises -> Rule:
    var got = False
    var rule = Rule.Empty
    try:
        t.validate()
    except e:
        got = True
        rule = e.rule
        assert_equal(e.field, field)
        assert_equal(e.code, INVALID_HEARTBEAT)
    assert_true(got)
    return rule


def _refusal_rule(lease: String, detail: String, field: String) raises -> Rule:
    var got = False
    var rule = Rule.Empty
    try:
        ExclusiveRefusal(lease, RefusalReason.NotQuiet, detail).validate()
    except e:
        got = True
        rule = e.rule
        assert_equal(e.field, field)
        assert_equal(e.code, INVALID_HEARTBEAT)
    assert_true(got)
    return rule


def _refusal_ok(lease: String, detail: String) raises:
    ExclusiveRefusal(lease, RefusalReason.NotQuiet, detail).validate()


def _decode_fails(text: String) raises -> String:
    var msg = String()
    try:
        _ = RunResult.from_json(parse_document(text))
    except e:
        msg = String(e)
    return msg


def test_a_result_with_every_member_reads_and_writes_the_fixture_form() raises:
    """The result of the shared heartbeat fixture, with a log tail, reads
    member by member and writes back the same bytes in declaration order.
    Catches a renamed member, a reordered member and a lost log tail."""
    var text = '{"run_id":"run-5","lease_id":"1-1","outcome":"succeeded","exit_code":0,"detail":"finished","log_tail":{"stdout":"ok\\n","stderr":"","truncated":false}}'
    var r = RunResult.from_json(parse_document(text))
    assert_equal(r.run_id, "run-5")
    assert_equal(r.lease_id, "1-1")
    assert_true(r.outcome == Outcome.Succeeded)
    assert_equal(r.exit_code.value(), Int32(0))
    assert_equal(r.detail.value(), "finished")
    assert_equal(r.log_tail.value().stdout, "ok\n")
    assert_false(r.log_tail.value().truncated)
    assert_equal(_written_result(r), text)
    r.validate()


def test_a_result_leaves_out_what_is_none_and_writes_a_negative_code() raises:
    """A result with no exit code, detail or log tail writes only its three
    required members; a negative exit status writes with its sign. Catches a
    `null` written for a none member and a lost sign."""
    var r = RunResult("run-11", "1-1", Outcome.Unknown, None, None, None)
    assert_equal(_written_result(r), '{"run_id":"run-11","lease_id":"1-1","outcome":"unknown"}')
    var neg = RunResult("r", "l", Outcome.Killed, Int32(-9), String("x"), None)
    assert_equal(_written_result(neg), '{"run_id":"r","lease_id":"l","outcome":"killed","exit_code":-9,"detail":"x"}')


def test_log_tail_round_trips_and_is_omitted_when_absent() raises:
    """A result with a tail survives write and read, the two streams stay
    apart, and a result without one writes no `log_tail` member. Catches a
    swapped or merged stream and a `null` an older reader would have to
    read."""
    var with_tail = _result()
    with_tail.log_tail = LogTail("out\n", "err\n", True)
    var text = _written_result(with_tail)
    assert_true('"log_tail":{"stdout":"out\\n","stderr":"err\\n","truncated":true}' in text)
    var back = RunResult.from_json(parse_document(text))
    assert_equal(back.log_tail.value().stdout, "out\n")
    assert_equal(back.log_tail.value().stderr, "err\n")
    assert_true(back.log_tail.value().truncated)
    assert_false("log_tail" in _written_result(_result()))


def test_an_old_payload_without_the_field_decodes() raises:
    """A result with no `log_tail` (or a `null` one) reads with none, and a
    tail with only some of its members and an unknown one reads with the rest
    defaulted. Catches a required tail, which would make every result of an
    older agent undecodable."""
    var old = RunResult.from_json(parse_document('{"run_id":"r","lease_id":"l","outcome":"failed"}'))
    assert_false(Bool(old.log_tail))
    assert_false(Bool(old.exit_code))
    assert_false(Bool(old.detail))
    var null_tail = RunResult.from_json(
        parse_document('{"run_id":"r","lease_id":"l","outcome":"failed","log_tail":null,"exit_code":null,"detail":null}')
    )
    assert_false(Bool(null_tail.log_tail))
    assert_false(Bool(null_tail.exit_code))
    var newer = RunResult.from_json(
        parse_document('{"run_id":"r","lease_id":"l","outcome":"failed","log_tail":{"stdout":"x","later":1},"later":2}')
    )
    assert_equal(newer.log_tail.value().stdout, "x")
    assert_equal(newer.log_tail.value().stderr, "")
    assert_false(newer.log_tail.value().truncated)


def test_an_unknown_outcome_reads_as_unknown() raises:
    """A result naming an outcome this version does not know reads with the
    outcome `Unknown`, the rest intact. Catches an unknown outcome failing
    the message around it."""
    var r = RunResult.from_json(parse_document('{"run_id":"r","lease_id":"l","outcome":"exploded"}'))
    assert_true(r.outcome == Outcome.Unknown)
    assert_equal(r.run_id, "r")


def test_a_result_refuses_a_bad_shape() raises:
    """A result that is not an object, lacks a required member, holds a
    member of the wrong kind, a fractional exit code or a repeated member is
    a decode error naming it. Catches a lenient read of a malformed
    result."""
    assert_true(_decode_fails("[]").byte_length() > 0)
    assert_equal(_decode_fails('{"lease_id":"l","outcome":"failed"}'), "missing field `run_id`")
    assert_equal(_decode_fails('{"run_id":"r","outcome":"failed"}'), "missing field `lease_id`")
    assert_equal(_decode_fails('{"run_id":"r","lease_id":"l"}'), "missing field `outcome`")
    assert_true(_decode_fails('{"run_id":1,"lease_id":"l","outcome":"failed"}').byte_length() > 0)
    assert_true(_decode_fails('{"run_id":"r","lease_id":"l","outcome":7}').byte_length() > 0)
    assert_true(_decode_fails('{"run_id":"r","lease_id":"l","outcome":"failed","exit_code":1.5}').byte_length() > 0)
    assert_true(_decode_fails('{"run_id":"r","lease_id":"l","outcome":"failed","exit_code":3000000000}').byte_length() > 0)
    assert_true(_decode_fails('{"run_id":"r","lease_id":"l","outcome":"failed","detail":4}').byte_length() > 0)
    assert_true(_decode_fails('{"run_id":"r","lease_id":"l","outcome":"failed","log_tail":3}').byte_length() > 0)
    assert_true(_decode_fails('{"run_id":"r","run_id":"s","lease_id":"l","outcome":"failed"}').byte_length() > 0)


def test_result_ids_and_detail_are_bounded() raises:
    """A bad or empty run id or lease id, a detail over its cap or holding a
    control character is refused under its field; a detail at the cap passes.
    Catches an unbounded detail and an id outside the alphabet."""
    var r = _result()
    r.run_id = "../x"
    assert_true(_result_rule(r, "results.run_id") == Rule.BadChars)
    r = _result()
    r.run_id = ""
    assert_true(_result_rule(r, "results.run_id") == Rule.Empty)
    r = _result()
    r.lease_id = ""
    assert_true(_result_rule(r, "results.lease_id") == Rule.Empty)
    r = _result()
    r.detail = _long(MAX_DETAIL_LEN + 1)
    assert_true(_result_rule(r, "results.detail") == Rule.TooLong)
    r = _result()
    r.detail = String("a\x00b")
    assert_true(_result_rule(r, "results.detail") == Rule.BadChars)
    r = _result()
    r.detail = _long(MAX_DETAIL_LEN)
    r.validate()
    assert_equal(_result().run_id, "run-1")
    _result().validate()


def test_a_stream_over_the_cap_is_refused() raises:
    """A log stream at the cap passes `validate` and one byte more is refused
    as a too long field, stdout and stderr apart. Catches a tail that could
    push a heartbeat past its body budget unchecked."""
    var ok = _result()
    ok.log_tail = LogTail(_long(MAX_LOG_STREAM_LEN), _long(MAX_LOG_STREAM_LEN), False)
    ok.validate()
    var over_out = _result()
    over_out.log_tail = LogTail(_long(MAX_LOG_STREAM_LEN + 1), "", True)
    assert_true(_result_rule(over_out, "results.log_tail.stdout") == Rule.TooLong)
    var over_err = _result()
    over_err.log_tail = LogTail("", _long(MAX_LOG_STREAM_LEN + 1), True)
    assert_true(_result_rule(over_err, "results.log_tail.stderr") == Rule.TooLong)


def _with(outcome: Outcome, code: Optional[Int32]) -> RunResult:
    return RunResult("run-1", "1-1", outcome, code, None, None)


def test_outcome_must_agree_with_exit_code() raises:
    """A success with a non-zero exit code, and a failure or a failed start
    with exit code zero, are refused as inconsistent; the consistent pairs and
    a missing code pass. Catches a result that contradicts itself and would
    be recorded as a clean run."""
    assert_true(_result_rule(_with(Outcome.Succeeded, Int32(1)), "results.exit_code") == Rule.Inconsistent)
    assert_true(_result_rule(_with(Outcome.Succeeded, Int32(-1)), "results.exit_code") == Rule.Inconsistent)
    assert_true(_result_rule(_with(Outcome.Failed, Int32(0)), "results.exit_code") == Rule.Inconsistent)
    assert_true(_result_rule(_with(Outcome.FailedToStart, Int32(0)), "results.exit_code") == Rule.Inconsistent)
    _with(Outcome.Succeeded, Int32(0)).validate()
    _with(Outcome.Succeeded, None).validate()
    _with(Outcome.Failed, Int32(2)).validate()
    _with(Outcome.Failed, None).validate()
    _with(Outcome.FailedToStart, Int32(125)).validate()
    _with(Outcome.FailedToStart, None).validate()
    _with(Outcome.Killed, Int32(137)).validate()
    _with(Outcome.Unknown, Int32(0)).validate()


def test_result_check_reports_under_the_field_and_code_it_is_given() raises:
    """`check` reports under the field and code of its `At`, as another
    message's validation uses it. Catches a hard-coded field."""
    var got = False
    try:
        _with(Outcome.Failed, Int32(0)).check(At("jobs", "invalid-x"))
    except e:
        got = True
        assert_equal(e.field, "results.exit_code")
        assert_equal(e.code, "invalid-x")
    assert_true(got)


def test_taint_reads_and_writes_the_fixture_form() raises:
    """A taint reads and writes `reason`, `run_id` and `check` in that order,
    and one with only a reason writes only it. Catches a renamed member and a
    none member written."""
    var text = '{"reason":"residue","run_id":"run-1","check":"daemonised-child"}'
    var t = Taint.from_json(parse_document(text))
    assert_equal(t.reason, "residue")
    assert_equal(t.run_id.value(), "run-1")
    assert_equal(t.check.value(), "daemonised-child")
    assert_equal(_written_taint(t), text)
    t.validate()
    var bare = Taint.from_json(parse_document('{"reason":"x","later":true}'))
    assert_false(Bool(bare.run_id))
    assert_false(Bool(bare.check))
    assert_equal(_written_taint(bare), '{"reason":"x"}')
    var nulls = Taint.from_json(parse_document('{"reason":"x","run_id":null,"check":null}'))
    assert_false(Bool(nulls.run_id))
    assert_equal(_written_taint(Taint("x", None, None)), '{"reason":"x"}')


def test_a_taint_refuses_a_bad_shape() raises:
    """A taint that is not an object, lacks a reason or holds a reason of the
    wrong kind is a decode error. Catches a taint read without its reason."""
    var failures = 0
    var texts: List[String] = ['"x"', "{}", '{"reason":3}', '{"reason":"x","run_id":1}']
    for text in texts:
        try:
            _ = Taint.from_json(parse_document(text))
        except e:
            failures += 1
    assert_equal(failures, 4)


def test_taint_is_bounded() raises:
    """An empty, long or control-character reason, a bad run id and a check
    with a control character are refused under their fields; a bare taint
    passes, and so does a reason at the cap. Catches unbounded text a server
    would persist."""
    assert_true(_taint_rule(Taint("", None, None), "taint.reason") == Rule.Empty)
    assert_true(_taint_rule(Taint(_long(MAX_TAINT_TEXT_LEN + 1), None, None), "taint.reason") == Rule.TooLong)
    assert_true(_taint_rule(Taint("x", String("../x"), None), "taint.run_id") == Rule.BadChars)
    assert_true(_taint_rule(Taint("x", None, String("a\nb")), "taint.check") == Rule.BadChars)
    Taint(_long(MAX_TAINT_TEXT_LEN), String("run-1"), String("new_mount")).validate()
    Taint("x", None, None).validate()


def test_taint_check_reports_under_the_field_and_code_it_is_given() raises:
    """`check_at` reports under the code of its `At`. Catches a hard-coded
    code."""
    var got = False
    try:
        Taint("", None, None).check_at(At("taint_cleared", "invalid-x"))
    except e:
        got = True
        assert_equal(e.field, "taint.reason")
        assert_equal(e.code, "invalid-x")
    assert_true(got)


def test_refusal_codes_round_trip_and_unknown_reads_setup_failed() raises:
    """Every known refusal code reads from and writes as its wire string, and
    an unknown, differently cased or empty string reads as `setup-failed`.
    Catches a renamed code and an unknown code failing the decode or reading
    as a success."""
    var names: List[String] = ["not-quiet", "noise-over-bound", "setup-failed", "host-unsafe", "unsupported"]
    var codes: List[RefusalReason] = [
        RefusalReason.NotQuiet,
        RefusalReason.NoiseOverBound,
        RefusalReason.SetupFailed,
        RefusalReason.HostUnsafe,
        RefusalReason.Unsupported,
    ]
    for i in range(len(names)):
        assert_true(RefusalReason.from_json(parse_document('"' + names[i] + '"')) == codes[i])
        assert_equal(_written_reason(codes[i]), '"' + names[i] + '"')
        assert_equal(String(codes[i]), names[i])
        assert_true(codes[i] != RefusalReason.parse("zzz") or i == 2)
    var unknown: List[String] = ['""', '"NOT-QUIET"', '"disk-full"']
    for text in unknown:
        assert_true(RefusalReason.from_json(parse_document(text)) == RefusalReason.SetupFailed)
    var refused = False
    try:
        _ = RefusalReason.from_json(parse_document("5"))
    except e:
        refused = True
    assert_true(refused)


def test_exclusive_refusal_reads_and_writes_the_fixture_form() raises:
    """The refusal of the shared heartbeat fixture reads member by member and
    writes the same bytes; a missing detail reads as empty and an unknown
    code as `setup-failed`. Catches a renamed member and an unknown code
    failing the beat."""
    var text = '{"lease_id":"7-1","code":"not-quiet","detail":"the host is not quiet"}'
    var r = ExclusiveRefusal.from_json(parse_document(text))
    assert_equal(r.lease_id, "7-1")
    assert_true(r.code == RefusalReason.NotQuiet)
    assert_equal(r.detail, "the host is not quiet")
    assert_equal(_written_refusal(r), text)
    var future = ExclusiveRefusal.from_json(parse_document('{"lease_id":"1-1","code":"from-the-future"}'))
    assert_true(future.code == RefusalReason.SetupFailed)
    assert_equal(future.detail, "")
    assert_equal(
        _written_refusal(ExclusiveRefusal("7-1", RefusalReason.NoiseOverBound, "p99 4ms")),
        '{"lease_id":"7-1","code":"noise-over-bound","detail":"p99 4ms"}',
    )


def test_an_exclusive_refusal_refuses_a_bad_shape() raises:
    """A refusal that is not an object, lacks a lease id or code, or holds a
    detail of the wrong kind or `null` is a decode error. Catches a lenient
    read of a malformed refusal."""
    var failures = 0
    var texts: List[String] = [
        "[]",
        '{"code":"not-quiet"}',
        '{"lease_id":"1-1"}',
        '{"lease_id":"1-1","code":1}',
        '{"lease_id":"1-1","code":"not-quiet","detail":null}',
        '{"lease_id":"1-1","code":"not-quiet","detail":3}',
    ]
    for text in texts:
        try:
            _ = ExclusiveRefusal.from_json(parse_document(text))
        except e:
            failures += 1
    assert_equal(failures, 6)


def _decoded_detail(detail: String) raises -> String:
    var text = '{"lease_id":"1-1","code":"not-quiet","detail":"' + detail + '"}'
    return ExclusiveRefusal.from_json(parse_document(text)).detail


def test_decoded_refusal_detail_at_the_cap_is_kept() raises:
    """A detail of exactly the cap reads whole. Catches an off-by-one cut."""
    var detail = _long(MAX_REFUSAL_DETAIL)
    assert_equal(_decoded_detail(detail), detail)


def test_decoded_refusal_detail_over_the_cap_is_cut() raises:
    """A detail over the cap is cut on decode to the longest prefix within the
    cap that ends on a character boundary: a two-byte character straddling
    the cap is dropped whole, one ending at the cap stays. Catches a refusal
    of the beat, a cut inside a character, and a cut that keeps too little."""
    var over = _long(MAX_REFUSAL_DETAIL + 50)
    assert_equal(_decoded_detail(over), _long(MAX_REFUSAL_DETAIL))
    var straddle = _long(MAX_REFUSAL_DETAIL - 1) + "\u00e9tail"
    assert_equal(_decoded_detail(straddle), _long(MAX_REFUSAL_DETAIL - 1))
    var fits = _long(MAX_REFUSAL_DETAIL - 2) + "\u00e9tail"
    var cut = _decoded_detail(fits)
    assert_equal(cut.byte_length(), MAX_REFUSAL_DETAIL)
    assert_true(cut.endswith("\u00e9"))
    assert_equal(cut_detail("short"), "short")
    var four = _long(MAX_REFUSAL_DETAIL - 2) + "\U0001F600"
    assert_equal(cut_detail(four), _long(MAX_REFUSAL_DETAIL - 2))


def test_refusal_detail_is_bounded_in_bytes() raises:
    """`validate` holds the refusal detail to its cap in bytes: the cap
    passes, one past it fails, and a two-byte character that straddles the
    cap makes the text over it; one ending at the cap passes. Catches a
    character count in place of a byte count."""
    _refusal_ok("1-1", "")
    _refusal_ok("1-1", _long(MAX_REFUSAL_DETAIL - 1))
    _refusal_ok("1-1", _long(MAX_REFUSAL_DETAIL))
    assert_true(
        _refusal_rule("1-1", _long(MAX_REFUSAL_DETAIL + 1), "exclusive_refused.detail") == Rule.TooLong
    )
    assert_true(
        _refusal_rule("1-1", _long(MAX_REFUSAL_DETAIL - 1) + "\u00e9", "exclusive_refused.detail") == Rule.TooLong
    )
    _refusal_ok("1-1", _long(MAX_REFUSAL_DETAIL - 2) + "\u00e9")


def test_refusal_detail_refuses_hidden_characters() raises:
    """A control or format character in the refusal detail is refused. Catches
    a detail that could forge a log line or reorder the text around it."""
    var bad: List[String] = ["a\nb", "a\x00b", "a\x1b[31m", "a\u202eb", "a\u200bb"]
    for text in bad:
        assert_true(_refusal_rule("1-1", text, "exclusive_refused.detail") == Rule.BadChars)


def test_exclusive_lease_ids_are_bounded() raises:
    """The refusal's lease id uses the id alphabet and length; an empty one,
    a bad one and one past the cap are refused, and one at the cap passes.
    Catches a lease id outside the alphabet reaching the scheduler's
    records."""
    _refusal_ok("a", "x")
    _refusal_ok(_long(MAX_ID_LEN), "x")
    _refusal_ok("7-1", "x")
    assert_true(_refusal_rule("", "x", "exclusive_refused.lease_id") == Rule.Empty)
    assert_true(_refusal_rule("../x", "x", "exclusive_refused.lease_id") == Rule.BadChars)
    assert_true(_refusal_rule(".a", "x", "exclusive_refused.lease_id") == Rule.BadChars)
    assert_true(_refusal_rule(_long(MAX_ID_LEN + 1), "x", "exclusive_refused.lease_id") == Rule.TooLong)


def test_exclusive_errors_do_not_repeat_peer_input() raises:
    """No error text of a refusal repeats what the peer sent. Catches an error
    built from the value."""
    var marker = "PEER-MARKER-\x1b"
    var got = 0
    try:
        ExclusiveRefusal(marker, RefusalReason.NotQuiet, "x").validate()
    except e:
        got += 1
        assert_false("PEER-MARKER" in String(e))
    try:
        ExclusiveRefusal("1-1", RefusalReason.NotQuiet, marker).validate()
    except e:
        got += 1
        assert_false("PEER-MARKER" in String(e))
    assert_equal(got, 2)


def test_a_result_ack_reads_and_writes() raises:
    """An acknowledgement reads `run_id` and `ack` and writes them back; an
    unknown verdict reads as `Unknown`. Catches a renamed member and an
    unknown verdict failing the message."""
    var text = '{"run_id":"run-1","ack":"DUPLICATE"}'
    var a = ResultAck.from_json(parse_document(text))
    assert_equal(a.run_id, "run-1")
    assert_true(a.ack == Ack.Duplicate)
    assert_equal(_written_ack(a), text)
    var unknown = ResultAck.from_json(parse_document('{"run_id":"r","ack":"EXPLODED"}'))
    assert_true(unknown.ack == Ack.Unknown)
    var failures = 0
    var texts: List[String] = ["[]", '{"ack":"STALE"}', '{"run_id":"r"}', '{"run_id":2,"ack":"STALE"}']
    for t in texts:
        try:
            _ = ResultAck.from_json(parse_document(t))
        except e:
            failures += 1
    assert_equal(failures, 4)


def test_a_result_ack_run_id_is_checked() raises:
    """A bad or empty run id of an acknowledgement is refused under
    `result_acks.run_id` with the reply code; a good one passes, and `check`
    reports under the `At` it is given. Catches an unchecked run id."""
    ResultAck("a", Ack.Accepted).validate()
    var got = 0
    try:
        ResultAck("a b", Ack.Accepted).validate()
    except e:
        got += 1
        assert_equal(e.field, "result_acks.run_id")
        assert_true(e.rule == Rule.BadChars)
        assert_equal(e.code, INVALID_REPLY)
    try:
        ResultAck("", Ack.Accepted).check(At("x", "invalid-x"))
    except e:
        got += 1
        assert_true(e.rule == Rule.Empty)
        assert_equal(e.code, "invalid-x")
    assert_equal(got, 2)


def main() raises:
    test_a_result_with_every_member_reads_and_writes_the_fixture_form()
    test_a_result_leaves_out_what_is_none_and_writes_a_negative_code()
    test_log_tail_round_trips_and_is_omitted_when_absent()
    test_an_old_payload_without_the_field_decodes()
    test_an_unknown_outcome_reads_as_unknown()
    test_a_result_refuses_a_bad_shape()
    test_result_ids_and_detail_are_bounded()
    test_a_stream_over_the_cap_is_refused()
    test_outcome_must_agree_with_exit_code()
    test_result_check_reports_under_the_field_and_code_it_is_given()
    test_taint_reads_and_writes_the_fixture_form()
    test_a_taint_refuses_a_bad_shape()
    test_taint_is_bounded()
    test_taint_check_reports_under_the_field_and_code_it_is_given()
    test_refusal_codes_round_trip_and_unknown_reads_setup_failed()
    test_exclusive_refusal_reads_and_writes_the_fixture_form()
    test_an_exclusive_refusal_refuses_a_bad_shape()
    test_decoded_refusal_detail_at_the_cap_is_kept()
    test_decoded_refusal_detail_over_the_cap_is_cut()
    test_refusal_detail_is_bounded_in_bytes()
    test_refusal_detail_refuses_hidden_characters()
    test_exclusive_lease_ids_are_bounded()
    test_exclusive_errors_do_not_repeat_peer_input()
    test_a_result_ack_reads_and_writes()
    test_a_result_ack_run_id_is_checked()
    print("test_run_result: PASS")
