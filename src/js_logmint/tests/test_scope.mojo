# =============================================================================
# test_scope.mojo: what a minted credential is scoped to, whichever minter minted it.
#
# The port of the scoping logic of crates/js-logmint/tests/logmint/scope.rs
# (`a_minted_credential_works_under_its_hosts_prefix_and_nowhere_else`): the STS minter, the fake minter and the
# prefix-grant minter all scope a host's credential to the host's own prefix. The Rust test runs each credential against
# js-logstore's fake store (puts, deletes, gets and lists under and around the prefix); that store is not ported, so each
# minter's scope is read from what it hands out: the STS minter's `Policy` form field, the fake minter's policy text
# (its session token) and the grant's prefix (the prefix field of the prefix-grant minter's token), each reduced to the
# prefix pattern it names, and the keys of the Rust test (`a/b/js-<hash>/job-1/stdout.log` and the keys around it) are
# matched against that pattern with the rule S3 applies to a resource that ends in `*`: a key is covered when it begins
# with the pattern.
#
# Cases not ported, with the reason: the puts, deletes, gets and lists against the fake store, and `AccessDenied` for a
# read or a list (the store's, js-logstore's fake); a policy allows only put and delete, which test_policy.mojo holds by
# the whole text.
# =============================================================================

from std.testing import assert_equal, assert_true

from clock import ManualClock

from js_logmint import (
    Bucket,
    Credential,
    LogPrefix,
    MintRequest,
    Minter,
    PresignedPrefixMinter,
    RoleArn,
    StsEndpoint,
    StsMinter,
    host_prefix,
    policy,
)
from js_logmint.fake import FakeMinter, ScriptedTransport

comptime _SEC: UInt64 = 1_000_000_000
comptime _START: UInt64 = 1_800_000_000
comptime _LONG_HOST = "host-1.example/with spaces:and*stars and far more than sixty-four bytes in all"


def _request(prefix: String, host: String) raises -> MintRequest:
    return MintRequest(Bucket.new("logs"), LogPrefix.new(prefix), host, UInt64(3600))


def _mint_through[M: Minter](mut minter: M, request: MintRequest) raises -> Credential:
    """Mints through the trait, as a caller that does not know which kind it holds."""
    return minter.mint(request.copy())


def _pattern_of_policy(text: String) raises -> String:
    """The prefix pattern a policy's resource names: what follows `arn:aws:s3:::logs/`, without its last `*`."""
    var mark = String('"Resource":"arn:aws:s3:::logs/')
    var start = text.find(mark).or_else(-1) + mark.byte_length()
    var end = text.find('*"', start).or_else(-1)
    assert_true(end > start - 1, text)
    return String(text[byte=start:end])


def _form_policy(body: String) raises -> String:
    """The decoded `Policy` field of an STS request body (its last field)."""
    var encoded = String(body[byte = body.find("&Policy=").or_else(-1) + 8 : body.byte_length()])
    var bytes = encoded.as_bytes()
    var out = List[UInt8]()
    var i = 0
    while i < len(bytes):
        if bytes[i] == UInt8(ord("%")):
            out.append(UInt8(atol(String(StringSlice(unsafe_from_utf8=bytes[i + 1 : i + 3])), 16)))
            i += 3
        else:
            out.append(bytes[i])
            i += 1
    return String(unsafe_from_utf8=Span(out))


def _answer() -> String:
    return (
        "<AssumeRoleResponse><AssumeRoleResult><Credentials><AccessKeyId>ASIAEXAMPLE</AccessKeyId>"
        + "<SecretAccessKey>minted-secret</SecretAccessKey><SessionToken>minted-token</SessionToken>"
        + "<Expiration>2027-01-15T09:00:00Z</Expiration></Credentials></AssumeRoleResult></AssumeRoleResponse>"
    )


def _patterns(prefix: String, host: String) raises -> List[String]:
    """The prefix each of the three minters scopes the credential for `host` to: STS, fake, prefix-grant."""
    var ask = _request(prefix, host)
    var clock = ManualClock(start_ns=_START * _SEC)

    var transport = ScriptedTransport()
    transport.push_text(200, _answer())
    var sts = StsMinter[ScriptedTransport, ManualClock](
        transport.copy(),
        clock.copy(),
        StsEndpoint.parse("https://store.example.com", "us-east-1"),
        RoleArn.new("arn:aws:iam::example:role/js-logs"),
        Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), (_START + 86_400) * _SEC),
    )
    _ = _mint_through(sts, ask)
    var sts_policy = _form_policy(transport.sent()[0].body)

    var fake = FakeMinter[ManualClock](clock.copy())
    var fake_credential = _mint_through(fake, ask)

    var grants = PresignedPrefixMinter[ManualClock](
        clock.copy(), Credential("FAKEKEY1", "fake-signing-secret", Optional[String](), UInt64(0))
    )
    var grant_credential = _mint_through(grants, ask)
    var parts = grant_credential.session_token.value().split(":", maxsplit=4)

    var out = List[String]()
    out.append(_pattern_of_policy(sts_policy))
    out.append(_pattern_of_policy(fake_credential.session_token.value()))
    out.append(String(parts[4]))
    # The policies are the text `policy()` builds, whichever minter sent them.
    assert_equal(sts_policy, policy(ask.bucket, ask.host_prefix()))
    assert_equal(fake_credential.session_token.value(), policy(ask.bucket, ask.host_prefix()))
    return out^


