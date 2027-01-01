# =============================================================================
# test_sts_request.mojo: the one AssumeRole call a mint sends: its shape and its signature.
#
# The port of crates/js-logmint/tests/logmint/sts.rs (`the_sts_request_is_signed_and_well_formed`, `a_refused_call_is_refused`,
# the minter half of `the_sts_endpoint_and_the_minter_print_no_secret`) and the "no request is sent" half of
# presigned.rs `a_mint_no_grant_can_be_built_for_is_refused`. The Rust tests send to js-logstore's fake store, whose STS
# checks the signature with the fake's own SigV4 and answers; that fake is not ported, so the STS here is a
# `ScriptedTransport` that records the request and answers what the test scripts, and the signature is held to
# reference values instead: the `Authorization` of each request below was computed by a separate implementation
# (Python's hmac and hashlib, from the canonical request written out by hand) for the fixed key `AKIDMINT` /
# `mint-secret-access-key`, region `us-east-1`, service `sts` and the time 2027-01-15T08:00:00Z (1800000000 s since the
# epoch), the way the repository's other vectors are made. The signature covers exactly `content-type;host;x-amz-date`
# (no `x-amz-content-sha256` for the STS, as the Rust signer does) and the body's SHA-256.
#
# Cases not ported: the fake STS's own refusals (a key that is not a mint key, and the 14-minute lifetime), which are the
# fake's rules, not the minter's: what the minter does with such an answer is asserted by status and code here and in
# test_sts_answers.mojo; the scripted 403 and 400 below stand for them.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_logmint import (
    Bucket,
    Credential,
    EXPIRY_MARGIN_SECS,
    LogPrefix,
    MintError,
    MintRequest,
    Refusal,
    RoleArn,
    STS_API_VERSION,
    StsEndpoint,
    StsMinter,
    StsRequest,
    policy,
)
from js_logmint.fake import ScriptedTransport

comptime _Sts = StsMinter[ScriptedTransport, ManualClock]
comptime _SEC: UInt64 = 1_000_000_000
comptime _START: UInt64 = 1_800_000_000
comptime _ROLE = "arn:aws:iam::example:role/js-logs"
comptime _URL = "https://store.example.com"
comptime _REGION = "us-east-1"

# The identifiers AWS defines for the STS query API and for the IAM policy language: third-party constants, spelled once.
comptime _API = "2011-06-15"
comptime _POLICY_V = "2012-10-17"

# What the reference signer computed, per request (see the header).
comptime _AUTH_HOST_1 = "AWS4-HMAC-SHA256 Credential=AKIDMINT/20270115/us-east-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=7904c3d1ed42f78f9f3a1ec26eb2903e35f1d8a4ec621c358a4fe49cf7ddd465"
comptime _AUTH_HOST_A = "AWS4-HMAC-SHA256 Credential=AKIDMINT/20270115/us-east-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=cea995ae60b849bfaacd57d9d2c529ecbc4a66b830227f37fee1e923d11bc7ef"
comptime _AUTH_EMPTY_PREFIX = "AWS4-HMAC-SHA256 Credential=AKIDMINT/20270115/us-east-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=8fd9b772d421420f3ec88a66f02108ee6f044495907bd9fe09066a17fe0df3b1"
comptime _AUTH_LATER = "AWS4-HMAC-SHA256 Credential=AKIDMINT/20270115/us-east-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=b4d7c57f8cfd155b9a6bde7b07279e5142ddca82eb89d93e8d528ee43eba71cd"
comptime _AUTH_LONG_HOST = "AWS4-HMAC-SHA256 Credential=AKIDMINT/20270115/us-east-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=f842911fca15679245fdff6aca3a0114244d66d06b31413b6b308966b6485806"
comptime _AUTH_PORT = "AWS4-HMAC-SHA256 Credential=AKIDMINT/20270115/us-east-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=106ee75d1c94d4a92d87fef5802a6334ff77e3e451a6c994ba47ce574099240d"

comptime _LONG_HOST = "host-1.example/with spaces:and*stars and far more than sixty-four bytes in all"


def _answer(expiration: String) -> String:
    return (
        "<AssumeRoleResponse><AssumeRoleResult><Credentials><AccessKeyId>ASIAEXAMPLE</AccessKeyId>"
        + "<SecretAccessKey>minted-secret</SecretAccessKey><SessionToken>minted-token</SessionToken>"
        + "<Expiration>"
        + expiration
        + "</Expiration></Credentials></AssumeRoleResult></AssumeRoleResponse>"
    )


