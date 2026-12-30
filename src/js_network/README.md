# js_network

How a launched machine reaches the service, in Mojo (`docs/design/mojo-jobscheduler.md`, step J31): the port of
`crates/js-lease-server/src/network`.

- `NetworkMode`, the contract: `prepare(launch)` is what a mode adds to a launch's plan (boot steps, and the secrets they
  name by slot) with its secret minted now; `describe(launch)` is the same steps with no call, for plan mode and the status
  page; `check()` says whether the mode can issue what a launch needs; `forget(host)` cleans up after a released host.
  `LaunchCtx`, `Contribution` and `SlotSecret` are what it is told and what it answers. A `Contribution` prints its secrets
  as `***`.
- `NetworkError` and `ApiFailure`, the typed errors: `Misconfigured`, `ClientFile`, `Credentials`, `KeyMint`,
  `DeviceDelete`, `KeyLifetime`, and `Transport`, `Rejected`, `Unavailable`, `Unexpected`, `Malformed`. None holds the
  body of an answer. `transient()` is true only for a transport failure and a server error. `String(error)` is the
  words of the Rust `to_string()`; Rust's `Debug` and `Display` are the same text here.
- `DefaultMode` adds nothing; `check` confirms the advertised URL is `http` or `https` with a host and, for `https`, that
  the certificate files open.
- `OAuthClient`, read from an owner-only TOML file (`client_id` and `client_secret`, at most `OAUTH_FILE_LIMIT` bytes).
  A refusal names the path and the line of the fault, never what the file says. Its text form is the id and `***`.
- `TailscaleApi[C: Clock]`: the access token (kept until `TOKEN_REFRESH_MARGIN_NS` before it expires, by the injected
  clock, and dropped on a 401), one auth key per launch, and the delete of the devices of a host that carry the tag. The base
  URL is `https://host[:port]` or `http://` to a loopback host, nothing after it; a call follows no redirect, reads no
  proxy and holds no idle connection; an answer over `ANSWER_LIMIT` bytes is a transport failure.
- `TailscaleMode[C: Clock]`, over an API and `TailscaleSettings` (a `tag:` tag and the Tailscale build to fetch):
  `prepare` mints a key valid for 1 second to `MAX_KEY_VALID_FOR_NS` and returns the boot steps that join the host;
  `forget` deletes the host's device, up to `FORGET_ATTEMPTS` tries while the failure is transient.
  `TailscaleMode.for_client` makes the mode of a pool's `network` table and makes no request.

Time is `UInt64` nanoseconds. The package reads no environment, and no clock of its own: the API client is given a komira
`Clock`. A transport failure says which stage failed in a fixed sentence; komira's own words are not quoted, as they may
name the host. `js_network/_testing.mojo` (a Tailscale API stand-in on 127.0.0.1) and `js_network/_kit.mojo` are the tests'
kit, private to the package.

The examples below are built and run as tests with the package.

## The default mode adds nothing

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_elastic import AcquireId, HostName, SchedulerId
from js_network import DefaultMode, LaunchCtx, NetworkMode

var mode = DefaultMode("https://sched.example.org:7301", List[String]())
var host = HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1"))
var launch = LaunchCtx("gpu", host.copy(), UInt64(600) * 1_000_000_000)

var contribution = mode.prepare(launch)
assert_equal(len(contribution.steps), 0)
assert_equal(len(contribution.secrets), 0)
assert_equal(len(mode.describe(launch)), 0)
```

## An advertised URL a host cannot dial is refused

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_network import DefaultMode

var refused = False
try:
    DefaultMode("ftp://sched.example.org", List[String]()).check()
except e:
    refused = True
    assert_equal(
        String(e),
        'network: advertise_url "ftp://sched.example.org" must be an http or https URL with a host',
    )
assert_true(refused)
```

## A key lifetime out of range is refused before any call

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_elastic import AcquireId, Artifact, HostName, SchedulerId, Secret
from js_network import (
    LaunchCtx,
    NetworkMode,
    OAuthClient,
    TailscaleMode,
)

var sha = List[UInt8]()
for _ in range(32):
    sha.append(0x5A)
var mode = TailscaleMode.for_client(
    OAuthClient("client-id", Secret("client-secret")),
    "tag:js-agent",
    Artifact("https://pkgs.example.org/tailscale_static_amd64.tgz", sha^),
    Optional[String](),
    ManualClock(),
)
var host = HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1"))

var refused = False
try:
    _ = mode.prepare(LaunchCtx("gpu", host.copy(), UInt64(7200) * 1_000_000_000))
except e:
    refused = True
    assert_equal(String(e), "network: a key may be valid for 1 to 3600 seconds, not 7200s")
assert_true(refused)
```

## The steps of a launch name the key by its slot

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_elastic import AcquireId, Artifact, HostName, SchedulerId, Secret
from js_network import AUTH_KEY_SLOT, LaunchCtx, NetworkMode, OAuthClient, TailscaleMode

var sha = List[UInt8]()
for _ in range(32):
    sha.append(0x5A)
var mode = TailscaleMode.for_client(
    OAuthClient("client-id", Secret("client-secret")),
    "tag:js-agent",
    Artifact("https://pkgs.example.org/tailscale_static_amd64.tgz", sha^),
    Optional[String](),
    ManualClock(),
)
var host = HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1"))

# `describe` calls nothing: it names the key's slot and holds no key.
var steps = mode.describe(LaunchCtx("gpu", host.copy(), UInt64(600) * 1_000_000_000))
assert_true(steps[0].is_fetch())
assert_true(steps[2].is_secret_file())
assert_equal(steps[2].slot.value, String(AUTH_KEY_SLOT))
assert_equal(steps[len(steps) - 1].args[0], "rm")
```

## An OAuth client prints without its secret

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_elastic import Secret
from js_network import OAuthClient

var client = OAuthClient("client-id", Secret("a&b"))
assert_equal(
    client.grant_body().expose(),
    "grant_type=client_credentials&client_id=client-id&client_secret=a%26b",
)
assert_true("***" in String(client))
assert_true("a&b" not in String(client))
```
