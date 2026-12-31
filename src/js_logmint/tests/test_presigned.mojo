# =============================================================================
# test_presigned.mojo: the prefix grant and the minter of a store with no STS.
#
# The port of crates/js-logmint/tests/logmint/presigned.rs (`a_grant_covers_the_prefix_the_sts_minter_names_until_now_plus_the_lifetime`,
# `two_hosts_get_disjoint_prefixes`, `a_mint_no_grant_can_be_built_for_is_refused`) and of the mint side of
# crates/js-logstore/tests/logstore/presigned.rs (`a_grant_writes_its_token_and_derives_its_credential`, the
# `PrefixGrant::new` half of `a_grant_refuses_each_malformed_field_and_token`).
#
# The reference values (the key id `JSPP` and the first 32 hex digits of the token's SHA-256, the secret as the hex
# HMAC-SHA256 of the token under the signing secret) were computed by a separate implementation (Python's hashlib and
# hmac), as the Rust test computes them with its own hmac and sha2 crates; they are not taken from the code under test.
# The expiry of a grant is `expires_at_ns` (nanoseconds since the Unix epoch) cut down to the whole second.
#
# Cases not ported, with the reason: `PrefixGrant::parse`, `check` and `PrefixSigner` (the store side, which stays for
# js-logstore's port: the token's read-back, the refusal of a token, the signer's refusals and presigned URLs), and
# presigned.rs's last test, `a_jobs_log_written_with_a_grant_lands_under_its_hosts_prefix_and_reads_back`, which runs
# the signer against js-logstore's fake store; the three expiries before the epoch of `a_grant_refuses...` (a `UInt64`
# time has none). What of it concerns the mint, the prefix the grant covers, is held here and in test_scope.mojo.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_logmint import (
    Bucket,
    Credential,
    GRANT_KEY_ID_PREFIX,
    GRANT_TOKEN_VERSION,
    GrantError,
    LogPrefix,
    MAX_SIGNING_KEY_ID_LEN,
    MintError,
    MintRequest,
    PrefixGrant,
    PresignedPrefixMinter,
    Refusal,
    grant_key_id,
)

comptime _SEC: UInt64 = 1_000_000_000
comptime _START: UInt64 = 1_800_000_000
comptime _NO_GRANT = "no grant can be built for the expiry or the signing key"
comptime _TOO_LONG = "the host's prefix is longer than the object layout allows"


def _rep(piece: String, count: Int) -> String:
    var out = String("")
    for _ in range(count):
        out += piece
    return out^


def _request(prefix: String, host: String, ttl: UInt64 = 3600) raises -> MintRequest:
    return MintRequest(Bucket.new("logs"), LogPrefix.new(prefix), host, ttl)


def _signing_key() -> Credential:
    return Credential("FAKEKEY1", "fake-signing-secret", Optional[String](), UInt64(0))


def _minter(clock: ManualClock) -> PresignedPrefixMinter[ManualClock]:
    return PresignedPrefixMinter[ManualClock](clock.copy(), _signing_key())


def _malformed(
    key: String, bucket: String, prefix: String, expires_at_ns: UInt64, what: String
) raises:
    try:
        _ = PrefixGrant.new(key, bucket, prefix, expires_at_ns)
    except e:
        assert_true(e == GrantError.malformed(what), "'" + key + "' '" + bucket + "' '" + prefix + "': " + String(e))
        return
    raise Error("accepted: '" + key + "' '" + bucket + "' '" + prefix + "'")


def _no_grant(mut minter: PresignedPrefixMinter[ManualClock], request: MintRequest, why: String) raises:
    try:
        _ = minter.mint(request.copy())
    except e:
        assert_true(e == MintError.refused(Refusal.answer(why)), String(e))
        return
    raise Error("minted a credential where none can be built")


