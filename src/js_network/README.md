# js_network

The network modes of the scaler shell in Mojo (`docs/design/mojo-jobscheduler.md`, step J30): the port of `src/network` of
the Rust crate `js-lease-server`. A mode says how a machine the service launches reaches the service. It adds boot steps and
a per-launch secret to a launch (`prepare`, `describe`) and has two lifecycle hooks (`check`, `forget`). A provider never
sees a mode.

- **The trait** `NetworkMode`, with `LaunchCtx` (the pool, the host, how long a secret stays valid, in nanoseconds) and
  `Contribution` (boot steps, and the secrets they name by slot; it prints `***` for a secret). `NetworkError` and
  `ApiFailure` are the typed failures; no text of either holds the body of an answer.
- **The default mode** `DefaultMode`: adds nothing. Its `check` confirms the advertised URL is `http` or `https` with a host
  and that each certificate file of an `https` service opens.
- **The OAuth client file** `OAuthClient`: read through the service's `SecretFiles` (`from_file`) or from this host
  (`from_host_file`); a file others can use, over 4096 bytes, not UTF-8, not a client, or holding an unknown member is
  refused with a message that names the file and holds nothing the file says. It prints `OAuthClient { id: "..", secret: *** }`.
- **The address rules** (`parse_base`, `is_loopback`, `path_segment`, `cut`, `has_http_host`) and **the transport**
  (`Exchange`: one request on a fresh client, no proxy, no redirect, at most `ANSWER_LIMIT` bytes read, bound by a limit;
  `classify`: the failure a status is).
- **The Tailscale client** `TailscaleApi[C]`: the access token by the client-credentials grant, kept until
  `TOKEN_REFRESH_MARGIN_NS` before it expires (a 401 drops it), an auth key per launch, and the delete of a host's devices. A
  copy of it is the same client and shares the kept token.
- **The Tailscale mode** `TailscaleMode[C]` with `TailscaleSettings`: a launch gets one key, minted for it, and seven steps
  (fetch the build, unpack it, write the key file, start the daemon, wait for its socket, bring the host up, remove the key
  file); `forget` deletes the host's device, trying again up to `FORGET_ATTEMPTS` times while the failure may pass.
- **`AnyMode[C]`**: the Mojo form of `Arc<dyn NetworkMode>`: it holds a default mode or a Tailscale mode and forwards the four
  calls.
- **`js_network.testing`**: support for tests (built into the library, called by nothing in production): `ExchangeLeg` and `ModeLeg`, the clients
  that `CannedServer.serve` runs on a second thread while this thread steps the server, and the fixtures of the Tailscale tests.

What differs from the Rust crate: times are nanoseconds on komira's `Clock` (`valid_for_ns`, `TOKEN_REFRESH_MARGIN_NS`) and
the timeout is milliseconds; the mode is generic over the clock, and `AnyMode` stands for the trait object; the token answer
is read by komira's `oauth` package, so it must say `"token_type":"Bearer"` and an `expires_in` of 1 to 86,400 seconds and is
at most 65,536 bytes; a value of the wrong kind or a missing member of the client file is reported at the first line that
starts with the member's name (komira's TOML values carry no position); a body that is not UTF-8 is read with the bad bytes
replaced; the limit of a request bounds the wait for the answer's head and the body is read to its end after that;
`api_url` and `tailnet` errors are the same sentences; the scheme of a URL is read in any letter case and kept in lower case.

The examples below are built and run as tests with the package.

## The default mode

The default mode adds no step and no secret, and refuses an advertised URL that is not `http` or `https`:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_elastic import AcquireId, HostName, SchedulerId
from js_network import DefaultMode, LaunchCtx

var host = HostName.derive(SchedulerId.new("sched"), AcquireId.new("acquire-1"))
var launch = LaunchCtx(String("gpu"), host.copy(), UInt64(600_000_000_000))
var mode = DefaultMode(String("https://sched.example.org:7301"), List[String]())
var contribution = mode.prepare(launch)
assert_equal(len(contribution.steps), 0)
assert_equal(len(contribution.secrets), 0)
mode.check()

var refused = String()
try:
    DefaultMode(String("ftp://x"), List[String]()).check()
except e:
    refused = String(e)