def test_the_three_minters_scope_a_host_to_the_same_prefix() raises:
    """Asserts that for each of four requests (`a/b` and host-1, no log prefix and host-1, `a/b` and host-2, and an agent id
    of 77 bytes) the STS minter's policy, the fake minter's policy and the prefix-grant's token name the same prefix, the
    one `host_prefix` gives (`a/b/js-4a1796ac493525ff45c4e74eef19d7a3/` for host-1), and that the STS request's policy is
    the text `policy()` builds. Catches a minter that disagrees with the others on the host's prefix, which would
    make a credential work with one store and not another."""
    var cases: List[List[String]] = [
        ["a/b", "host-1", "a/b/js-4a1796ac493525ff45c4e74eef19d7a3/"],
        ["", "host-1", "js-4a1796ac493525ff45c4e74eef19d7a3/"],
        ["a/b", "host-2", "a/b/js-34fe8ed82c4692469ebf8cc1900df438/"],
        ["a/b", _LONG_HOST, "a/b/js-a343331483781e01c6f34fa99f95d4ca/"],
    ]
    for row in cases:
        assert_equal(host_prefix(LogPrefix.new(row[0]), row[1]).as_str(), row[2])
        var patterns = _patterns(row[0], row[1])
        for pattern in patterns:
            assert_equal(pattern, row[2])


def test_a_credential_covers_its_hosts_jobs_and_nothing_else() raises:
    """Asserts, for each of the three minters and the log prefix `a/b`, that the credential minted for `host-1` covers
    (by the prefix rule) the chunk and final keys of `job-1` and `job-2` under `a/b/js-<hash of host-1>/`; and does not
    cover the sibling host's prefix `a/b/js-<hash of host-2>/`, directly under `a/b/` (where no job is any more), under
    `a/bc/`, under `a/`, at the bucket root, the host's own prefix without its trailing slash, or the host's prefix with
    a byte added to its segment; and that with an empty log prefix the credential covers the host's prefix at the
    bucket root and still not the sibling's. Catches a credential scoped to the whole log prefix (which would write
    another host's jobs), a resource without the trailing `/`, and a prefix a sibling's name could extend."""
    var own = String("a/b/js-4a1796ac493525ff45c4e74eef19d7a3")
    var sibling = String("a/b/js-34fe8ed82c4692469ebf8cc1900df438")
    var covered: List[String] = [
        own + "/job-1/stdout/00000000000001048576",
        own + "/job-1/stderr.log",
        own + "/job-2/stdout/00000000000000000000",
        own + "/job-2/stdout.log",
    ]
    var outside: List[String] = [
        sibling + "/job-1/stdout.log",
        sibling + "/job-1/stderr/00000000000001048576",
        "a/b/job-1/stdout.log",
        "a/bc/job-1/stdout.log",
        "a/job-1/stdout.log",
        "job-1/stdout.log",
        own,
        own + "x/job-1/stdout.log",
        "a/b/x",
        "other",
    ]
    for pattern in _patterns("a/b", "host-1"):
        for key in covered:
            assert_true(key.startswith(pattern), "not covered: " + key + " by " + pattern)
        for key in outside:
            assert_true(not key.startswith(pattern), "covered: " + key + " by " + pattern)
    var root = String("js-4a1796ac493525ff45c4e74eef19d7a3")
    for pattern in _patterns("", "host-1"):
        assert_true((root + "/job-1/stdout.log").startswith(pattern))
        assert_true(not String("js-34fe8ed82c4692469ebf8cc1900df438/job-1/stdout.log").startswith(pattern))
        assert_true(not String("job-1/stdout.log").startswith(pattern))
        assert_true(not root.startswith(pattern))


def main() raises:
    test_the_three_minters_scope_a_host_to_the_same_prefix()
    test_a_credential_covers_its_hosts_jobs_and_nothing_else()
    print("test_scop: PASS")