def test_a_grant_writes_its_token_and_derives_its_credential() raises:
    """Asserts the token's exact form, `jspp1:SIGNKEY1:logs:1800003600:a/b/js-host1/`, the accessors, and the credential
    derived from it, as a separate implementation computed it: the access key id `JSPP` and the first 32 hex digits of the
    token's SHA-256, the secret the hex HMAC-SHA256 of the token under the signing secret, the session token the token,
    and the expiry the grant's; another signing secret derives another secret and the same key id; an expiry with a
    fraction of a second is cut down to the whole second. Catches a secret derived from anything but the token, and an
    expiry rounded up."""
    assert_equal(GRANT_TOKEN_VERSION, "jspp1")
    assert_equal(GRANT_KEY_ID_PREFIX, "JSPP")
    var expires = (_START + 3600) * _SEC
    var grant = PrefixGrant.new("SIGNKEY1", "logs", "a/b/js-host1/", expires)
    var token = String("jspp1:SIGNKEY1:logs:1800003600:a/b/js-host1/")
    assert_equal(grant.token(), token)
    assert_equal(grant.signing_key_id(), "SIGNKEY1")
    assert_equal(grant.bucket(), "logs")
    assert_equal(grant.prefix(), "a/b/js-host1/")
    assert_equal(grant.expires_at_secs(), _START + 3600)
    var credential = grant.credential("signing-secret")
    assert_equal(credential.access_key_id, "JSPPb1f4b4a4918d7403bad53b07540976e1")
    assert_equal(credential.access_key_id, grant_key_id(token))
    assert_equal(credential.secret_access_key, "eb5087ab24c518388ebf50c34e3b01ec7853ad341c5ed73484a5f36bff10dc67")
    assert_equal(credential.session_token.value(), token)
    assert_equal(credential.expires_at_ns, expires)
    var other = grant.credential("other-secret")
    assert_equal(other.secret_access_key, "d5ea53ee9e70e119e400060b6b64d16a8225162da9467f0498f3925ccbce7a1d")
    assert_equal(other.access_key_id, credential.access_key_id)
    assert_true(other != credential)
    var cut = PrefixGrant.new("SIGNKEY1", "logs", "a/b/js-host1/", expires + UInt64(999_000_000))
    assert_equal(cut.token(), token)
    assert_equal(cut.expires_at_secs(), _START + 3600)
    assert_true(cut == grant)


def test_a_grant_refuses_each_malformed_field() raises:
    """Asserts every refusal of a grant's fields, each `not a prefix grant: <field>`: a signing key id that is empty, of 129
    bytes, or not letters and digits (`SIGN-KEY`, `SIGN:KEY`); a bucket of 2 bytes, with an upper-case letter or a `:`; a
    prefix that is empty, `/`, without its trailing `/`, with an empty, `.` or `..` segment, a `*`, a `:`, or of 513 bytes
    before its `/`; an expiry under one whole second after the epoch (0 and 999999999 ns). A key id of 128 bytes, a
    prefix of exactly 512 bytes before its `/`, a bucket with `.` and `-` and an expiry of one whole second are taken.
    Catches a grant whose prefix could widen its scope."""
    assert_equal(MAX_SIGNING_KEY_ID_LEN, 128)
    var expiry = _START * _SEC
    for key in ["", _rep("k", 129), "SIGN-KEY", "SIGN:KEY"]:
        _malformed(key, "logs", "a/b/js-host1/", expiry, "the signing key id")
    for bucket in ["ab", "Logs", "lo:gs"]:
        _malformed("K", bucket, "a/b/js-host1/", expiry, "the bucket")
    for prefix in ["", "/", "a/b", "a//b/", "./", "a/../", "a/*/", "a:b/", _rep("p", 513) + "/"]:
        _malformed("K", "logs", prefix, expiry, "the prefix")
    for at in [UInt64(0), UInt64(999_999_999)]:
        _malformed("K", "logs", "a/b/js-host1/", at, "the expiry")
    assert_equal(PrefixGrant.new(_rep("k", 128), "logs", "a/", expiry).signing_key_id(), _rep("k", 128))
    assert_equal(PrefixGrant.new("K", "logs", _rep("p", 512) + "/", expiry).prefix(), _rep("p", 512) + "/")
    assert_equal(PrefixGrant.new("K", "l0.g-s", "a/", expiry).bucket(), "l0.g-s")
    assert_equal(PrefixGrant.new("K", "logs", "a/", UInt64(1_000_000_000)).expires_at_secs(), UInt64(1))
    assert_equal(String(GrantError.malformed("the prefix")), "not a prefix grant: the prefix")


