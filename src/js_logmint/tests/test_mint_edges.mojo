# =============================================================================
# test_mint_edges.mojo: the edges of a mint no Rust test names: the class of an error, a mint key the signer refuses,
# the largest lifetimes and instants a `UInt64` of nanoseconds holds, and the fractions of an expiry.
#
# Rust's `SystemTime` holds instants and lifetimes these tests would overflow; here every one is a `UInt64`, so each
# bound is an explicit rule of the port, and each is asserted at the bound.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from datetime import Timestamp, format_rfc3339

from js_logmint import (
    Bucket,
    Credential,
    EndpointError,
    GrantError,
    LayoutError,
    LogPrefix,
    MintError,
    MintRequest,
    NameError,
    PrefixGrant,
    PresignedPrefixMinter,
    Refusal,
    RoleArn,
    StsEndpoint,
    StsMinter,
    TransportError,
    Unavailable,
)
from js_logmint.fake import FakeMinter, ScriptedTransport

comptime _Sts = StsMinter[ScriptedTransport, ManualClock]
comptime _SEC: UInt64 = 1_000_000_000
comptime _START: UInt64 = 1_800_000_000
comptime _TOO_SHORT = "the credential expires within a minute or lives less than half of what was asked"


def _answer(expiration: String) -> String:
    return (
        "<Credentials><AccessKeyId>ASIAEXAMPLE</AccessKeyId><SecretAccessKey>minted-secret</SecretAccessKey>"
        + "<SessionToken>minted-token</SessionToken><Expiration>"
        + expiration
        + "</Expiration></Credentials>"
    )


def _minter(transport: ScriptedTransport, key: Credential) raises -> _Sts:
    return _Sts(
        transport.copy(),
        ManualClock(start_ns=_START * _SEC),
        StsEndpoint.parse("https://store.example.com", "us-east-1"),
        RoleArn.new("arn:aws:iam::example:role/js-logs"),
        key.copy(),
    )


def _good_key() -> Credential:
    return Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), UInt64(0))


def _ask(ttl: UInt64) raises -> MintRequest:
    return MintRequest(Bucket.new("logs"), LogPrefix.new("a/b"), "host-1", ttl)


def test_a_mint_error_says_whether_retrying_can_help() raises:
    """Asserts that an unavailable error (a transport failure or a status) says `is_unavailable` and a refused one (a
    status or an answer) does not. Catches a caller that must tell a retry from a give-up by the words of the error."""
    assert_true(MintError.unavailable(Unavailable.transport(TransportError.Timeout)).is_unavailable())
    assert_true(MintError.unavailable(Unavailable.status(503, "")).is_unavailable())
    assert_false(MintError.refused(Refusal.status(403, "AccessDenied")).is_unavailable())
    assert_false(MintError.refused(Refusal.answer("why")).is_unavailable())


def test_a_mint_key_the_signer_refuses_is_refused_before_any_call() raises:
    """Asserts that a mint key with an empty secret, and one whose id holds a space, is `Refused` with `the mint key
    cannot sign a request` and nothing is sent. Catches a call made with a signature that cannot be right, and a
    failure of the signer that escapes as an untyped error."""
    var expected = MintError.refused(Refusal.answer("the mint key cannot sign a request"))
    var keys: List[Credential] = [
        Credential("AKIDMINT", "", Optional[String](), UInt64(0)),
        Credential("AKID MINT", "mint-secret-access-key", Optional[String](), UInt64(0)),
    ]
    for key in keys:
        var transport = ScriptedTransport()
        transport.push_text(200, _answer("2027-01-15T09:00:00Z"))
        var minter = _minter(transport, key)
        var asked = _ask(3600)
        var refused = False
        try:
            _ = minter.mint(asked)
        except e:
            refused = True
            assert_true(e == expected, String(e))
        assert_true(refused, "a mint key the signer refuses was used")
        assert_equal(len(transport.sent()), 0)


def test_a_lifetime_no_answer_can_cover_is_refused_as_too_short() raises:
    """Asserts that for a lifetime of `u64::MAX` seconds, whose half no `UInt64` of nanoseconds holds, an answer that
    expires in an hour is `Refused` as too short, and that a fraction of a second beyond nine digits is cut, not
    rounded (`.1234567899` is `.123456789`). Catches a half that wraps round to a small number and lets a short
    credential through."""
    var transport = ScriptedTransport()
    transport.push_text(200, _answer("2027-01-15T09:00:00Z"))
    var minter = _minter(transport, _good_key())
    var asked = _ask(UInt64.MAX)
    var refused = False
    try:
        _ = minter.mint(asked)
    except e:
        refused = True
        assert_true(e == MintError.refused(Refusal.answer(_TOO_SHORT)), String(e))
    assert_true(refused)

    var cut = ScriptedTransport()
    cut.push_text(200, _answer("2027-01-15T09:00:00.1234567899Z"))
    var cutting = _minter(cut, _good_key())
    var credential = cutting.mint(_ask(3600))
    assert_equal(credential.expires_at_ns, (_START + 3600) * _SEC + UInt64(123_456_789))


def test_an_expiry_past_what_nanoseconds_hold_or_before_the_epoch() raises:
    """Asserts that an `Expiration` in the year 9999, which a `UInt64` of nanoseconds cannot hold, is kept as the latest
    instant it can (`u64::MAX`), and that one before the Unix epoch is `Refused` as too short. Catches an expiry that
    wraps to the past, or an expiry before the epoch that is handed out."""
    var far = ScriptedTransport()
    far.push_text(200, _answer("9999-12-31T23:59:59Z"))
    var distant = _minter(far, _good_key())
    assert_equal(distant.mint(_ask(3600)).expires_at_ns, UInt64.MAX)

    var past = ScriptedTransport()
    past.push_text(200, _answer(format_rfc3339(Timestamp(-1, 0))))
    var minter = _minter(past, _good_key())
    var asked = _ask(3600)
    var refused = False
    try:
        _ = minter.mint(asked)
    except e:
        refused = True
        assert_true(e == MintError.refused(Refusal.answer(_TOO_SHORT)), String(e))
    assert_true(refused)