def _mint_key() -> Credential:
    return Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), _START * _SEC + 86_400 * _SEC)


def _minter(
    transport: ScriptedTransport, clock: ManualClock, url: String = _URL, region: String = _REGION
) raises -> _Sts:
    return _Sts(transport.copy(), clock.copy(), StsEndpoint.parse(url, region), RoleArn.new(_ROLE), _mint_key())


def _request(prefix: String, host: String, ttl: UInt64 = 3600) raises -> MintRequest:
    return MintRequest(Bucket.new("logs"), LogPrefix.new(prefix), host, ttl)


def _header(request: StsRequest, name: String) -> Optional[String]:
    for i in range(len(request.headers)):
        if request.headers[i].name.lower() == name:
            return Optional[String](request.headers[i].value)
    return Optional[String]()


def _header_names(request: StsRequest) -> List[String]:
    var out = List[String]()
    for i in range(len(request.headers)):
        out.append(request.headers[i].name.lower())
    return out^


def _decode(text: String) raises -> String:
    """`text` with each `%XX` replaced by its byte."""
    var bytes = text.as_bytes()
    var out = List[UInt8]()
    var i = 0
    while i < len(bytes):
        if bytes[i] == UInt8(ord("%")):
            var hex = String(StringSlice(unsafe_from_utf8=bytes[i + 1 : i + 3]))
            out.append(UInt8(atol(hex, 16)))
            i += 3
        else:
            out.append(bytes[i])
            i += 1
    return String(unsafe_from_utf8=Span(out))


def _form(request: StsRequest) raises -> List[List[String]]:
    """The form fields of the request's body, decoded, in their order, as [name, value] pairs."""
    var fields = List[List[String]]()
    for pair in request.body.split("&"):
        var cut = pair.find("=").or_else(-1)
        var whole = String(pair)
        fields.append([_decode(String(whole[byte=0:cut])), _decode(String(whole[byte = cut + 1 : whole.byte_length()]))])
    return fields^


def _field(request: StsRequest, name: String) raises -> String:
    for pair in _form(request):
        if pair[0] == name:
            return pair[1]
    raise Error("no form field " + name)


def _expected_body(session: String, seconds: String, prefix_encoded: String) -> String:
    """The body as the reference signer wrote it: every value percent-encoded (upper-case hex, `/` as `%2F`)."""
    return (
        "Action=AssumeRole&Version="
        + _API
        + "&RoleArn=arn%3Aaws%3Aiam%3A%3Aexample%3Arole%2Fjs-logs&RoleSessionName="
        + session
        + "&DurationSeconds="
        + seconds
        + "&Policy=%7B%22Statement%22%3A%5B%7B%22Action%22%3A%5B%22s3%3APutObject%22%2C%22s3%3ADeleteObject%22%5D%2C"
        + "%22Effect%22%3A%22Allow%22%2C%22Resource%22%3A%22arn%3Aaws%3As3%3A%3A%3Alogs%2F"
        + prefix_encoded
        + session
        + "%2F%2A%22%7D%5D%2C%22Version%22%3A%22"
        + _POLICY_V
        + "%22%7D"
    )


def _send_one(host: String, prefix: String) raises -> StsRequest:
    var transport = ScriptedTransport()
    transport.push_text(200, _answer("2027-01-15T09:00:00Z"))
    var minter = _minter(transport, ManualClock(start_ns=_START * _SEC))
    _ = minter.mint(_request(prefix, host))
    var sent = transport.sent()
    assert_equal(len(sent), 1)
    return sent[0].copy()


