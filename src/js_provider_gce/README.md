# js_provider_gce

The Compute Engine provider of machines, in Mojo (`docs/design/mojo-jobscheduler.md`, step J30): the port of the Rust
crate `js-provider-gce`. It is the `CapacityProvider` of the `gce` kind over a `GceApi` (the nine calls of the cloud):
what the cloud could launch as offers, the launch of one instance and its read back, the ownership marks, the identity
check of a first hello, an in-memory project for tests, the real client, and the `gce` kind that builds the provider
from a TOML table.

- **The records** (`model`, `launch`, `error`, `method`): the project, zone, region, machine and accelerator type names,
  the prices and quotas, the instance, its status, the insert request and the zone operation; `ApiError` (throttled,
  denied, refused, transport, unreadable, incomplete, timeout, no credential) keeps the cloud's reason and never its
  message. The boot payload prints as `Payload(<n> bytes)`.
- **The catalog** (`gpu`, `price`, `quota`, `translate`, `catalog`): the machine types the settings select, each with
  the accelerator the translation table gives it, priced in cents an hour on demand and on Spot, with the region's
  quota; a machine type whose architecture cannot be told or whose accelerator has no name has no offer and is logged.
- **The provider** `GceProvider[A, K, V]` (`provider`, `provider_state`, `provider_launch`, `records`): the checks that
  need no call, the launch guard (one launch at a time; a read of the acquire's instances first; an insert that got no
  answer holds its room and defers the retry; the cap counts what is launched, half-marked and unanswered), `list`,
  `release`, `observe`, `verify_instance` and the capacity, all from what it last listed, launched, released and read.
- **The ownership marks** `Owner`: an instance is the scheduler's only with its scheduler label, its acquire label and
  its name prefix; some of the marks make it a suspect, which still counts and is never touched.
- **The identity check** (`identity`): `GoogleIdentityVerifier` checks an RS256 token under the pinned keys (none in this
  release, so every token is refused), `FakeIdentityVerifier` signs and checks with a shared test key.
