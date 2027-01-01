# =============================================================================
# test_sts_answers.mojo: the STS minter against scripted answers: how a failure is classified, and how the answer's
# credential is read.
#
# The port of crates/js-logmint/tests/logmint/sts_answers.rs (`errors_are_classified_by_code_not_by_message`,
# `a_successful_answer_is_read_strictly`, `a_credential_needs_a_minute_left`: every input and every expected value kept)
# and of the lifetime half of sts.rs `a_credential_shorter_than_asked_or_already_expiring_is_refused`, whose
# lifetimes the Rust test made the fake STS answer; here each is the `Expiration` of a scripted answer (the
# clock reads 2027-01-15T08:00:00Z, 1800000000 s since the epoch, so `+300 s` is 08:05:00Z and so on).
#
# Differences from the Rust test: a mint is asked with a `ManualClock`, and the expiry is `expires_at_ns`, nanoseconds
# since the epoch (a credential's expiry of 2027-01-15T09:00:00Z is 1800003600000000000). The Rust `\u{fffd}` body is
# the three bytes 0xEF 0xBF 0xBD, and a body that is not UTF-8 at all (0xFF) is added.
#
# Cases added from the Rust code's own rules: a status other than 200 that is a success class (201) is not a
# success; an odd lifetime asked (121 s) has a half of 60.5 s; the minimum a credential may have left is the margin or
# half the lifetime, whichever is longer; an expiry the clock has passed is refused.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_logmint import (
    Bucket,
    Credential,
    LogPrefix,
    MintError,
    MintRequest,
    Refusal,
    RoleArn,
    StsEndpoint,
    StsMinter,
    TransportError,
    Unavailable,
)
from js_logmint.fake import ScriptedTransport

comptime _Sts = StsMinter[ScriptedTransport, ManualClock]
comptime _SEC: UInt64 = 1_000_000_000
comptime _START: UInt64 = 1_800_000_000


def _fields(expiration: String) -> String:
    return (
        "<AccessKeyId>ASIAEXAMPLE</AccessKeyId><SecretAccessKey>minted-secret</SecretAccessKey>"
        + "<SessionToken>minted-token</SessionToken><Expiration>"
        + expiration
        + "</Expiration>"
    )


def _credentials(inner: String) -> String:
    return (
        "<AssumeRoleResponse><AssumeRoleResult><Credentials>"
        + inner
        + "</Credentials></AssumeRoleResult></AssumeRoleResponse>"
    )


def _sts_error(status: Int, code: String, message: String) -> String:
    return (
        "<ErrorResponse><Error><Type>Sender</Type><Code>"
        + code
        + "</Code><Message>"
        + message
        + "</Message></Error></ErrorResponse>"
    )


def _rep(piece: String, count: Int) -> String:
    var out = String("")
    for _ in range(count):
        out += piece
    return out^


def _minter(transport: ScriptedTransport, clock: ManualClock) raises -> _Sts:
    return _Sts(
        transport.copy(),
        clock.copy(),
        StsEndpoint.parse("https://store.example.com", "us-east-1"),
        RoleArn.new("arn:aws:iam::example:role/js-logs"),
        Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), (_START + 86_400) * _SEC),
    )


def _ask(ttl: UInt64) raises -> MintRequest:
    return MintRequest(Bucket.new("logs"), LogPrefix.new("a/b"), "host-1", ttl)


def _clock() -> ManualClock:
    return ManualClock(start_ns=_START * _SEC)


def _outcome(transport: ScriptedTransport, ttl: UInt64 = 3600) raises -> Optional[MintError]:
    """What one mint over `transport` gives, for `ttl`: the error, or none."""
    var minter = _minter(transport, _clock())
    var asked = _ask(ttl)
    try:
        _ = minter.mint(asked)
    except e:
        return Optional[MintError](e.copy())
    return Optional[MintError]()


def _mint(transport: ScriptedTransport, ttl: UInt64 = 3600) raises -> Credential:
    var minter = _minter(transport, _clock())
    return minter.mint(_ask(ttl))


def _text_answer(status: Int, body: String) -> ScriptedTransport:
    var transport = ScriptedTransport()
    transport.push_text(status, body)
    return transport^


def _unavailable(status: Int, code: String) -> MintError:
    return MintError.unavailable(Unavailable.status(status, code))


