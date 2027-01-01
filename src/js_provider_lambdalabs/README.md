# js_provider_lambdalabs

The Lambda Cloud provider in Mojo (`docs/design/mojo-jobscheduler.md`, steps J33 and J30): the port of the Rust crate
`js-provider-lambdalabs`. Step J33 ported what the watcher builds on: it reads what a scheduler has running in a Lambda
account and, when told to, stops it. Step J30 ported the rest: the provider that launches, its catalog and allow list, the
`lambdalabs` kind of the service's provider table, and the first-launch runner.

- **The API key** `ApiKey`: read from a file that only its owner can use (`ApiKey.from_file`: a regular file owned by the
  user running the program, no group or other bit, one key of printable ASCII, at most 4096 bytes), opened without
  blocking so a named pipe is refused, a symbolic link followed. It prints as `ApiKey(<redacted>)`; `authorization()` is
  `Bearer <key>`. A refusal is a `KeyFileError` that names the file and never quotes it.
- **The types**: `InstanceId`, `Tag`, `Region`, `Architecture`, `InstanceTypeOffer`, `Instance`; `ApiError` (`Api`,
  `RateLimited`, `Transport`, `Malformed`, `Incomplete`) and `ErrorCode`, which keeps Lambda's `code` and never its
  `message` or `suggestion`.
- **The wire** (`js_provider_lambdalabs.wire`): the JSON of the three reads and the terminate, an unknown member ignored, a
  required one missing or of another kind `Malformed`, a list with a page token `Incomplete`.
- **The client** `HttpApi`: one request per call, bound by a limit, no proxy, no redirect, at most 8 MiB read;
  `https` trusts the bundled public roots or the one bundle the caller names, never the host's store; plain `http` is
  accepted for a loopback address only. `LambdaRead` (the two reads) is what `Reader` needs; `LambdaApi` adds the
  `get_instance` and `terminate` of the aborter.
- **The ownership marks** `Owner`: an instance is the scheduler's only with its scheduler tag, an acquire tag and its name
  prefix; some of the marks make it a suspect, which still bills and is never touched.
- **The view** `Reader`: what a scheduler holds (`tagged`: ours and suspects, in every region, no terminated one) and the
  prices by type name. Its type cannot name a terminate.
- **The abort** `Aborter`: `plan` (what runs and what is partial, with the price of each) and `stop` (terminates one
  instance that is wholly the scheduler's and reads it back), on `release` and `sweep`.
- **The doubles** `FakeLambda`, an account in memory that fails a call as scripted, and `CannedServer`, a server on
  loopback that answers canned replies by route and records what it was asked.
- **Launch, rulesets and keys**: `LaunchRequest`, `FirewallRuleset` and `SshKey` and the five calls of `LambdaApi` that use
  them (`launch`, `list_firewall_rulesets`, `create_firewall_ruleset`, `list_ssh_keys`, `create_ssh_key`), in the wire, the
  client and the in-memory account. `LaunchRequest` holds the boot payload as a `Secret`, so it is not copied and never
  printed.
- **The provider** `LambdaProvider[A, C]`, over any `LambdaApi` and any `Clock`: it implements `CapacityProvider`
  (`acquire`, `list`, `release`, `unresolved`, `observe`, `verify_instance`, `catalog`, `capacity`, `checks`, `host_prep`).
  Its settings are an `ElasticConfig` (disabled and in dry-run mode until `enable()` and `live()`); the instance types it
  may launch are an `OptionTable` read from the `[[option]]` rows of a TOML text; the GPU facts of each type are the
  catalog table (`catalog.entry`). A launch goes through the guards, the preparation (the no-inbound firewall ruleset and
  the ssh key), then one launch at a time under the launch lock; a launch that got no answer is remembered and refuses the
  next acquire of its id until a list settles it.
- **The kind** (`js_provider_lambdalabs.kind`): `build(table, ctx)` turns the provider table of a pool into a provider
  and the facts the service needs of it offline (`Built.gpus`, `Built.gpu_class`), checks every rule that needs no network
  and raises `Refused(field, reason)` naming the field. The key file is read through the service's `SecretFiles`.
- **The first launch** (`js_provider_lambdalabs.first_launch`): `run(args, seams, clock)` launches one instance through the
  provider, waits for it to be active and terminates it, under a boot deadline, a wall-clock cap and a spend cap. A dry
  run prints the plan and its hash; `--go --plan-hash H` launches only that plan; `--teardown-only <state file>` finds
  and terminates what a run left behind. `Seams` is what the program touches outside itself (waiting, wall-clock time,
  the stop request, its output lines, the directory sync, the client); `first_launch_rig.Rig` is a set of seams over
  `FakeLambda` and a `ManualClock`.

What differs from the Rust crate: an `Aborter` takes no clock (nothing it does reads one); `Instance.first_healthy` is
milliseconds since the Unix epoch; a handle that is shared (`FakeLambda`) is a copy over one state; times are nanoseconds on
komira's `Clock` and waits are milliseconds; the provider is generic over its client and clock where Rust holds trait
objects; `catalog()` makes its call when it is called and returns a finished catalog; a warning that Rust logs is also
returned as data (`Offered.faults`, `Parsed.warnings`, `Built.warnings`) so that a test can assert it; the config builders
return changed copies; `max_machines` of 0 is refused; the `SecretFiles` of the kind is this package's own trait (a raised
`Error` carries the reason); the first-launch flags are read by a hand-written parser (`first_launch_args`) and a launch has
no binary around `run`; the state file is synced with `fdatasync` and a sync of its directory; the state file's I/O errors use the words of `io::ErrorKind` for a missing file, a refused one, an existing one and a path through a non-directory, and "other error" for any other cause (Rust names more kinds, such as a read-only file system), and a state file that is a directory is read with the standard library's own error text.