def test_a_grant_covers_the_prefix_the_sts_minter_names_until_now_plus_the_lifetime() raises:
    """Asserts that the prefix-grant minter, for `credentials = "presigned_prefix"`, grants host A exactly its own prefix
    `a/b/js-c151e392ca52d573f45b9de84af4e5a1/` (the one `MintRequest.host_prefix` gives, and the STS minter's policy
    resource, test_scope.mojo), derived from the minter's signing key, in the request's bucket, expiring at the
    clock's now plus the lifetime asked: an hour, and 15 minutes after the clock has moved by a second and a half (cut down
    to the whole second, 1800000901); with the credential a separate implementation computed for that token. Catches a
    minter whose prefix differs from the STS one and an expiry read from anything but the clock."""
    var clock = ManualClock(start_ns=_START * _SEC)
    var minter = _minter(clock)
    var credential = minter.mint(_request("a/b", "host-a"))
    var token = String("jspp1:FAKEKEY1:logs:1800003600:a/b/js-c151e392ca52d573f45b9de84af4e5a1/")
    assert_equal(credential.session_token.value(), token)
    assert_equal(credential.access_key_id, "JSPPdb197ace6fb96961841c0c38333681c0")
    assert_equal(credential.secret_access_key, "6dabcbbd619410fe4177b2df9de81c74386e74b65f0cdf1e660f245fd283b4d8")
    assert_equal(credential.expires_at_ns, (_START + 3600) * _SEC)

    clock.advance_ns(1_500_000_000)
    var short = minter.mint(_request("a/b", "host-a", ttl=15 * 60))
    assert_equal(
        short.session_token.value(), "jspp1:FAKEKEY1:logs:1800000901:a/b/js-c151e392ca52d573f45b9de84af4e5a1/"
    )
    assert_equal(short.access_key_id, "JSPP8b5398f29197d5eef84ef121fed1ebc6")
    assert_equal(short.secret_access_key, "f186f30efa59535bba59c93bee298c27c39d6d94dc85bdc39f597e0c9bf38c39")
    assert_equal(short.expires_at_ns, (_START + 901) * _SEC)


def test_a_grant_for_no_log_prefix_covers_the_hosts_segment_at_the_bucket_root() raises:
    """Asserts that with the empty log prefix the grant's prefix is the host's segment and a `/`, as the reference
    implementation computed the credential for it. Catches a leading `/` or a missing `/`."""
    var minter = _minter(ManualClock(start_ns=_START * _SEC))
    var credential = minter.mint(_request("", "host-a"))
    assert_equal(
        credential.session_token.value(), "jspp1:FAKEKEY1:logs:1800003600:js-c151e392ca52d573f45b9de84af4e5a1/"
    )
    assert_equal(credential.access_key_id, "JSPP5248a42a9ea96edb554c1370be2603a4")
    assert_equal(credential.secret_access_key, "f6b12cfed6b35bfe82dd2affca3873f1a2dc3128f08845ada5d44445622acc0e")


def test_two_hosts_get_disjoint_prefixes() raises:
    """Asserts that hosts A and B get grants of different prefixes, neither a prefix of the other, under the same log
    prefix (host B's token is the reference one), and that the same host gets the same credential again. Catches a
    grant scoped to the log prefix, which would let one host write the other's jobs."""
    var minter = _minter(ManualClock(start_ns=_START * _SEC))
    var a = minter.mint(_request("a/b", "host-a"))
    var b = minter.mint(_request("a/b", "host-b"))
    var again = minter.mint(_request("a/b", "host-a"))
    assert_equal(b.session_token.value(), "jspp1:FAKEKEY1:logs:1800003600:a/b/js-86947d14af56749fd78468458cc3c987/")
    assert_equal(b.access_key_id, "JSPPfd19844c1ef70ad85dd479d439f2daa2")
    assert_true(a != b)
    var a_prefix = String("a/b/js-c151e392ca52d573f45b9de84af4e5a1/")
    var b_prefix = String("a/b/js-86947d14af56749fd78468458cc3c987/")
    assert_true(not a_prefix.startswith(b_prefix) and not b_prefix.startswith(a_prefix))
    assert_true(again == a)