def _refused(status: Int, code: String) -> MintError:
    return MintError.refused(Refusal.status(status, code))


def _expect(transport: ScriptedTransport, expected: MintError, what: String, ttl: UInt64 = 3600) raises:
    var got = _outcome(transport, ttl)
    assert_true(Bool(got), "minted, expected " + String(expected) + " for " + what)
    assert_true(got.value() == expected, what + ": got " + String(got.value()) + ", expected " + String(expected))


def test_errors_are_classified_by_code_not_by_message() raises:
    """Asserts the classes: a 503, a 500, a 429 and a 400 `Throttling` are `Unavailable`; a 403 `AccessDenied` and a 400
    `AccessDenied`, `InvalidClientTokenId`, `MalformedPolicyDocument` or `ValidationError`, a 404 and a 302 are
    `Refused`, each with its status and code; whatever the message says (plain words, `Throttling: please retry later`,
    other codes, an escaped `<Code>` element) changes nothing. Catches a classification by message text."""
    var cases: List[List[String]] = [
        ["503", "ServiceUnavailable", "u"],
        ["500", "InternalFailure", "u"],
        ["429", "TooManyRequests", "u"],
        ["400", "Throttling", "u"],
        ["403", "AccessDenied", "r"],
        ["400", "AccessDenied", "r"],
        ["400", "InvalidClientTokenId", "r"],
        ["400", "MalformedPolicyDocument", "r"],
        ["400", "ValidationError", "r"],
        ["404", "NotFound", "r"],
        ["302", "", "r"],
    ]
    var messages: List[String] = [
        "plain words",
        "Throttling: please retry later",
        "AccessDenied MalformedPolicyDocument &lt;Code&gt;Throttling&lt;/Code&gt;",
    ]
    for row in cases:
        var status = atol(row[0])
        var expected = _unavailable(status, row[1]) if row[2] == "u" else _refused(status, row[1])
        for message in messages:
            _expect(_text_answer(status, _sts_error(status, row[1], message)), expected, row[0] + " " + row[1] + " " + message)


def test_every_server_error_status_is_unavailable_and_the_rest_of_the_4xx_are_refused() raises:
    """Asserts the edges of the status classes, as the Rust match reads them (`429` and `500..=599` are `Unavailable`):
    429, 500, 504 and 599 are `Unavailable` with whatever code; 428, 430, 499, 600, 201 and 204 are `Refused`; a 201
    with a good body is `Refused` too (only 200 is a success); and a 403 `Throttling` is `Refused` (only a 400 is
    throttling). Catches a class boundary off by one."""
    for status in [500, 504, 599, 429]:
        _expect(_text_answer(status, _sts_error(status, "X", "m")), _unavailable(status, "X"), String(status))
    for status in [428, 430, 499, 600, 201, 204]:
        _expect(_text_answer(status, _sts_error(status, "X", "m")), _refused(status, "X"), String(status))
    _expect(_text_answer(201, _credentials(_fields("2027-01-15T09:00:00Z"))), _refused(201, ""), "a 201 with a good body")
    _expect(_text_answer(403, _sts_error(403, "Throttling", "m")), _refused(403, "Throttling"), "403 Throttling")


def test_an_error_code_is_kept_only_when_it_is_one_to_sixty_four_ascii_letters_and_digits() raises:
    """Asserts that a code that is not 1 to 64 ASCII letters and digits (with spaces, 65 bytes, a `<`, empty, non-ASCII) is
    kept as empty, that 64 is kept, that an answer with no code or an unclosed `<Code>` has the empty code, and that
    a body that starts with the replacement character, or is not UTF-8 at all, is still read for its code. Catches a
    message or a secret carried into an error through its code."""
    for odd in ["Not A Code", _rep("C", 65), "Code<", "", "C\u00f3de"]:
        _expect(_text_answer(403, _sts_error(403, odd, "no")), _refused(403, ""), odd)
    _expect(_text_answer(403, _sts_error(403, _rep("C", 64), "no")), _refused(403, _rep("C", 64)), "64 bytes")
    _expect(_text_answer(403, "no code at all"), _refused(403, ""), "no code")
    _expect(_text_answer(400, "<Code>Throttling"), _refused(400, ""), "unclosed code")
    var replacement: List[UInt8] = [UInt8(0xEF), UInt8(0xBF), UInt8(0xBD)]
    replacement.extend(Span("<Code>Busy</Code>".as_bytes()))
    var transport = ScriptedTransport()
    transport.push_bytes(503, replacement)
    _expect(transport, _unavailable(503, "Busy"), "replacement character first")
    var invalid: List[UInt8] = [UInt8(0xFF)]
    invalid.extend(Span("<Code>Busy</Code>".as_bytes()))
    var raw = ScriptedTransport()
    raw.push_bytes(503, invalid)
    _expect(raw, _unavailable(503, "Busy"), "a byte that is not UTF-8 first")


