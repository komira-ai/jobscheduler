# js_provider_lambdalabs

The part of the Lambda Cloud provider that the watcher uses, in Mojo (`docs/design/mojo-jobscheduler.md`, step J33): the
port of the items of the Rust crate `js-provider-lambdalabs` that the Rust crate `js-watch` builds on. The watcher reads
what a scheduler has running in a Lambda account and, when told to, stops it; this package is how it reads and how it
stops, and nothing else of the provider.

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

What differs from the Rust crate: an `Aborter` takes no clock (nothing it does reads one); `Instance.first_healthy` is
milliseconds since the Unix epoch; a handle that is shared (`FakeLambda`) is a copy over one state. Not ported, and left
to step J30: launch, firewall rulesets, ssh keys, the catalog and its table, the options, the first launch, the
configuration and the provider itself.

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
assert_true(refused.find("SECRET") < 0)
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