def test_a_clock_too_late_for_a_lifetime_is_refused_by_the_grant_minter() raises:
    """Asserts that the prefix-grant minter refuses, with `no grant can be built for the expiry or the signing key`, a
    request whose lifetime added to the clock's now passes what a `UInt64` of nanoseconds holds (the clock at its
    largest reading and one second asked), and that the fake minter, which has no such refusal, gives the latest
    instant for it. Catches an expiry that wraps to a time in the past."""
    var key = Credential("FAKEKEY1", "fake-signing-secret", Optional[String](), UInt64(0))
    var late = PresignedPrefixMinter[ManualClock](ManualClock(start_ns=UInt64.MAX), key^)
    var asked = _ask(1)
    var refused = False
    try:
        _ = late.mint(asked)
    except e:
        refused = True
        assert_true(
            e == MintError.refused(Refusal.answer("no grant can be built for the expiry or the signing key")),
            String(e),
        )
    assert_true(refused)
    var fake = FakeMinter[ManualClock](ManualClock(start_ns=UInt64.MAX))
    assert_equal(fake.mint(asked).expires_at_ns, UInt64.MAX)
    var long_lived = FakeMinter[ManualClock](ManualClock(start_ns=_START * _SEC))
    assert_equal(long_lived.mint(_ask(UInt64.MAX)).expires_at_ns, UInt64.MAX)


def test_an_answer_cut_inside_a_character_is_not_text() raises:
    """Asserts that an answer whose body holds the first three bytes of a four-byte character (`F0 90 80`, which a lossy
    decoder replaces by one three-byte replacement character, so the lengths agree and only the bytes differ) is `Refused`
    as lacking a well-formed credential. Catches a body taken for text because the decoded text is as long as the body."""
    var body = List[UInt8]()
    body.extend(Span("<Credentials>".as_bytes()))
    body.append(UInt8(0xF0))
    body.append(UInt8(0x90))
    body.append(UInt8(0x80))
    body.extend(Span("</Credentials>".as_bytes()))
    var transport = ScriptedTransport()
    transport.push_bytes(200, body)
    var minter = _minter(transport, _good_key())
    var asked = _ask(3600)
    var refused = False
    try:
        _ = minter.mint(asked)
    except e:
        refused = True
        assert_true(
            e == MintError.refused(Refusal.answer("the answer lacks a well-formed credential")), String(e)
        )
    assert_true(refused)


def test_every_value_compares_by_what_it_holds() raises:
    """Asserts, for the names, the grant, the endpoint and every error, that two values are equal when they hold the same
    and unequal (by `!=` as well as `==`) when any part differs, and that two credentials with no session token are equal.
    Catches an equality that ignores a part, on which a test of a minted value would pass on the wrong one."""
    assert_true(Bucket.new("logs") == Bucket.new("logs") and Bucket.new("logs") != Bucket.new("logs2"))
    assert_true(LogPrefix.new("a") == LogPrefix.new("a") and LogPrefix.new("a") != LogPrefix.new("b"))
    var role = RoleArn.new("arn:aws:iam::example:role/js-logs")
    assert_true(role == RoleArn.new("arn:aws:iam::example:role/js-logs") and role != RoleArn.new("arn:other"))
    assert_true(LayoutError.Prefix == LayoutError.Prefix and LayoutError.Prefix != LayoutError.PrefixTooLong)
    assert_true(NameError.Bucket == NameError.Bucket and NameError.Bucket != NameError.RoleArn)
    assert_true(EndpointError.Path == EndpointError.Path and EndpointError.Path != EndpointError.Query)
    assert_true(GrantError.malformed("a") == GrantError.malformed("a") and GrantError.malformed("a") != GrantError.malformed("b"))
    assert_true(TransportError.Timeout == TransportError.Timeout and TransportError.Timeout != TransportError.TooLarge)
    assert_true(Unavailable.status(500, "") == Unavailable.status(500, "") and Unavailable.status(500, "") != Unavailable.status(501, ""))
    assert_true(Refusal.status(400, "") == Refusal.status(400, "") and Refusal.status(400, "") != Refusal.answer(""))
    var bare = Credential("K", "S", Optional[String](), UInt64(1))
    assert_true(bare == Credential("K", "S", Optional[String](), UInt64(1)))
    var grant = PrefixGrant.new("K", "logs", "a/", _START * _SEC)
    assert_true(grant == PrefixGrant.new("K", "logs", "a/", _START * _SEC))
    assert_true(grant != PrefixGrant.new("K", "logs", "b/", _START * _SEC))
    assert_true(grant != PrefixGrant.new("K", "logs", "a/", (_START + 1) * _SEC))
    assert_true(grant != PrefixGrant.new("L", "logs", "a/", _START * _SEC))
    assert_true(grant != PrefixGrant.new("K", "logz", "a/", _START * _SEC))


def main() raises:
    test_a_mint_error_says_whether_retrying_can_help()
    test_a_mint_key_the_signer_refuses_is_refused_before_any_call()
    test_a_lifetime_no_answer_can_cover_is_refused_as_too_short()
    test_an_expiry_past_what_nanoseconds_hold_or_before_the_epoch()
    test_a_clock_too_late_for_a_lifetime_is_refused_by_the_grant_minter()
    test_an_answer_cut_inside_a_character_is_not_text()
    test_every_value_compares_by_what_it_holds()
    print("test_mint_edges: PASS")
