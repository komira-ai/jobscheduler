# js_provider_ec2

The EC2 provider in Mojo (`docs/design/mojo-jobscheduler.md`, step J30): the port of the Rust crate `js-provider-ec2`.
It launches, lists, observes and releases AWS EC2 instances for a scheduler, offers a catalog of instance types with their
prices and quotas, and is the `ec2` kind of the service's provider table.

- **The records and the port**: `Region`, `InstanceType`, `Zone`, the model of the cloud's answers (`InstanceTypeInfo`,
  `ZoneOffering`, `TypePrice`, `ZonePrice`, `VcpuQuota`, `BlockOffering`), the launch side (`InstanceId`, `ImageId`,
  `InstanceState`, `Tag`, `Instance`, `RunRequest`, `ClientToken`, `UserData`, `BlockPurchase`, `CapacityReservation`) and
  `Ec2Api`, the narrow port the provider calls (every method raises an `ApiError`; a failure is never an empty answer).
  `ApiError` is told by the cloud's error code alone (`ErrorCode`), never by its message.
- **The catalog** `Ec2Catalog`: instance types translated into offers (GPU names, prices in cents, running-vCPU quotas,
  Capacity Blocks), selected by the `Ec2CatalogSettings`.
- **The provider** `Ec2Provider[A, K, V]`, over any `Ec2Api`, any `Clock` and any `IdentityVerifier`: it implements
  `CapacityProvider`. Its settings are an `Ec2Config` (disabled and in dry-run mode until `enable()` and `live()`). A
  launch goes through the guards, then one launch at a time under the launch lock; a launch that got no answer is
  remembered and refuses the next acquire of its id until a list settles it. The ownership marks (`Owner`) say which
  instances are the scheduler's.
- **The kind** (`js_provider_ec2.kind`): `build(table, ctx)` builds the provider over the cloud's own client and
  `build_over(table, ctx, api)` over any client; both check every rule that needs no network and raise `Refused(field,
  reason)` naming the field.
- **The real client** `HttpEc2[X, K]`: each call is one signed request (Signature Version 4) or one walk over the pages of
  one list, over a transport `X` and a wall clock `K`. EC2 is a form POST read as XML, the Pricing API and Service Quotas
  are JSON. A field the documentation says is there and is not makes the call `Unreadable` and names the field; a token
  the cloud repeats is `Incomplete`; a call is never retried. `Credentials` is a given key (`StaticKeys`) or the role of the
  machine, read over IMDSv2 and kept until five minutes before it expires; `Credentials.standard()` takes the
  provider-standard variables (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`), else the role. No text
  of the client, the keys, the credentials or an error holds a secret. `connect(region, credentials, base_url, limit_ns)`
  makes `RealEc2`, the client over komira's `http_client` and the system clock.
- **The doubles**: `FakeEc2`, an account in memory that fails a call as scripted; `rig`, a provider over it; `script`, a
  transport that answers from a list and a clock a test moves, which run the real client without a socket; `loopback`,
  a server on the loopback address that the real client talks to over a socket.

What differs from the Rust crate: the transport is komira's `http_client` instead of `ureq`, and the signing is komira's
`aws_core`; the XML answers are read through komira's `xml` tree; a client built with `connect(.., base_url, ..)` sends
every request to that plain address (for a test) and `limit_ns` bounds the wait for the head of an answer; one lock covers
a client's transport, clock and cached role credential, so its calls run one after the other, and the provider's launch
lock is held across the cloud's calls (each bound by 30 s); both are komira `SpinMutex`es, because komira has no parking
mutex, so a thread that waits on one while a call is in flight spins a core for as long as that call lasts, which is
accepted for now (a parking lock replaces them when komira has one); the catalog makes its call
when it is called and returns a finished catalog; the Rust tracing lines are komira `log` lines (the catalog writes its three warnings: a GPU with no name, a GPU
spelling passed through, a count of types with no runnable architecture), which nothing can capture, so a warning that a
test must see is also returned as data (`CatalogNote`, `Machine.unknown_gpu`); ordered maps are lists
kept sorted; times are nanoseconds on komira's `Clock` and a wall clock is seconds on `AwsClock`; the kind refuses a context
whose `max_machines` is below one, naming `max_machines` (Rust holds it as a non-zero number).

Not ported: the live tests of the Rust crate (they need a real cloud account) and the Rust `clock.rs` (komira has the
clock). Nothing of the crate is left to a later step.

The examples below are built and run as tests with the package.

## The keys

The text of keys and credentials names the key id and nothing of the secret or the token:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_provider_ec2 import Credentials, StaticKeys

var keys = StaticKeys.new("AKIAEXAMPLE", "a-secret-value", Optional[String]("a-token-value"))
assert_equal(String(keys), "StaticKeys(access_key_id: AKIAEXAMPLE)")
assert_equal(String(Credentials.Keys(keys^)), "Keys(StaticKeys(access_key_id: AKIAEXAMPLE))")
assert_equal(String(Credentials.InstanceRole()), "InstanceRole")
```

## A refusal told by its code

The real client over a scripted transport tells an error answer by its code and keeps none of the cloud's message:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_provider_ec2 import ApiError, Region
from js_provider_ec2.script import Answer, client

var body = String(
    "<Response><Errors><Error><Code>RequestLimitExceeded</Code><Message>private text</Message></Error></Errors></Response>"
)
var answers = List[Answer]()
answers.append(Answer.status(503, body))
var c = client(answers)
var region = Region.new("region-a")
var failed = Optional[ApiError]()
try:
    _ = c.api.instance_types(region)
except e:
    failed = e^
assert_true(failed.value() == ApiError.answered("RequestLimitExceeded"))
assert_true(failed.value().is_throttled())
assert_true(String(failed.value()).find("private text").or_else(-1) < 0)
assert_equal(len(c.script.sent()), 1)
```

## One launch per acquire id

A provider over the in-memory account, live and enabled, launches one instance for an acquire id however often the id is
asked for:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_provider_ec2.rig import ask, live, rig

var r = rig(live(5))
var first = r.provider.acquire(ask("acquire-1"))
var second = r.provider.acquire(ask("acquire-1"))
assert_true(first.is_accepted())
assert_true(second.is_accepted())
assert_equal(r.account.fake.launched(), 1)
```
