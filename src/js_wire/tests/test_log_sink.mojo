# =============================================================================
# test_log_sink.mojo: the live-log fields (log_sink.mojo): their wire form,
# the checks that set a bad one aside, their sizes, and that no secret of a
# grant reaches its text.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue

from js_wire.check import At
from js_wire.codec import DecodeError, parse_document
from js_wire.error import Rule, ValidationError
from js_wire.limits import (
    MAX_LOG_BUCKET_LEN,
    MAX_LOG_CREDENTIAL_FIELD,
    MAX_LOG_ENDPOINT_LEN,
    MAX_LOG_JOB_ID_LEN,
    MAX_LOG_PREFIX_LEN,
    MAX_LOG_REGION_LEN,
    MAX_LOG_SESSION_TOKEN,
)
from js_wire.log_sink import (
    LogGrant,
    LogGrantState,
    LogReport,
    LogSink,
    lenient_log_grant,
    lenient_log_grant_state,
    lenient_log_report,
    lenient_log_sink,
)
from js_wire.refusal import INVALID_LOG_CREDENTIAL, INVALID_LOG_SINK



def _strs(*items: String) -> List[String]:
    var out = List[String]()
    for i in items:
        out.append(i.copy())
    return out^


def _ints(*items: Int) -> List[Int]:
    var out = List[Int]()
    for i in items:
        out.append(i.copy())
    return out^


def _u32s(*items: UInt32) -> List[UInt32]:
    var out = List[UInt32]()
    for i in items:
        out.append(i.copy())
    return out^


def _u16s(*items: UInt16) -> List[UInt16]:
    var out = List[UInt16]()
    for i in items:
        out.append(i.copy())
    return out^