- **The doubles** `FakeGce`, a project in memory that fails a call as scripted, `Account` and `Edited` (`testing`,
  with the rig the tests share), and `CannedServer` (lambdalabs's, used through `loopback`), a server on loopback.
- **The client** `HttpGce` (`http_*`, `credential`, `transport`): one request per call, bound by a limit, no proxy, no
  redirect, at most 8 MiB read, `https` trusting komira's bundled public roots; the credential is the key file
  `GOOGLE_APPLICATION_CREDENTIALS` names, else the metadata server.
- **The kind** (`kind`): `build_over`, `build_with` and `build` check a table and make the provider.

What differs from the Rust crate: the provider is generic over its API, its clock and its identity check where Rust holds
trait objects, and is a handle over one shared state, so a copy is the same provider; the catalog future makes its calls
on its first poll and a second poll raises `the catalog was already taken`; the log is a `GceLog` (a capturing one in
tests) where Rust wrote `tracing` events; the identity token is read by komira's `jose.JwsVerifier`.

The scaler shell's table of kinds (`js_scaler_shell.kinds`, `Kinds.standard()`) calls this package's `kind.build` for a
`gce` kind and wraps the provider it builds in `AnyProvider`. Not ported: the live suite of the Rust crate (`tests/live`)
and the tests of its helpers (`tests/live_cloud.rs`), which exist to drive a real project.

The examples below are built and run as tests with the package.

## A catalog on the in-memory project

The rig's project holds three machine types (two CPU types and an A2 GPU type) in one zone, priced for the GPU type only.
The catalog lists each type on demand and on Spot; the GPU offer carries its price:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from async_api.token import CancellationToken

from js_elastic import block_on
from js_provider_gce.testing import live, rig

var lab = rig(live(1))
var offers = block_on(lab.provider.catalog(), CancellationToken.never())
assert_equal(len(offers), 6)
assert_equal(offers[0].id, "a2-highgpu-2g/on-demand")
assert_equal(offers[1].id, "a2-highgpu-2g/spot")
assert_true(Bool(offers[0].price_cents_per_hour))
assert_true(Bool(offers[0].accelerator))
assert_equal(offers[2].id, "q9-standard-2/on-demand")
```

## Launch and read back

An acquire inserts one instance; the same acquire again answers that instance and inserts nothing; a list shows it:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_provider_gce.testing import ask, live, rig

var lab = rig(live(2))
var first = lab.provider.acquire(ask("a1"))
assert_true(first.is_accepted())
var again = lab.provider.acquire(ask("a1"))
assert_true(again.is_accepted())
assert_true(again.held.value().id == first.held.value().id)
assert_equal(lab.fake.inserted(), 1)
var listed = lab.provider.list()
assert_equal(len(listed), 1)
assert_true(listed[0].id == first.held.value().id)
assert_equal(Int(lab.provider.capacity().can_add.value()), 1)
```

## A launch the cloud refuses for capacity

An operation that finishes with `ZONE_RESOURCE_POOL_EXHAUSTED` is a refusal with the capacity code and the cloud's code as
the reason, and the room it held is free again:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_elastic import Reason, RefusalCode
from js_provider_gce.testing import ask, live, rig

var lab = rig(live(1))
lab.fake.fail_next_operation("ZONE_RESOURCE_POOL_EXHAUSTED")
var answer = lab.provider.acquire(ask("a1"))
assert_true(answer.is_refused())
assert_true(answer.refusal.value().code == RefusalCode.Capacity)
assert_true(answer.refusal.value().reason == Reason.Api("ZONE_RESOURCE_POOL_EXHAUSTED"))
assert_equal(Int(lab.provider.capacity().can_add.value()), 1)
```

## An answer of the cloud on loopback

A server on loopback answers the token and one page of machine types; the client reads the page into records and asks
the route the cloud's API names:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_provider_gce import Credentials, Endpoints, HttpGce, Project, TokenTime, Zone
from js_provider_gce.loopback import Ask, CannedServer, Reply, ask

var server = CannedServer.plain()
var token = '{"access_token":"example-access-token","expires_in":3600,"token_type":"Bearer"}'
server.on("GET /computeMetadata/v1/instance/service-accounts/default/token", Reply.json(200, token))
var machine = '{"name":"q9-one","zone":"region-one-a","guestCpus":8,"memoryMb":30720,"isSharedCpu":false}'
var scope = '{"zones/region-one-a":{"machineTypes":[' + machine + "]}}"
var page = '{"id":"projects/sample-project/aggregated/list","items":' + scope + "}"
server.on("GET /compute/v1/projects/sample-project/aggregated/machineTypes?maxResults=500", Reply.json(200, page))
var client = HttpGce.new(
    Credentials.metadata_at(String("127.0.0.1:", Int(server.port()))),
    Endpoints.at("127.0.0.1", server.port()),
    30000,
    TokenTime.manual(1_793_836_800 + 3_661),
)
var zones = List[Zone]()
zones.append(Zone.new("region-one-a"))
var got = ask(server, client, Ask.machine_types(Project.new("sample-project"), zones))
assert_true(not got.error)
assert_equal(len(got.machine_types), 1)
assert_equal(got.machine_types[0].name.as_str(), "q9-one")
assert_equal(got.machine_types[0].vcpus, UInt32(8))
```

## The `gce` kind

A table is checked before anything is built, each refusal naming its field:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo module
from clock import ManualClock
from toml import parse_toml

from js_elastic import SchedulerId
from js_provider_gce import Account, Context, GceLog, Refused, build_over

def main() raises:
    var good = String(
        'project = "sample-project"\n'
        'zones = ["region-one-a"]\n'
        'network = "global/networks/default"\n'
        'subnetwork = "regions/region-one/subnetworks/default"\n'
        'images = { x86_64 = "projects/image-project/global/images/js-agent-x86" }\n'
    )
    var ctx = Context[ManualClock](
        scheduler=SchedulerId.new("sched-one"), max_machines=2, live=False, clock=ManualClock(), log=GceLog.silent()
    )
    var built = build_over(parse_toml(good.as_bytes()), ctx, Account())
    assert_true(built.provider.can_launch())

    var bad = parse_toml(String(good.replace("regions/region-one/subnetworks/default", "default")).as_bytes())
    var refusal = Optional[Refused]()
    try:
        _ = build_over(bad, ctx, Account())
    except refused:
        refusal = Optional[Refused](refused^)
    assert_true(Bool(refusal))
    assert_equal(refusal.value().field, "subnetwork")
    assert_equal(
        refusal.value().reason,
        "must be regions/<region>/subnetworks/<name> or projects/<project>/regions/<region>/subnetworks/<name>",
    )
```

## The identity of a hello

No key is pinned in this release, so the cloud's verifier knows none and refuses every token; the verifier of the tests
accepts what it signed. With no key file named, the credential is the metadata server:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from gcp_core import MapEnv, MapFiles

from js_elastic import SignedIdentity
from js_provider_gce import Credentials, FakeIdentityVerifier, GoogleIdentityVerifier

var google = GoogleIdentityVerifier.new()
assert_equal(google.key_count(), 0)
assert_true(not google.verify(SignedIdentity(document="e30.e30.c2ln", signature="")))

var fake = FakeIdentityVerifier.new("test-key")
var document = '{"project_id":"sample-project","zone":"region-one-a","instance_id":"7","instance_name":"js-host"}'
var claims = fake.verify(fake.sign(document))
assert_true(Bool(claims))
assert_equal(claims.value().instance_id, "7")

var env = MapEnv()
var files = MapFiles()
assert_true(Credentials.from_sources(env, files).is_metadata_server())
```