def test_a_transport_failure_is_unavailable_with_its_kind() raises:
    """Asserts that a timeout, a refused connection, a failed exchange and an answer too long are each `Unavailable` with
    the transport failure itself, never `Refused`. Catches a transport failure retried as a configuration mistake."""
    for failure in [
        TransportError.Timeout,
        TransportError.io("ConnectionRefused"),
        TransportError.Exchange,
        TransportError.TooLarge,
        TransportError.Request,
    ]:
        var transport = ScriptedTransport()
        transport.push_failure(failure)
        _expect(transport, MintError.unavailable(Unavailable.transport(failure)), String(failure))


def test_a_successful_answer_is_read_exactly() raises:
    """Asserts that a well-formed answer gives exactly its key id, secret, session token and expiry, and that an expiry
    with a fraction of a second and an offset (`2027-01-15T10:00:00.250+01:00`) is taken to the nanosecond. Catches a
    credential read from the wrong field or an expiry rounded."""
    var good = _mint(_text_answer(200, _credentials(_fields("2027-01-15T09:00:00Z"))))
    assert_true(
        good == Credential("ASIAEXAMPLE", "minted-secret", Optional[String]("minted-token"), UInt64(1_800_003_600) * _SEC),
        String(good),
    )
    var fraction = _mint(_text_answer(200, _credentials(_fields("2027-01-15T10:00:00.250+01:00"))))
    assert_equal(fraction.expires_at_ns, UInt64(1_800_003_600) * _SEC + UInt64(250_000_000))


def test_a_successful_answer_is_read_strictly() raises:
    """Asserts that an answer that is not UTF-8, has no `<Credentials>` or two, lacks any of the four fields or has one
    twice, has an empty field, a field with a space, a `<` or an `&`, an unclosed element, or an `Expiration` that is
    not RFC 3339 (`tomorrow`, empty, a space for the `T`) is `Refused` with `the answer lacks a well-formed credential`,
    never repeating any of it. Catches a minter that hands out a credential it read wrongly."""
    var missing = MintError.refused(Refusal.answer("the answer lacks a well-formed credential"))
    var fields = _fields("2027-01-15T09:00:00Z")
    var good = _credentials(fields)
    var bad: List[String] = [
        fields,
        good.copy() + good,
        _credentials(_fields("tomorrow")),
        _credentials(_fields("")),
        _credentials(_fields("2027-01-15 09:00:00Z")),
        _credentials(fields.replace("minted-secret", "minted secret")),
        _credentials(fields.replace("minted-token", "minted&amp;token")),
        _credentials(fields.replace("minted-token", "")),
        "<AssumeRoleResponse><Credentials>" + fields + "</AssumeRoleResponse>",
        _credentials(fields.replace("</AccessKeyId>", "")),
    ]
    for name in ["AccessKeyId", "SecretAccessKey", "SessionToken", "Expiration"]:
        var open = "<" + name + ">"
        var close = "</" + name + ">"
        var start = fields.find(open).or_else(-1)
        var end = fields.find(close).or_else(-1) + close.byte_length()
        var element = String(fields[byte=start:end])
        bad.append(_credentials(fields.replace(element, "")))
        bad.append(_credentials(fields + element))
        bad.append(_credentials(fields.replace(close, "<" + close)))
    for body in bad:
        _expect(_text_answer(200, body), missing, body)
    var not_utf8 = List[UInt8]()
    not_utf8.extend(Span("<Credentials>".as_bytes()))
    not_utf8.append(UInt8(0xFF))
    not_utf8.extend(Span("</Credentials>".as_bytes()))
    var transport = ScriptedTransport()
    transport.push_bytes(200, not_utf8)
    _expect(transport, missing, "a body that is not UTF-8")
    var lone = ScriptedTransport()
    lone.push_bytes(200, [UInt8(0xFF)])
    _expect(lone, missing, "a lone 0xFF")


