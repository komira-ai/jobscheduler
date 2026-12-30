# js_logmint

The per-host upload credential of live logs, in Mojo (`docs/design/mojo-jobscheduler.md`, step J31): the port of the Rust
crate `js-logmint`, with the mint-side pieces of `js-logstore` it needs. One temporary credential per host (agent): it may
put and delete any object under the host's own prefix `<log prefix>/js-<32 hex>/` until it expires, and read, list or touch
nothing else, another host's jobs included.

- `Bucket`, `LogPrefix`, `RoleArn`: the names a mint is made of, each checked once (`NameError`, `LayoutError`).
  `host_segment` is `js-` and the first 32 hex digits of the SHA-256 of the agent id; `host_prefix` is the log prefix and
  that segment.
- `policy` (and `policy_document`): the session policy text, written as serde_json writes it (sorted keys, no space).
- `MintRequest`, `Credential`, `Minter` (the trait: `mint(mut self, request) raises MintError`). `MintError` is
  unavailable (retrying later may succeed: `Unavailable`) or refused (it will not: `Refusal`); `is_unavailable` tells which.
  No text of the package holds a secret, a token or a signature.
- `StsMinter`: one signed STS `AssumeRole` call over an `StsTransport`, never retried. The request is signed with komira's
  `aws_core` SigV4; the answer is read by a strict scanner, its `Expiration` by komira's `datetime`; a credential that
  expires within a minute, or lives less than half of what was asked, is refused. `StsEndpoint` is the URL rule (`https://`,
  or `http://` to a loopback address literal). `HttpStsTransport` is the production transport on komira's `http_client`:
  a fresh client per call, no proxy, no redirect, bundled roots for https, the answer bounded by `MAX_RESPONSE_BYTES`.
- `PrefixGrant`, `grant_key_id`, `PresignedPrefixMinter`: for a store with no STS, a grant of the host's prefix derived from
  a signing key, with no call. The store's side of the grant (`parse`, `check`, the presigning signer) stays with the port
  of `js-logstore`.
- `js_logmint.fake`: `FakeMinter` (issues credentials that carry the session policy, counts, records and fails on demand)
  and `ScriptedTransport` (answers what it was given, records what it was sent), for the tests of code that mints. A copy
  of either shares what it keeps. Rust's `block`, `release`, `wait_for_held` and `expire_all` are not ported: they need a
  detached thread and the fake store.

Time is an input: a minter owns a komira `clock.Clock` that reads nanoseconds since the Unix epoch, and `Credential` keeps
its expiry as `expires_at_ns`. The package reads no environment variable and no file, starts no thread, and takes and
returns owned values only.

The examples below are built and run as tests with the package.

## A host's session policy is its own prefix, and nothing wider

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_logmint import Bucket, LogPrefix, host_prefix, host_segment, policy

var prefix = host_prefix(LogPrefix.new("a/b"), "host-1")
assert_equal(host_segment("host-1"), "js-4a1796ac493525ff45c4e74eef19d7a3")
assert_equal(prefix.as_str(), "a/b/js-4a1796ac493525ff45c4e74eef19d7a3/")

var text = policy(Bucket.new("logs"), prefix)
assert_true('"Resource":"arn:aws:s3:::logs/a/b/js-4a1796ac493525ff45c4e74eef19d7a3/*"' in text)
assert_true('"Action":["s3:PutObject","s3:DeleteObject"]' in text)
```

## A mint is one signed call to the STS

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from clock import ManualClock
from js_logmint import Bucket, Credential, LogPrefix, MintRequest, RoleArn, STS_API_VERSION, StsEndpoint, StsMinter
from js_logmint.fake import ScriptedTransport

var transport = ScriptedTransport()
transport.push_text(
    200,
    "<AssumeRoleResponse><AssumeRoleResult><Credentials><AccessKeyId>ASIAEXAMPLE</AccessKeyId>"
    + "<SecretAccessKey>minted-secret</SecretAccessKey><SessionToken>minted-token</SessionToken>"
    + "<Expiration>2027-01-15T09:00:00Z</Expiration></Credentials></AssumeRoleResult></AssumeRoleResponse>",
)
var clock = ManualClock(start_ns=UInt64(1_800_000_000) * 1_000_000_000)
var minter = StsMinter[ScriptedTransport, ManualClock](
    transport.copy(),
    clock.copy(),
    StsEndpoint.parse("https://store.example.com", "us-east-1"),
    RoleArn.new("arn:aws:iam::example:role/js-logs"),
    Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), UInt64(0)),
)
var credential = minter.mint(MintRequest(Bucket.new("logs"), LogPrefix.new("a/b"), "host-1", UInt64(3600)))

assert_equal(credential.access_key_id, "ASIAEXAMPLE")
assert_equal(credential.expires_at_ns, UInt64(1_800_003_600) * 1_000_000_000)
var call = transport.sent()[0].copy()
assert_equal(call.url, "https://store.example.com/")
assert_true(call.body.startswith("Action=AssumeRole&Version=" + STS_API_VERSION + "&RoleArn="))
assert_false("mint-secret-access-key" in String(minter))
```

## A refusal is told from an outage by its class

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_logmint import Bucket, Credential, LogPrefix, MintRequest, RoleArn, StsEndpoint, StsMinter
from js_logmint.fake import ScriptedTransport

var transport = ScriptedTransport()
transport.push_text(503, "<ErrorResponse><Error><Code>ServiceUnavailable</Code></Error></ErrorResponse>")
transport.push_text(403, "<ErrorResponse><Error><Code>AccessDenied</Code></Error></ErrorResponse>")
var minter = StsMinter[ScriptedTransport, ManualClock](
    transport.copy(),
    ManualClock(start_ns=UInt64(1_800_000_000) * 1_000_000_000),
    StsEndpoint.parse("https://store.example.com", "us-east-1"),
    RoleArn.new("arn:aws:iam::example:role/js-logs"),
    Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), UInt64(0)),
)
var request = MintRequest(Bucket.new("logs"), LogPrefix.new("a/b"), "host-1", UInt64(3600))

try:
    _ = minter.mint(request)
except e:
    assert_true(e.is_unavailable())
    assert_equal(String(e), "the STS is unavailable: status 503, code `ServiceUnavailable`")
try:
    _ = minter.mint(request)
except e:
    assert_true(not e.is_unavailable())
    assert_equal(String(e), "the STS refused the mint: status 403, code `AccessDenied`")
```

## A store with no STS gets a grant of the host's prefix

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from clock import ManualClock
from js_logmint import Bucket, Credential, LogPrefix, MintRequest, PresignedPrefixMinter

var key = Credential("FAKEKEY1", "fake-signing-secret", Optional[String](), UInt64(0))
var minter = PresignedPrefixMinter[ManualClock](ManualClock(start_ns=UInt64(1_800_000_000) * 1_000_000_000), key^)
var credential = minter.mint(MintRequest(Bucket.new("logs"), LogPrefix.new("a/b"), "host-a", UInt64(3600)))

assert_equal(
    credential.session_token.value(), "jspp1:FAKEKEY1:logs:1800003600:a/b/js-c151e392ca52d573f45b9de84af4e5a1/"
)
assert_equal(credential.expires_at_ns, UInt64(1_800_003_600) * 1_000_000_000)
```