def test_the_sts_request_is_signed_and_well_formed() raises:
    """Asserts the one request a mint sends: a `POST` to `https://store.example.com/` with the headers
    `content-type: application/x-www-form-urlencoded`, `host`, `x-amz-date: 20270115T080000Z` and `authorization`, in
    that order and no other (no `x-amz-content-sha256`, no `x-amz-security-token` for a key with no token); the form
    fields `Action`, `Version`, `RoleArn`, `RoleSessionName`, `DurationSeconds` and `Policy`, in that order, with exactly
    the values of the call (the API version, the role, `js-` and the first 32 hex digits of the agent id's SHA-256, the
    lifetime in seconds, and the session policy of the host's own prefix); the whole body as the reference signer
    percent-encoded it, so it holds only unreserved bytes, `=`, `&` and `%`; and an `Authorization` equal to the
    Signature Version 4 a separate implementation (Python's hmac) computed for that request. Catches an unsigned request,
    one signed for another service, header set or time, an unencoded `Policy`, and a wrong action or version."""
    assert_equal(STS_API_VERSION, _API)
    assert_equal(EXPIRY_MARGIN_SECS, UInt64(60))
    var call = _send_one("host-1", "a/b")
    assert_equal(call.method, "POST")
    assert_equal(call.url, "https://store.example.com/")
    var names = _header_names(call)
    assert_equal(len(names), 4)
    assert_equal(names[0], "content-type")
    assert_equal(names[1], "host")
    assert_equal(names[2], "x-amz-date")
    assert_equal(names[3], "authorization")
    assert_equal(_header(call, "content-type").value(), "application/x-www-form-urlencoded")
    assert_equal(_header(call, "host").value(), "store.example.com")
    assert_equal(_header(call, "x-amz-date").value(), "20270115T080000Z")
    assert_false(Bool(_header(call, "x-amz-content-sha256")))
    assert_false(Bool(_header(call, "x-amz-security-token")))
    assert_equal(_header(call, "authorization").value(), _AUTH_HOST_1)

    var session = String("js-4a1796ac493525ff45c4e74eef19d7a3")
    assert_equal(session.byte_length(), 35)
    var asked = _request("a/b", "host-1")
    var the_policy = policy(asked.bucket, asked.host_prefix())
    assert_true(String("arn:aws:s3:::logs/a/b/") + session + "/*" in the_policy)
    assert_true(_POLICY_V in the_policy)
    var fields = _form(call)
    var names_in_order: List[String] = ["Action", "Version", "RoleArn", "RoleSessionName", "DurationSeconds", "Policy"]
    var values_in_order: List[String] = ["AssumeRole", _API, _ROLE, session, "3600", the_policy]
    assert_equal(len(fields), 6)
    for i in range(6):
        assert_equal(fields[i][0], names_in_order[i])
        assert_equal(fields[i][1], values_in_order[i])
    assert_equal(call.body, _expected_body(session, "3600", "a%2Fb%2F"))
    for byte in call.body.as_bytes():
        var c = Int(byte)
        var plain = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
        assert_true(plain or c == 45 or c == 46 or c == 95 or c == 126 or c == 61 or c == 38 or c == 37, call.body)


def test_the_signature_is_fixed_by_the_host_the_prefix_and_the_endpoint() raises:
    """Asserts the `Authorization` of three more requests against the reference values a separate implementation
    computed: host `host-a` (another session name and policy, so another signature), host `host-1` with no log prefix
    (the resource is the host's segment at the bucket root), and an endpoint with a port (`https://sts.example.com:8443`:
    the signed host and the sent `host` header carry the port, and the URL is `https://sts.example.com:8443/`). Catches a
    signature over the wrong body or the wrong host."""
    assert_equal(_header(_send_one("host-a", "a/b"), "authorization").value(), _AUTH_HOST_A)
    var bare = _send_one("host-1", "")
    assert_equal(_header(bare, "authorization").value(), _AUTH_EMPTY_PREFIX)
    assert_equal(bare.body, _expected_body("js-4a1796ac493525ff45c4e74eef19d7a3", "3600", ""))

    var transport = ScriptedTransport()
    transport.push_text(200, _answer("2027-01-15T09:00:00Z"))
    var minter = _minter(transport, ManualClock(start_ns=_START * _SEC), url="https://sts.example.com:8443")
    _ = minter.mint(_request("a/b", "host-1"))
    var call = transport.sent()[0].copy()
    assert_equal(call.url, "https://sts.example.com:8443/")
    assert_equal(_header(call, "host").value(), "sts.example.com:8443")
    assert_equal(_header(call, "authorization").value(), _AUTH_PORT)


def test_an_agent_id_longer_than_sts_takes_is_named_by_its_digest() raises:
    """Asserts that an agent id of 77 bytes with spaces, a `/`, a `:` and a `*` becomes the 35-byte session name
    `js-a343331483781e01c6f34fa99f95d4ca` (the digest a separate implementation computed), that the policy's resource
    names the same segment, that the id itself appears nowhere in the body, and that the signature is the reference's.
    Catches an id sent as the session name, which STS refuses, or in a policy, which it could widen."""
    var call = _send_one(_LONG_HOST, "a/b")
    var session = String("js-a343331483781e01c6f34fa99f95d4ca")
    assert_equal(_field(call, "RoleSessionName"), session)
    assert_true(String("arn:aws:s3:::logs/a/b/") + session + "/*" in _field(call, "Policy"))
    assert_equal(call.body, _expected_body(session, "3600", "a%2Fb%2F"))
    assert_false("sixty-four" in call.body)
    assert_false("sixty-four" in _decode(call.body))
    assert_equal(_header(call, "authorization").value(), _AUTH_LONG_HOST)