def test_a_credential_needs_a_minute_left() raises:
    """Asserts the margin at its bound: for a lifetime asked of 100 seconds, a credential with 60 seconds left is taken and
    one with 59 is refused, as is one that expired before the clock's now. Catches an off-by-one that hands out a
    credential with less than a minute to live."""
    var too_short = MintError.refused(
        Refusal.answer("the credential expires within a minute or lives less than half of what was asked")
    )
    _ = _mint(_text_answer(200, _credentials(_fields("2027-01-15T08:01:00Z"))), ttl=100)
    for expiration in ["2027-01-15T08:00:59Z", "2027-01-15T07:59:00Z", "2027-01-15T08:00:00Z"]:
        _expect(_text_answer(200, _credentials(_fields(expiration))), too_short, expiration, ttl=100)


def test_a_credential_shorter_than_asked_or_already_expiring_is_refused() raises:
    """Asserts that for an hour asked, a credential of 5 minutes, one of 30 seconds and one of 1799 seconds are refused with
    `the credential expires within a minute or lives less than half of what was asked`; one of exactly half the hour is
    taken, as is one of the hour asked; and for 121 seconds asked (a half of 60.5 s) a credential with 60 s left is
    refused and one with 61 is taken, while for 120 asked 60 is taken. Catches a minter that hands out a credential
    about to die, and a half rounded down."""
    var too_short = MintError.refused(
        Refusal.answer("the credential expires within a minute or lives less than half of what was asked")
    )
    for expiration in ["2027-01-15T08:05:00Z", "2027-01-15T08:00:30Z", "2027-01-15T08:29:59Z"]:
        _expect(_text_answer(200, _credentials(_fields(expiration))), too_short, expiration)
    var half = _mint(_text_answer(200, _credentials(_fields("2027-01-15T08:30:00Z"))))
    assert_equal(half.expires_at_ns, (_START + 1800) * _SEC)
    var full = _mint(_text_answer(200, _credentials(_fields("2027-01-15T09:00:00Z"))))
    assert_equal(full.expires_at_ns, (_START + 3600) * _SEC)
    _expect(_text_answer(200, _credentials(_fields("2027-01-15T08:01:00Z"))), too_short, "60 s of 121 s", ttl=121)
    _ = _mint(_text_answer(200, _credentials(_fields("2027-01-15T08:01:01Z"))), ttl=121)
    _ = _mint(_text_answer(200, _credentials(_fields("2027-01-15T08:01:00Z"))), ttl=120)


def test_an_expiry_the_clock_has_passed_is_refused() raises:
    """Asserts that the clock the minter holds, not the time the answer was scripted at, judges the expiry: an answer
    expiring at 09:00:00Z is taken at 08:00:00Z and refused when the clock reads 09:00:00Z or 09:30:00Z. Catches an expiry
    compared against anything but the injected clock."""
    var body = _credentials(_fields("2027-01-15T09:00:00Z"))
    var too_short = MintError.refused(
        Refusal.answer("the credential expires within a minute or lives less than half of what was asked")
    )
    _ = _mint(_text_answer(200, body))
    for later in [UInt64(3600), UInt64(5400)]:
        var transport = _text_answer(200, body)
        var clock = _clock()
        clock.advance_ns(later * _SEC)
        var minter = _minter(transport, clock)
        var refused = False
        var asked = _ask(3600)
        try:
            _ = minter.mint(asked)
        except e:
            refused = True
            assert_true(e == too_short, String(e))
        assert_true(refused, "an expired credential was handed out at +" + String(later) + " s")


def main() raises:
    test_errors_are_classified_by_code_not_by_message()
    test_every_server_error_status_is_unavailable_and_the_rest_of_the_4xx_are_refused()
    test_an_error_code_is_kept_only_when_it_is_one_to_sixty_four_ascii_letters_and_digits()
    test_a_transport_failure_is_unavailable_with_its_kind()
    test_a_successful_answer_is_read_exactly()
    test_a_successful_answer_is_read_strictly()
    test_a_credential_needs_a_minute_left()
    test_a_credential_shorter_than_asked_or_already_expiring_is_refused()
    test_an_expiry_the_clock_has_passed_is_refused()
    print("test_sts_answer: PASS")