def test_a_mint_no_grant_can_be_built_for_is_refused() raises:
    """Asserts the refusals: a log prefix with no room for a host's segment is `Refused` with `the host's prefix is longer
    than the object layout allows`; a lifetime past what the clock holds (`u64::MAX` seconds), a lifetime that ends
    before the first whole second after the epoch (the clock at 0 and a lifetime of 0), and a signing key whose id a grant
    cannot carry (`odd key`) are `Refused` with `no grant can be built for the expiry or the signing key`; a lifetime of one
    second from the epoch is taken. Catches a grant built over a prefix the layout refuses, and an expiry that wraps."""
    var clock = ManualClock(start_ns=_START * _SEC)
    var minter = _minter(clock)
    var crowded = MintRequest(Bucket.new("logs"), LogPrefix.new(_rep("p", 500)), "host-a", UInt64(3600))
    _no_grant(minter, crowded, _TOO_LONG)
    _no_grant(minter, _request("a/b", "host-a", ttl=UInt64.MAX), _NO_GRANT)
    var odd_key = Credential("odd key", "odd-secret", Optional[String](), UInt64(0))
    var odd = PresignedPrefixMinter[ManualClock](clock.copy(), odd_key^)
    _no_grant(odd, _request("a/b", "host-a"), _NO_GRANT)
    var at_epoch = _minter(ManualClock(start_ns=UInt64(0)))
    _no_grant(at_epoch, _request("a/b", "host-a", ttl=0), _NO_GRANT)
    var one = at_epoch.mint(_request("a/b", "host-a", ttl=1))
    assert_equal(one.session_token.value(), "jspp1:FAKEKEY1:logs:1:a/b/js-c151e392ca52d573f45b9de84af4e5a1/")
    assert_equal(one.expires_at_ns, _SEC)


def test_the_minter_names_its_key_id_and_never_its_secret() raises:
    """Asserts that the text of the minter is `PresignedPrefixMinter { key: Credential { access_key_id: "odd key", .. }, ..
    }`, which names the key id and never the secret. Catches a signing secret printed."""
    var odd_key = Credential("odd key", "odd-secret", Optional[String]("odd-token"), UInt64(0))
    var odd = PresignedPrefixMinter[ManualClock](ManualClock(start_ns=_START * _SEC), odd_key^)
    var shown = String(odd)
    assert_equal(shown, 'PresignedPrefixMinter { key: Credential { access_key_id: "odd key", .. }, .. }')
    assert_true("odd-secret" not in shown and "odd-token" not in shown)


def test_the_signing_keys_token_and_expiry_are_not_read() raises:
    """Asserts that a signing key carrying a session token and an expiry of its own mints the same credential as one
    without: only its id and its secret derive a grant. Catches a grant that depends on the key's expiry or token."""
    var base = _minter(ManualClock(start_ns=_START * _SEC))
    var plain = base.mint(_request("a/b", "host-a"))
    var keyed = Credential("FAKEKEY1", "fake-signing-secret", Optional[String]("some-token"), UInt64(5))
    var minter = PresignedPrefixMinter[ManualClock](ManualClock(start_ns=_START * _SEC), keyed^)
    assert_true(minter.mint(_request("a/b", "host-a")) == plain)


def main() raises:
    test_a_grant_writes_its_token_and_derives_its_credential()
    test_a_grant_refuses_each_malformed_field()
    test_a_grant_covers_the_prefix_the_sts_minter_names_until_now_plus_the_lifetime()
    test_a_grant_for_no_log_prefix_covers_the_hosts_segment_at_the_bucket_root()
    test_two_hosts_get_disjoint_prefixes()
    test_a_mint_no_grant_can_be_built_for_is_refused()
    test_the_minter_names_its_key_id_and_never_its_secret()
    test_the_signing_keys_token_and_expiry_are_not_read()
    print("test_presigne: PASS")