def test_the_signing_time_is_the_clocks() raises:
    """Asserts that the request is signed at the minter's clock when the mint is asked: after the clock moves 90 seconds,
    `x-amz-date` is `20270115T080130Z` and the `Authorization` is the reference value for that time; the credential
    scope's date stays `20270115`. Catches a signature at the time the minter was made, or at the machine's clock."""
    var transport = ScriptedTransport()
    transport.push_text(200, _answer("2027-01-15T09:01:30Z"))
    var clock = ManualClock(start_ns=_START * _SEC)
    var minter = _minter(transport, clock)
    clock.advance_ns(90 * _SEC)
    _ = minter.mint(_request("a/b", "host-1"))
    var call = transport.sent()[0].copy()
    assert_equal(_header(call, "x-amz-date").value(), "20270115T080130Z")
    assert_equal(_header(call, "authorization").value(), _AUTH_LATER)


def test_the_scope_names_the_region_and_a_session_token_is_signed() raises:
    """Asserts that the credential scope is `<date>/<region>/sts/aws4_request` for the endpoint's region (`eu-west-1`),
    differing from the `us-east-1` signature of the same request; and that a mint key with a session token sends it as
    `x-amz-security-token` and signs it, so the signed headers are `content-type;host;x-amz-date;x-amz-security-token`.
    Catches a call signed for the wrong region, or a temporary mint key whose token is not sent."""
    var transport = ScriptedTransport()
    transport.push_text(200, _answer("2027-01-15T09:00:00Z"))
    var minter = _minter(transport, ManualClock(start_ns=_START * _SEC), region="eu-west-1")
    _ = minter.mint(_request("a/b", "host-1"))
    var auth = _header(transport.sent()[0], "authorization").value()
    assert_true("Credential=AKIDMINT/20270115/eu-west-1/sts/aws4_request, SignedHeaders=content-type;host;x-amz-date, Signature=" in auth)
    assert_true(auth != _AUTH_HOST_1)

    var with_token = ScriptedTransport()
    with_token.push_text(200, _answer("2027-01-15T09:00:00Z"))
    var key = Credential("ASIATEMP", "temp-secret", Optional[String]("temp-session-token"), _START * _SEC + 86_400 * _SEC)
    var clock = ManualClock(start_ns=_START * _SEC)
    var temporary = _Sts(with_token.copy(), clock.copy(), StsEndpoint.parse(_URL, _REGION), RoleArn.new(_ROLE), key^)
    _ = temporary.mint(_request("a/b", "host-1"))
    var call = with_token.sent()[0].copy()
    assert_equal(_header(call, "x-amz-security-token").value(), "temp-session-token")
    var signed = _header(call, "authorization").value()
    assert_true("Credential=ASIATEMP/20270115/us-east-1/sts/aws4_request" in signed)
    assert_true("SignedHeaders=content-type;host;x-amz-date;x-amz-security-token," in signed)
    assert_false("temp-secret" in signed)


def test_a_mint_sends_one_request_and_never_retries() raises:
    """Asserts that a mint sends exactly one request even when the STS answers 503 (the caller owns retry and backoff),
    and that a second mint sends a second. Catches a minter that retries on its own."""
    var transport = ScriptedTransport()
    transport.push_text(503, "<Error><Code>ServiceUnavailable</Code></Error>")
    transport.push_text(200, _answer("2027-01-15T09:00:00Z"))
    var minter = _minter(transport, ManualClock(start_ns=_START * _SEC))
    var failed = False
    try:
        _ = minter.mint(_request("a/b", "host-1"))
    except _:
        failed = True
    assert_true(failed)
    assert_equal(len(transport.sent()), 1)
    _ = minter.mint(_request("a/b", "host-1"))
    assert_equal(len(transport.sent()), 2)