The examples below are built and run as tests with the package.

## The key file

A key file that other users can read is refused, naming the file and its mode, and the key stays out of the text:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from libc.at_calls import at_cwd, mkdirat
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from libc.process_calls import geteuid
from runtime_paths import test_tmpdir

from js_provider_lambdalabs import ApiKey, KeyFileError

var dir = test_tmpdir() + "/readme_key"
_ = mkdirat(at_cwd(), dir, 0o700)
var path = dir + "/key"
var file = RawWriteFd.open_truncate(path)
file.write_bytes(String("SECRET-KEY\n").as_bytes())
fchmod(file.raw(), 0o644)
file.close()
var refused = String()
try:
    _ = ApiKey.from_file(path)
except e:
    refused = String(e)
assert_true(refused.find("SECRET").or_else(-1) < 0)
assert_equal(
    refused,
    path
    + ": must be a regular file owned by you that nobody else can read or write, not mode 0644 owned by uid "
    + String(Int(geteuid())),
)
```

## Stopping what a scheduler launched

An account holds one instance of the scheduler `sched-one` and one of somebody else. The plan names the first and
leaves the second out; a stop ends the first, and refuses the second:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_elastic import AcquireId, HostName, HostStatus, SchedulerId

from js_provider_lambdalabs import (
    ACQUIRE_TAG,
    SCHEDULER_TAG,
    Aborter,
    FakeLambda,
    Instance,
    InstanceId,
    Tag,
)

var scheduler = SchedulerId.new("sched-one")
var name = HostName.derive(scheduler, AcquireId.new("acq-1")).as_str()
var marks = List[Tag]()
marks.append(Tag(SCHEDULER_TAG, "sched-one"))
marks.append(Tag(ACQUIRE_TAG, "acq-1"))
var fake = FakeLambda()
fake.add_instance(
    Instance(
        id=InstanceId.new("ours"),
        name=Optional[String](name),
        status=HostStatus.Active(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=marks^,
    )
)
fake.add_instance(
    Instance(
        id=InstanceId.new("theirs"),
        name=Optional[String]("notebook"),
        status=HostStatus.Active(),
        region="region-a",
        instance_type="gpu_1x_h100_sxm5",
        ip=Optional[String](),
        private_ip=Optional[String](),
        hostname=Optional[String](),
        first_healthy=Optional[Int64](),
        tags=List[Tag](),
    )
)
var aborter = Aborter(fake.copy(), scheduler^)
var plan = aborter.plan()
assert_equal(len(plan.running), 1)
assert_equal(plan.running[0].id, "ours")
assert_equal(len(plan.partial), 0)
aborter.stop("ours")
assert_true(fake.instances()[0].status == HostStatus.Terminating())
var refused = String()
try:
    aborter.stop("theirs")
except e:
    refused = String(e)
assert_equal(refused, "refused: the instance is not wholly the scheduler's (Foreign)")
```

## One launch per acquire id

A provider over the in-memory account, live and enabled, launches one instance for an acquire id however often the id is
asked for; the boot payload reaches the account and shows as `***` in the request's text:

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_elastic import BootPayload

from js_provider_lambdalabs.rig import ask, live, rig