assert_equal(refused, 'network: advertise_url "ftp://x" must be an http or https URL with a host')
```

## The OAuth client file

A client file that other users can read is refused, naming the file, and the secret stays out of the text; an owner-only
file loads and prints without its secret:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from runtime_paths import test_tmpdir

from js_network import NetworkError, OAuthClient

var dir = test_tmpdir() + "/readme_client"
_ = mkdirat(at_cwd(), dir, 0o700)
var path = dir + "/client.toml"
var file = RawWriteFd.open_truncate(path)
file.write_bytes(String('client_id = "id-1"\nclient_secret = "sh/ss"\n').as_bytes())
fchmod(file.raw(), 0o644)
file.close()
var refused = String()
try:
    _ = OAuthClient.from_host_file(path)
except e:
    refused = String(e)
assert_true(refused.startswith("network: oauth client file: " + path))
assert_true(refused.find("sh/ss") < 0)

var mine = RawWriteFd.open_truncate(path)
mine.write_bytes(String('client_id = "id-1"\nclient_secret = "sh/ss"\n').as_bytes())
fchmod(mine.raw(), 0o600)
mine.close()
var client = OAuthClient.from_host_file(path)
assert_equal(String(client), 'OAuthClient { id: "id-1", secret: *** }')
```

## The Tailscale mode

Against a canned server, `prepare` asks for a token and mints one key, the contribution holds the key as a secret that
prints `***` and seven steps, and `forget` deletes only the device that has the host's name and the tag:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock

from js_network.testing import (
    DELETE_ROUTE,
    KEY_ROUTE,
    TEN_MINUTES_NS,
    TOKEN_ROUTE,
    count,
    ctx,
    host,
    mode_at,
    run_forget,
    run_prepare,
    tailscale_server,
)

var name = host()
var server = tailscale_server(name.as_str())
var mode = mode_at(server, ManualClock(UInt64(1_000_000_000_000)))
var launch = ctx(name, TEN_MINUTES_NS)
var out = run_prepare(server, mode, launch)
assert_true(not out.error)
assert_equal(count(server, String(TOKEN_ROUTE)), 1)
assert_equal(count(server, String(KEY_ROUTE)), 1)
ref contribution = out.contribution.value()
assert_equal(len(contribution.steps), 7)
assert_equal(len(contribution.secrets), 1)
assert_equal(String(contribution.secrets[0].secret), "***")

assert_true(not run_forget(server, mode, name).error)
assert_equal(count(server, String(DELETE_ROUTE)), 1)
assert_equal(count(server, "DELETE /api/v2/device/d9"), 0)
```

## The token is kept until a minute before it expires

The access token lives 3600 seconds. A second launch reuses it; a launch one second inside the refresh margin fetches another:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock

from js_network import TOKEN_REFRESH_MARGIN_NS
from js_network.testing import TEN_MINUTES_NS, TOKEN_ROUTE, count, ctx, host, mode_at, run_prepare, tailscale_server

var name = host()
var server = tailscale_server(name.as_str())
var clock = ManualClock(UInt64(1_000_000_000_000))
var mode = mode_at(server, clock)
var launch = ctx(name, TEN_MINUTES_NS)
_ = run_prepare(server, mode, launch)
_ = run_prepare(server, mode, launch)
assert_equal(count(server, String(TOKEN_ROUTE)), 1)
clock.advance_ns(UInt64(3600) * 1_000_000_000 - TOKEN_REFRESH_MARGIN_NS)
_ = run_prepare(server, mode, launch)
assert_equal(count(server, String(TOKEN_ROUTE)), 2)
```

## Not ported

- `tests/network/one_layer.rs`: it scans Rust provider crates for network names; the rule "a provider sees a payload, not a
  mode" is the shape of `CapacityProvider` in `js_elastic`, and the repository's layering check covers the packages.
- The capture half of `tests/network_logging.rs` (the process's `log` sink and a `tracing` subscriber): the Mojo package writes
  nothing, and `test_logging` reads every text the flow returns and scans the package sources for `log` and `print`.
- The files of `tests/network/` that test the boot renderer (`render*`, `golden`, `metadata_block`, `packaged_unit`,
  `userns`, `lambda_host`): the boot renderer is step J31 (`js_bootstrap`).
- The `network` table of the pool file and `build_mode` of `pool.rs`: they belong to the config reader and the scaler shell,
  which call `DefaultMode`, `TailscaleMode.for_client`, `OAuthClient.from_file` and `valid_tag`.