def test_a_refused_call_is_refused() raises:
    """Asserts that the answers an STS gives to a call it will not take come back `Refused` with their status and code: a
    403 `AccessDenied` (a key that may not assume the role) and a 400 `ValidationError` for a lifetime of 14 minutes,
    whose request carries `DurationSeconds=840`. Catches a refusal read as a credential."""
    var transport = ScriptedTransport()
    transport.push_text(403, "<ErrorResponse><Error><Code>AccessDenied</Code></Error></ErrorResponse>")
    transport.push_text(400, "<ErrorResponse><Error><Code>ValidationError</Code></Error></ErrorResponse>")
    var minter = _minter(transport, ManualClock(start_ns=_START * _SEC))
    var first = False
    var first_ask = _request("a/b", "host-1")
    try:
        _ = minter.mint(first_ask)
    except e:
        first = True
        assert_true(e == MintError.refused(Refusal.status(403, "AccessDenied")), String(e))
    assert_true(first)
    var second = False
    var second_ask = _request("a/b", "host-1", ttl=14 * 60)
    try:
        _ = minter.mint(second_ask)
    except e:
        second = True
        assert_true(e == MintError.refused(Refusal.status(400, "ValidationError")), String(e))
    assert_true(second)
    assert_equal(_field(transport.sent()[1], "DurationSeconds"), "840")


def test_the_largest_lifetime_is_sent_as_it_is() raises:
    """Asserts that a lifetime of `u64::MAX` seconds is sent as `DurationSeconds=18446744073709551615` (the STS refuses it;
    the minter does not clamp or wrap it), and that the refusal comes back with its status and code. Catches a lifetime
    that overflows on its way to the form."""
    var transport = ScriptedTransport()
    transport.push_text(400, "<ErrorResponse><Error><Code>ValidationError</Code></Error></ErrorResponse>")
    var minter = _minter(transport, ManualClock(start_ns=_START * _SEC))
    var refused = False
    var largest = _request("a/b", "host-1", ttl=UInt64.MAX)
    try:
        _ = minter.mint(largest)
    except e:
        refused = True
        assert_true(e == MintError.refused(Refusal.status(400, "ValidationError")), String(e))
    assert_true(refused)
    assert_equal(_field(transport.sent()[0], "DurationSeconds"), "18446744073709551615")


def test_a_log_prefix_with_no_room_for_the_host_is_refused_before_any_call() raises:
    """Asserts that a request whose log prefix leaves no room for the host's segment is `Refused` with the text `the host's
    prefix is longer than the object layout allows`, and that nothing was sent. Catches a call made for a policy the
    layout refuses."""
    var transport = ScriptedTransport()
    var minter = _minter(transport, ManualClock(start_ns=_START * _SEC))
    var long_prefix = String("")
    for _ in range(500):
        long_prefix += "p"
    var crowded = MintRequest(Bucket.new("logs"), LogPrefix.new(long_prefix), "host-a", UInt64(3600))
    var refused = False
    try:
        _ = minter.mint(crowded)
    except e:
        refused = True
        assert_true(
            e == MintError.refused(Refusal.answer("the host's prefix is longer than the object layout allows")),
            String(e),
        )
    assert_true(refused)
    assert_equal(len(transport.sent()), 0)


def test_the_minter_prints_no_secret() raises:
    """Asserts that the text of a minter names the mint key's id and the role and never the key's secret or session token,
    for a key with a token and one without. Catches a secret printed by a log line of the caller."""
    var clock = ManualClock(start_ns=_START * _SEC)
    var shown = String(_minter(ScriptedTransport(), clock))
    assert_true("AKIDMINT" in shown, shown)
    assert_true(_ROLE in shown, shown)
    assert_false("mint-secret-access-key" in shown, shown)
    var key = Credential("ASIATEMP", "temp-secret", Optional[String]("temp-session-token"), _START * _SEC)
    var temporary = _Sts(
        ScriptedTransport(), clock.copy(), StsEndpoint.parse(_URL, _REGION), RoleArn.new(_ROLE), key^
    )
    var temp_shown = String(temporary)
    assert_true("ASIATEMP" in temp_shown, temp_shown)
    assert_false("temp-secret" in temp_shown, temp_shown)
    assert_false("temp-session-token" in temp_shown, temp_shown)


def main() raises:
    test_the_sts_request_is_signed_and_well_formed()
    test_the_signature_is_fixed_by_the_host_the_prefix_and_the_endpoint()
    test_an_agent_id_longer_than_sts_takes_is_named_by_its_digest()
    test_the_signing_time_is_the_clocks()
    test_the_scope_names_the_region_and_a_session_token_is_signed()
    test_a_mint_sends_one_request_and_never_retries()
    test_a_refused_call_is_refused()
    test_the_largest_lifetime_is_sent_as_it_is()
    test_a_log_prefix_with_no_room_for_the_host_is_refused_before_any_call()
    test_the_minter_prints_no_secret()
    print("test_sts_reques: PASS")