var r = rig(live(5))
var request = ask("acquire-1")
request.payload = BootPayload("the-boot-payload")
var first = r.provider.acquire(request)
var second = r.provider.acquire(request)
assert_true(first.is_accepted())
assert_true(second.is_accepted())
assert_equal(r.fake.launched(), 1)
assert_true("***" in String(request))
assert_false("the-boot-payload" in String(request))
assert_equal(r.fake.launches()[0].user_data().value(), "the-boot-payload")
```

## The allow list and the catalog

The allow list is the `[[option]]` rows of a TOML text. A type the catalog table does not know is skipped and named in the
faults; a type it knows is offered once for each region that has capacity:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_provider_lambdalabs import Architecture, InstanceTypeOffer, OptionTable
from js_provider_lambdalabs.catalog import entry
from js_provider_lambdalabs.rig import offer
from js_provider_lambdalabs.select import offers

var table = OptionTable.parse(
    '[[option]]\ninstance_type = "gpu_1x_h100_sxm5"\n\n[[option]]\ninstance_type = "gpu_1x_unknown"\n'
)
var types = List[InstanceTypeOffer]()
types.append(offer("gpu_1x_h100_sxm5", 75, 1, Architecture.X86_64(), ["region-b", "region-a"]))
types.append(offer("gpu_1x_unknown", 5, 1, Architecture.X86_64(), ["region-a"]))
var found = offers(table, types, None)
assert_equal(len(found.offers), 2)
assert_equal(len(found.faults), 1)
assert_true("gpu_1x_unknown" in found.faults[0])
var eight = entry("gpu_8x_h100_sxm5")
assert_equal(eight.value().count, UInt32(8))
assert_true(Bool(eight.value().nvlink_domain))
```

## A table of the configuration becomes a provider

The service hands `build` the provider table of a pool and a reader of secret files. The pool floor comes from the catalog
table, and a field the kind does not know is refused by name:

```mojo module
from clock import ManualClock
from std.testing import assert_equal
from toml import parse_toml

from js_elastic import SchedulerId

from js_provider_lambdalabs.kind import Context, Refused, SecretFiles, build


struct Files(SecretFiles, Copyable, Movable):
    def __init__(out self):
        pass

    def read(self, path: String) raises -> List[UInt8]:
        return List[UInt8]("a-key-of-one-word\n".as_bytes())


def _context() raises -> Context[Files, ManualClock]:
    return Context[Files, ManualClock](
        scheduler=SchedulerId.new("sched-one"), max_machines=4, live=False, clock=ManualClock(), files=Files()
    )


def main() raises:
    var good = 'api_key_file = "/run/key"\napi_url = "http://127.0.0.1:9"\ntypes = [{ name = "gpu_8x_h100_sxm5" }]\n'
    var built = build(parse_toml(good.as_bytes()), _context())
    assert_equal(built.gpus, UInt64(8))
    assert_equal(built.gpu_class.as_str(), "nvidia-h100")
    var unknown = parse_toml((good + 'colour = "red"\n').as_bytes())
    var context = _context()
    var field = String()
    var reason = String()
    try:
        _ = build(unknown, context)
    except refused:
        field = refused.field
        reason = refused.reason
    assert_equal(field, "colour")
    assert_equal(reason, "unknown field; known: api_key_file, regions, types, ssh_key, api_url")
```

## The first launch, as a dry run

A dry run reads the instance types, prints the plan and the hash of its text, and launches nothing. The rig runs it over the
in-memory account with a key file written owner-only:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_provider_lambdalabs.first_launch_rig import Rig, hash_of

var r = Rig()
var run = r.exec(r.args(List[String]()))
assert_equal(run.status, 0)
assert_true("instance type: gpu_1x_a10" in run.out)
assert_true("dry run: nothing was launched." in run.out)
assert_equal(hash_of(run.out).byte_length(), 16)
assert_equal(r.fake.launched(), 0)
```

## Not ported

- `src/clock.rs` and its two tests: the provider is generic over komira's `Clock`, which has `MonotonicClock` and
  `ManualClock` and their own tests.
- The live tests (`tests/live.rs`, `tests/live/`, `tests/live_cloud.rs`): they need a real cloud.
- `tests/offline/panicking.rs`: a panic inside a call has no Mojo form (a call that raises is the failure the other tests
  cover).
- `tests/http/scratch.rs`: the scratch helper of the Rust HTTP tests; the Mojo tests use `runtime_paths.test_tmpdir()`.
- `examples/first_launch.rs`: the wiring of signal handlers and a real sleep around `run`. Nothing in Mojo calls `run`
  yet; a program that does is a few lines of `main.mojo` over a `Seams` of its own.

Every other test of the Rust crate has a Mojo test of the same name, or of the name its file's header gives.