def _rep(piece: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += piece
    return out^


def _sink() -> LogSink:
    return LogSink("https://store.example", "us-east-1", "logs", "js/build-42/", True)


def _grant() -> LogGrant:
    return LogGrant("testkeyid-0001", "test-secret/+=value", Optional[String]("test-token/+=value"), 1_800_000_000_000)


def _sink_fault(sink: LogSink, job: String) -> Optional[ValidationError]:
    try:
        sink.check(At("start", INVALID_LOG_SINK), job)
    except e:
        return e
    return None


def _grant_fault(grant: LogGrant) -> Optional[ValidationError]:
    try:
        grant.check(At("reply", INVALID_LOG_CREDENTIAL))
    except e:
        return e
    return None


def _expect(err: Optional[ValidationError], field: StaticString, rule: Rule, code: StaticString) raises:
    assert_true(err.__bool__())
    var e = err.value()
    assert_equal(e.field, field)
    assert_true(e.rule == rule)
    assert_equal(e.code, code)


def _sink_with_endpoint(endpoint: String) -> LogSink:
    var s = _sink()
    s.endpoint = endpoint
    return s^


def test_a_log_sink_round_trips_with_its_exact_text() raises:
    """A sink writes its five members in order and reads back the same; an
    absent `path_style` reads as false."""
    var text = _sink().encode()
    assert_equal(
        text,
        '{"endpoint":"https://store.example","region":"us-east-1","bucket":"logs","prefix":"js/build-42/","path_style":true}',
    )
    var back = LogSink.from_json(parse_document(text))
    assert_equal(back.encode(), text)
    var bare = LogSink.from_json(
        parse_document('{"endpoint":"e","region":"r","bucket":"b","prefix":"p","extra":1}')
    )
    assert_false(bare.path_style)


def test_a_log_sink_for_another_jobs_prefix_fails_the_sink_check() raises:
    """A prefix whose last segment is not the job id fails the sink check with
    `invalid-log-sink` naming `log_sink.prefix`, and a prefix of the job id
    alone (an empty configured prefix) or a nested one passes."""
    var others = List[String]()
    others.append("js/build-43/")
    others.append("js/xbuild-42/")
    others.append("js/build-42/build-43/")
    for other in others:
        var s = _sink()
        s.prefix = other
        _expect(_sink_fault(s, "build-42"), "log_sink.prefix", Rule.Inconsistent, INVALID_LOG_SINK)
    var bare = _sink()
    bare.prefix = "build-42/"
    assert_false(_sink_fault(bare, "build-42").__bool__())
    var nested = _sink()
    nested.prefix = "a/b.c/d_e-f/build-42/"
    assert_false(_sink_fault(nested, "build-42").__bool__())
    assert_false(_sink_fault(_sink(), "build-42").__bool__())


def test_an_attempt_prefix_passes_the_start_check() raises:
    """The prefix of an attempt after the first, `prefix/S/job_id/` with a
    64-hex segment, passes; a configured prefix of 512 bytes and a 63-byte job
    id make exactly `MAX_LOG_PREFIX_LEN` and pass, and one byte more is too
    long."""
    var job = _rep("j", 63)
    var digest = _rep("a", 64)
    var longest = _rep("p", 411) + "/" + digest + "/" + job + "/"
    var s = _sink()
    s.prefix = longest
    assert_true(longest.byte_length() <= MAX_LOG_PREFIX_LEN)
    assert_false(_sink_fault(s, job).__bool__())
    var exact = _rep("p", 512) + "/" + job + "/"
    assert_equal(exact.byte_length(), MAX_LOG_PREFIX_LEN)
    s.prefix = exact
    assert_false(_sink_fault(s, job).__bool__())
    s.prefix = _rep("p", 513) + "/" + job + "/"
    _expect(_sink_fault(s, job), "log_sink.prefix", Rule.TooLong, INVALID_LOG_SINK)


def test_log_sink_endpoint_bounds_are_enforced() raises:
    """Each good endpoint form passes (https with and without port and
    trailing slash, an IPv4 host, bracketed IPv6, http to a loopback host, one
    at the cap); each bad form is refused with its rule: bad characters for a
    form fault, escapes for plain http to another host, too long past the
    cap."""
    var good = List[String]()
    good.append("https://store.example")
    good.append("https://store.example/")
    good.append("https://store.example:9000")
    good.append("https://store-1.example")
    good.append("https://192.0.2.10:443")
    good.append("https://[::1]")
    good.append("https://[2001:db8::1]:9000")
    good.append("https://[2001:db8::]")
    good.append("https://[::]")
    good.append("https://[1:2:3:4:5:6:7::]")
    good.append("https://[::ffff:192.0.2.1]")
    good.append("https://[1:2:3:4:5:6:1.2.3.4]")
    good.append("https://[1:2:3:4:5:6:7:8]")
    good.append("http://localhost:9000")
    good.append("http://LocalHost")
    good.append("http://127.0.0.1:9000/")
    good.append("http://127.255.255.254")
    good.append("http://[::1]:9000")
    good.append("http://[0:0:0:0:0:0:0:1]")
    good.append("https://" + _rep("a", MAX_LOG_ENDPOINT_LEN - 8))
    for endpoint in good:
        assert_false(_sink_fault(_sink_with_endpoint(endpoint), "build-42").__bool__())
    var bad = List[String]()
    bad.append("")
    bad.append("file:///var/log")
    bad.append("ftp://store.example")
    bad.append("store.example")
    bad.append("https://user:pw@store.example")
    bad.append("https://store.example/logs")
    bad.append("https://store.example?x=1")
    bad.append("https://store.example#top")
    bad.append("https://")
    bad.append("https://:9000")
    bad.append("https://store.example:")
    bad.append("https://store.example:+80")
    bad.append("https://store.example:0")
    bad.append("https://store.example:65536")
    bad.append("https://store_example")
    bad.append("https://[zz]")
    bad.append("https://[::1")
    bad.append("https://[1:2:3:4:5:6:7]")
    bad.append("https://[1:2:3:4:5:6:7:8:9]")
    bad.append("https://[1::2::3]")
    bad.append("https://[:::1]")
    bad.append("https://[12345::1]")
    bad.append("https://[1.2.3.4::]")
    bad.append("https://[::1.2.3]")
    bad.append("https://[::01.2.3.4]")
    bad.append("https://[::256.2.3.4]")
    bad.append("https://[::1.2.3.4.5]")
    bad.append("https://[::1234.2.3.4]")
    bad.append("https://[::1.2.3.x]")
    bad.append("https://[1:2:3:4:5:6:7:8::]")
    bad.append("https://[]")
    bad.append("https://[")
    bad.append("https://[:1::2]")
    for endpoint in bad:
        _expect(
            _sink_fault(_sink_with_endpoint(endpoint), "build-42"),
            "log_sink.endpoint",
            Rule.BadChars,
            INVALID_LOG_SINK,
        )
    var escapes = List[String]()
    escapes.append("http://store.example")
    escapes.append("http://192.0.2.10")
    escapes.append("http://128.0.0.1")
    escapes.append("http://127.0.0.1.5")
    escapes.append("http://127.0.0.01")
    escapes.append("http://127.0.0.256")
    escapes.append("http://127.0.0.1234")
    escapes.append("http://127.0.0.a")
    escapes.append("http://127.0.0")
    escapes.append("http://127.0..1")
    escapes.append("http://[2001:db8::1]")
    escapes.append("http://[::2]")
    escapes.append("http://[1::1]")
    for endpoint in escapes:
        _expect(
            _sink_fault(_sink_with_endpoint(endpoint), "build-42"),
            "log_sink.endpoint",
            Rule.Escapes,
            INVALID_LOG_SINK,
        )
    _expect(
        _sink_fault(_sink_with_endpoint("https://" + _rep("a", MAX_LOG_ENDPOINT_LEN - 7)), "build-42"),
        "log_sink.endpoint",
        Rule.TooLong,
        INVALID_LOG_SINK,
    )


def test_log_sink_region_bucket_and_prefix_bounds_are_enforced() raises:
    """Region and bucket accept a token at their cap and refuse an empty one,
    one past the cap, a space, a slash, `..` and a leading dash; a prefix is
    refused when it lacks its trailing slash, holds an empty, `.` or `..`
    segment or a byte outside the alphabet, or is a job id past
    `MAX_LOG_JOB_ID_LEN`."""
    var values = List[String]()
    var rules = List[Rule]()
    values.append("")
    rules.append(Rule.Empty)
    values.append("a b")
    rules.append(Rule.BadChars)
    values.append("a/b")
    rules.append(Rule.BadChars)
    values.append("..")
    rules.append(Rule.BadChars)
    values.append("-a")
    rules.append(Rule.BadChars)
    for i in range(len(values)):
        var r = _sink()
        r.region = values[i]
        _expect(_sink_fault(r, "build-42"), "log_sink.region", rules[i], INVALID_LOG_SINK)
        var b = _sink()
        b.bucket = values[i]
        _expect(_sink_fault(b, "build-42"), "log_sink.bucket", rules[i], INVALID_LOG_SINK)
    var r = _sink()
    r.region = _rep("a", MAX_LOG_REGION_LEN)
    assert_false(_sink_fault(r, "build-42").__bool__())
    r.region = _rep("a", MAX_LOG_REGION_LEN + 1)
    _expect(_sink_fault(r, "build-42"), "log_sink.region", Rule.TooLong, INVALID_LOG_SINK)
    var b = _sink()
    b.bucket = _rep("a", MAX_LOG_BUCKET_LEN)
    assert_false(_sink_fault(b, "build-42").__bool__())
    b.bucket = _rep("a", MAX_LOG_BUCKET_LEN + 1)
    _expect(_sink_fault(b, "build-42"), "log_sink.bucket", Rule.TooLong, INVALID_LOG_SINK)

    var job = _rep("j", MAX_LOG_JOB_ID_LEN + 1)
    var s = _sink()
    s.prefix = "js/" + job + "/"
    _expect(_sink_fault(s, job), "log_sink.prefix", Rule.TooLong, INVALID_LOG_SINK)

    var prefixes = List[String]()
    prefixes.append("js/build-42")
    prefixes.append("/")
    prefixes.append("")
    prefixes.append("/js/build-42/")
    prefixes.append("js//build-42/")
    prefixes.append("js/../build-42/")
    prefixes.append("js/./build-42/")
    prefixes.append("../build-42/")
    prefixes.append("js/*/build-42/")
    prefixes.append("js/a?b/build-42/")
    prefixes.append("js/a b/build-42/")
    for prefix in prefixes:
        var p = _sink()
        p.prefix = prefix
        _expect(_sink_fault(p, "build-42"), "log_sink.prefix", Rule.BadChars, INVALID_LOG_SINK)


def test_a_log_grant_round_trips_with_its_exact_text() raises:
    """A grant writes its members in order, leaves a missing token out, and
    reads back what it wrote."""
    assert_equal(
        _grant().encode(),
        '{"access_key_id":"testkeyid-0001","secret_access_key":"test-secret/+=value","session_token":"test-token/+=value","expires_at_ms":1800000000000}',
    )
    var tokenless = _grant()
    tokenless.session_token = None
    var text = tokenless.encode()
    assert_false("session_token" in text)
    var back = LogGrant.from_json(parse_document(text))
    assert_false(back.session_token.__bool__())
    assert_equal(back.encode(), text)
    var with_token = LogGrant.from_json(parse_document(_grant().encode()))
    assert_equal(with_token.session_token.value(), "test-token/+=value")
    assert_equal(with_token.expires_at_ms, 1_800_000_000_000)


def test_a_log_grant_is_bounded() raises:
    """A grant passes with and without a token and with every field at its
    cap and the largest expiry; a field one byte over, an empty one, one with
    a space or a control or non-ASCII character and an expiry of zero are each
    refused with `invalid-log-credential` naming the field."""
    assert_false(_grant_fault(_grant()).__bool__())
    var tokenless = _grant()
    tokenless.session_token = None
    assert_false(_grant_fault(tokenless).__bool__())
    var maximal = LogGrant(
        _rep("A", MAX_LOG_CREDENTIAL_FIELD),
        _rep("+/=", MAX_LOG_CREDENTIAL_FIELD // 3) + _rep("k", MAX_LOG_CREDENTIAL_FIELD % 3),
        Optional[String](_rep("t", MAX_LOG_SESSION_TOKEN)),
        UInt64.MAX,
    )
    assert_false(_grant_fault(maximal).__bool__())

    comptime token: StaticString = "log_grant.session_token"
    comptime key: StaticString = "log_grant.access_key_id"
    comptime secret: StaticString = "log_grant.secret_access_key"
    var g = _grant()
    g.session_token = _rep("t", MAX_LOG_SESSION_TOKEN + 1)
    _expect(_grant_fault(g), token, Rule.TooLong, INVALID_LOG_CREDENTIAL)
    g.session_token = String()
    _expect(_grant_fault(g), token, Rule.Empty, INVALID_LOG_CREDENTIAL)
    g.session_token = "a\nb"
    _expect(_grant_fault(g), token, Rule.BadChars, INVALID_LOG_CREDENTIAL)
    g = _grant()
    g.access_key_id = _rep("A", 129)
    _expect(_grant_fault(g), key, Rule.TooLong, INVALID_LOG_CREDENTIAL)
    g.access_key_id = String()
    _expect(_grant_fault(g), key, Rule.Empty, INVALID_LOG_CREDENTIAL)
    g.access_key_id = "AKIA KEY"
    _expect(_grant_fault(g), key, Rule.BadChars, INVALID_LOG_CREDENTIAL)
    g.access_key_id = "AKIAÄ"
    _expect(_grant_fault(g), key, Rule.BadChars, INVALID_LOG_CREDENTIAL)
    g = _grant()
    g.secret_access_key = _rep("s", 129)
    _expect(_grant_fault(g), secret, Rule.TooLong, INVALID_LOG_CREDENTIAL)
    g.secret_access_key = String()
    _expect(_grant_fault(g), secret, Rule.Empty, INVALID_LOG_CREDENTIAL)
    g.secret_access_key = "s\x7f"
    _expect(_grant_fault(g), secret, Rule.BadChars, INVALID_LOG_CREDENTIAL)
    g = _grant()
    g.expires_at_ms = 0
    _expect(_grant_fault(g), "log_grant.expires_at_ms", Rule.OutOfRange, INVALID_LOG_CREDENTIAL)


def test_a_log_grant_state_round_trips() raises:
    """A state writes `stale` always and `until_ms` only when held, reads back
    what it wrote, and an empty object reads as not stale and holding none."""
    var held = LogGrantState(False, Optional[UInt64](1_800_000_000_000))
    var none = LogGrantState(True, None)
    assert_equal(held.encode(), '{"stale":false,"until_ms":1800000000000}')
    assert_equal(none.encode(), '{"stale":true}')
    assert_equal(LogGrantState.from_json(parse_document(held.encode())).encode(), held.encode())
    assert_equal(LogGrantState.from_json(parse_document(none.encode())).encode(), none.encode())
    var empty = LogGrantState.from_json(parse_document("{}"))
    assert_false(empty.stale)
    assert_false(empty.until_ms.__bool__())
    assert_equal(LogGrantState().encode(), '{"stale":false}')


def test_a_log_grant_state_at_its_longest_adds_66_bytes() raises:
    """A state with the largest `until_ms` is 47 bytes, which with its member
    name in a heartbeat is the 66 bytes of docs/design/agent-wire.md."""
    var state = LogGrantState(False, Optional[UInt64](UInt64.MAX))
    assert_equal(state.encode().byte_length() + String(',"log_grant_state":').byte_length(), 66)


def test_logs_report_round_trips_with_its_exact_text() raises:
    """A report writes its four members in order and reads back the same; at
    the largest counts it is 149 bytes, which with `,"logs":` is the 157 of
    docs/design/agent-wire.md."""
    var value = LogReport(2_621_440, 100, 0, 0)
    assert_equal(
        value.encode(), '{"stdout_bytes":2621440,"stderr_bytes":100,"stdout_dropped":0,"stderr_dropped":0}'
    )
    assert_equal(LogReport.from_json(parse_document(value.encode())).encode(), value.encode())
    var full = LogReport(UInt64.MAX, UInt64.MAX, UInt64.MAX, UInt64.MAX)
    assert_equal(full.encode().byte_length() + String(',"logs":').byte_length(), 157)


def test_an_inconsistent_logs_report_is_not_consistent() raises:
    """A report that drops more than a stream had, on either stream, is not
    consistent; one that drops all or none of a stream is."""
    assert_false(LogReport(10, 0, 11, 0).consistent())
    assert_false(LogReport(0, 5, 0, 6).consistent())
    assert_true(LogReport(10, 5, 10, 0).consistent())
    assert_true(LogReport(0, 0, 0, 0).consistent())


def test_a_malformed_log_field_reads_as_absent() raises:
    """Every log field that does not decode (a wrong type, a missing member, a
    `null`, a negative count) reads as none, and a well-formed one reads as
    itself."""
    var sinks = List[String]()
    sinks.append('"nope"')
    sinks.append('{"endpoint":"https://store.example"}')
    sinks.append("null")
    for text in sinks:
        assert_false(lenient_log_sink(parse_document(text)).__bool__())
    assert_true(lenient_log_sink(parse_document(_sink().encode())).__bool__())

    var states = List[String]()
    states.append("5")
    states.append('{"stale":"yes"}')
    states.append('{"until_ms":-1}')
    for text in states:
        assert_false(lenient_log_grant_state(parse_document(text)).__bool__())
    assert_true(lenient_log_grant_state(parse_document("{}")).__bool__())

    var grants = List[String]()
    grants.append('{"access_key_id":1}')
    grants.append('{"access_key_id":"A","secret_access_key":"s"}')
    grants.append("[]")
    for text in grants:
        assert_false(lenient_log_grant(parse_document(text)).__bool__())
    assert_true(lenient_log_grant(parse_document(_grant().encode())).__bool__())

    var reports = List[String]()
    reports.append('{"stdout_bytes":-1,"stderr_bytes":0,"stdout_dropped":0,"stderr_dropped":0}')
    reports.append('{"stdout_bytes":1}')
    reports.append('"all of it"')
    for text in reports:
        assert_false(lenient_log_report(parse_document(text)).__bool__())
    assert_true(lenient_log_report(parse_document(LogReport(1, 2, 0, 0).encode())).__bool__())


def test_no_secret_is_printed() raises:
    """The whole text of a grant, by exact equality, with and without a token
    (the key id cut at four characters, the secret and the token `***`); a key
    id of fewer than four characters, or of characters wider than a byte, is
    cut by character; and a sink's encoding has no credential member."""
    assert_equal(
        String(_grant()),
        'LogGrant { access_key_id: "test..", secret_access_key: ***, session_token: Some(***), expires_at_ms: 1800000000000 }',
    )
    var tokenless = _grant()
    tokenless.session_token = None
    assert_equal(
        String(tokenless),
        'LogGrant { access_key_id: "test..", secret_access_key: ***, session_token: None, expires_at_ms: 1800000000000 }',
    )
    var wide = _grant()
    wide.access_key_id = "ÄÖÜßXYZ"
    assert_true('access_key_id: "ÄÖÜß.."' in String(wide))
    var short = _grant()
    short.access_key_id = "AK"
    assert_true('access_key_id: "AK.."' in String(short))
    var text = String(_grant())
    assert_false("test-secret" in text)
    assert_false("test-token" in text)
    assert_false("testk" in text)
    var sink_text = _sink().encode()
    assert_false("secret" in sink_text)
    assert_false("token" in sink_text)
    assert_false("access_key" in sink_text)


def main() raises:
    test_a_log_sink_round_trips_with_its_exact_text()
    test_a_log_sink_for_another_jobs_prefix_fails_the_sink_check()
    test_an_attempt_prefix_passes_the_start_check()
    test_log_sink_endpoint_bounds_are_enforced()
    test_log_sink_region_bucket_and_prefix_bounds_are_enforced()
    test_a_log_grant_round_trips_with_its_exact_text()
    test_a_log_grant_is_bounded()
    test_a_log_grant_state_round_trips()
    test_a_log_grant_state_at_its_longest_adds_66_bytes()
    test_logs_report_round_trips_with_its_exact_text()
    test_an_inconsistent_logs_report_is_not_consistent()
    test_a_malformed_log_field_reads_as_absent()
    test_no_secret_is_printed()
    print("test_log_sink: PASS")
