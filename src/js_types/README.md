# js_types

The plain data of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the whole
Rust crate `js-types`, one module for each Rust file and a `sched` subpackage for the scheduler's own vocabulary. It
is pure: it reads no clock and opens no socket. `TextMap` is the ordered text map that every `BTreeMap<String,
String>` of the crate becomes, kept on komira's `SortedMap`. A duration is a `UInt64` of nanoseconds. The clocks of
the Rust crate are komira's `clock` package, so a `Timestamp` here is only a value.

The examples below are built and run as tests with the package.

## A build's `--version --json`

`Version.parse` reads the bytes a binary printed, as the Rust `js_types::sched::Version::parse` does: at most
`VERSION_CAP` (4096) bytes, one JSON object with the fields a build reports. A field it does not name is ignored,
so a newer build may add one, and an optional field a build before it did not print is empty.

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_types import Version

var text = String('{"commit":"0123456789ab","min_protocol":3,"profile":"release","protocol":4,"state_schema":7,"version":"0.1.0","added_later":true}')
var bytes = List[UInt8]()
bytes.extend(Span(text.as_bytes()))
var build = Version.parse(bytes)
assert_equal(build.protocol, UInt64(4))
assert_equal(build.version, "0.1.0")
assert_false(Bool(build.seq))
build.check("0123456789abcdef0123456789abcdef01234567")
```

A report the Rust reader would refuse is refused, with the code word an operator or a record reads and the
reason:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import Version

var text = String('{"commit":"0123456789ab","min_protocol":3,"profile":"release","protocol":4,"protocol":4,"state_schema":7,"version":"0.1.0"}')
var bytes = List[UInt8]()
bytes.extend(Span(text.as_bytes()))
var code = String()
var message = String()
try:
    _ = Version.parse(bytes)
except e:
    code = e.code
    message = e.message
assert_equal(code, "version-unreadable")
assert_equal(message, "it printed no JSON object of the fields a build reports: duplicate field `protocol`")
```

An installer takes a component only when it declares no version number past the ones the installer understands:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import Supported, understood

var installer = Supported(UInt64(2), UInt64(2), UInt64(4))
understood(installer, Supported(UInt64(2), UInt64(1), UInt64(4)))
var refusal = String()
try:
    understood(installer, Supported(UInt64(2), UInt64(2), UInt64(5)))
except e:
    refusal = String(e)
assert_equal(refusal, "state_schema 5; this installer understands up to 4")
```

A refusal is a `VersionFault`. It holds the code word an operator or a record reads and writes the message of the
Rust reader:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import VERSION_PROFILE, VersionFault

var fault = VersionFault.wrong_profile("debug")
assert_equal(fault.code, String(VERSION_PROFILE))
assert_equal(String(fault), 'it says profile "debug", not "release"')
```

`TooNew` names the number that is past what the installer understands, and the most it understands:

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import TooNew

var late = TooNew(String("protocol"), UInt64(5), UInt64(4))
assert_equal(String(late), "protocol 5; this installer understands up to 4")
```

## Ids, labels and size classes

An id checks its text when it is built. A class, host, provider or cordon-holder id is 1 to 63 bytes of
`[a-z0-9._-]`. A job id is 1 to 100 bytes of letters, digits, `.`, `_` and `-`. A refusal is a typed error that
writes the Rust message. `Labels` holds the labels of a caller after they are checked, and `SizeClass.of_target`
writes the name of a build target as a label value.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types import HostId, JobId, SizeClass

var host = HostId.new("gpu-01.a_b")
assert_equal(String(host), "gpu-01.a_b")

var refusal = String()
try:
    _ = JobId.parse("a b")
except e:
    refusal = String(e)
assert_equal(
    refusal,
    "job id \"a b\" has a byte other than a letter, a digit, '.', '_' or '-' at offset 1",
)

var size = SizeClass.of_target("root//crates/js-sched:js-sched")
assert_equal(size.value().as_str(), "root.crates.js-sched.js-sched")
```

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import Labels, ReservedKey, TextMap, Timestamp

var supplied = TextMap()
_ = supplied.insert("team", "infra")
var base = Labels.from_caller(supplied)
var labels = base^.with_reserved(ReservedKey.Run, "run-1")
assert_equal(labels.get("team").value(), "infra")
assert_equal(labels.get("jobscheduler.dev/run").value(), "run-1")
assert_equal(len(labels.keys()), 2)

# A timestamp is a value in milliseconds; a duration added to it is nanoseconds.
assert_true(Timestamp.from_millis(5).plus(2_000_000) == Timestamp.from_millis(7))
```

## Paths, pinned references and network levels

`js_types.path` holds the rules for the paths a job names. They read the text alone, so the server and the agent
agree. A path function raises a `PathFault` that names the rule broken and never a byte of the path. `VmImage` and
`BundleRef` are references pinned by a sha256 digest. `JobNetwork` is the ordered network level of a job.

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_types import JobNetwork
from js_types.path import PathFault, relative, target

var refused = False
try:
    target("/tmp/x")
except e:
    refused = e == PathFault.RuntimePlace
assert_true(refused)

relative("src/main.rs", False)
assert_true(JobNetwork.parse("allow-list") < JobNetwork.Open)
```

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import BundleRef, VmImage

var digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
var image = VmImage.of("blackbox", digest)
assert_equal(image.digest(), "sha256:" + digest)
assert_true(image.same_image(VmImage.of("other-name", digest)))

var bundle = BundleRef.parse("reg.example/tool:1.2@sha256:" + digest)
assert_equal(bundle.name(), "reg.example/tool:1.2")
```

## Resources, memory and cordons

`Resources` is the vector a job asks for and a host offers: CPU in thousandths of a core, memory, GPUs with their
class, disk and open files. `MemoryPercent` is the share of a host's memory that a pool books. `CpuCeiling` parses a
CPU ceiling as a multiple of the booking. `js_types.cordon` holds the rule of who may place, renew and lift the
cordon of a host.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import CpuCeiling, MemoryPercent, Resources

var pool = Resources.new(8000, 250, 4, Optional[String]("a100"))
var offered = Resources.new(6000, 240, 2, Optional[String]("h100"))
var capped = pool.capped_by(offered)
assert_equal(capped.cpu_millis(), UInt64(6000))
assert_equal(capped.gpus(), UInt64(2))
assert_true(Resources.new(1000, 10, 0, Optional[String]()).fits_in(capped))

assert_equal(MemoryPercent.new(90).of(1000), UInt64(900))
assert_equal(CpuCeiling.parse("2.25").permille(), UInt32(2250))
assert_equal(String(CpuCeiling.parse("1.50")), "1.5")
```

<!-- mojo-hidden from std.testing import assert_equal, assert_true, assert_false -->
```mojo
from js_types import CordonHolder
from js_types.cordon import Asker, Cordon, cordon, uncordon

var run_a = CordonHolder.new("run-a")
var placed = cordon[UInt64](Optional[Cordon[UInt64]](), 10, Asker.Holder(run_a.copy()))
assert_false(placed.already)

# Another holder cannot move a cordon that is held.
var other = cordon[UInt64](
    Optional[Cordon[UInt64]](placed.cordon.copy()),
    50,
    Asker.Holder(CordonHolder.new("run-b")),
)
assert_true(other.held_by_other)
assert_equal(other.cordon.until, UInt64(10))

# The holder lifts its own cordon.
var lifted = uncordon[UInt64](
    Optional[Cordon[UInt64]](placed.cordon.copy()),
    Optional[CordonHolder](run_a.copy()),
)
assert_true(lifted.lifted)
```

## Accelerators and CPU levels

`Accelerator` is what a host has: a resolved model and a device count. `AcceleratorNeed` is what a request asks for,
and `AcceleratorNeed.met_by` is the one comparison. It raises the first `AcceleratorMiss` in a fixed order. A model
name resolves through the alias table, so a family name matches every variant and a full spelling pins its own.
`IsaLevel` and `Arch` are the CPU vocabulary. Levels are ordered within a family only, and `aarch64` is read as
`arm64`.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import (
    Accelerator,
    AcceleratorMiss,
    AcceleratorNeed,
    Model,
    accelerator_of,
)

var host = accelerator_of(Model.parse("nvidia-a100-sxm4-80gb"), UInt32(8), Optional[UInt64]())
assert_equal(host.model.as_str(), "nvidia-a100")
assert_equal(host.vendor.as_str(), "nvidia")

var want = AcceleratorNeed.default()
want.model = Optional[Model](Model.parse("nvidia-a100"))
want.count = UInt32(4)
want.met_by(Optional[Accelerator](host.copy()))

want.count = UInt32(9)
var miss = AcceleratorMiss.Vendor
try:
    want.met_by(Optional[Accelerator](host.copy()))
except e:
    miss = e
assert_true(miss == AcceleratorMiss.Count)
```

<!-- mojo-hidden from std.testing import assert_equal, assert_true, assert_false -->
```mojo
from js_types import Arch, IsaLevel, X86Level, normalise_arch

assert_true(Arch.parse("aarch64") == Arch.Arm64)
assert_equal(normalise_arch("aarch64"), "arm64")

var v3 = IsaLevel.X86_64(X86Level.V3)
assert_true(v3.satisfies(IsaLevel.X86_64(X86Level.V2)))
assert_false(v3.satisfies(IsaLevel.parse("armv8.0-a")))
assert_equal(len(v3.with_lower()), 3)
assert_true(IsaLevel.highest_listed("x86-64-v1,x86-64-v2,x86-64-v3").value() == v3)
```

## Requests, requirements and host shapes

A `Request` is what a caller asks for: a class, resources, the capabilities a host must report, a wall-time cap in
nanoseconds and labels. `Request.validate` applies the rules every request meets and returns the labels to stamp on
the run. `Requirements.from_request` reads what the request needs of a host, and a `Shape` says whether a host
offers it.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import Capabilities, ClassId, HostId, Request, Requirements, Resources, Shape

var wanted = Capabilities()
_ = wanted.insert("arch", "aarch64")
_ = wanted.insert("disk-gib", "40")
var request = Request(
    class_=ClassId.new("whole-node"),
    resources=Resources.new(4000, 8, 0, Optional[String]()),
    capabilities=wanted^,
    max_wall_ns=UInt64(60_000_000_000),
    labels=Capabilities(),
    validation_run=Optional[String](),
    probe_host=Optional[HostId](),
)
_ = request.validate()
var needs = Requirements.from_request(request)
assert_equal(needs.arch.value(), "arm64")
assert_equal(needs.disk_bytes.value(), UInt64(42949672960))

var reported = Capabilities()
_ = reported.insert("arch", "arm64")
_ = reported.insert("disk-gib", "100")
var shape = Shape.new(Resources.new(8000, 16, 0, Optional[String]()), reported^)
assert_true(shape.satisfies(request.resources, request.capabilities))

request.max_wall_ns = 0
var refusal = String()
try:
    _ = request.validate()
except e:
    refusal = String(e)
assert_equal(refusal, "the maximum wall time must be positive")
```

An image's platform joins the requirements. A request that names another one is refused:

<!-- mojo-hidden from std.testing import assert_equal, assert_false -->
```mojo
from js_types import Arch, Capabilities, ClassId, HostId, Os, Request, Requirements, Resources, os_major

assert_equal(os_major("26.1").value(), UInt32(26))
assert_false(Bool(os_major("beta")))

var caps = Capabilities()
_ = caps.insert("os", "linux")
var request = Request(
    class_=ClassId.new("whole-node"),
    resources=Resources.new(4000, 8, 0, Optional[String]()),
    capabilities=caps^,
    max_wall_ns=UInt64(60_000_000_000),
    labels=Capabilities(),
    validation_run=Optional[String](),
    probe_host=Optional[HostId](),
)
var conflict = String()
try:
    _ = Requirements.from_request(request).with_image_platform(Os.Macos, Arch.Arm64)
except e:
    conflict = String(e)
assert_equal(conflict, "the request asks for another os than the job's image is built for")
```

## Retry decisions and predictions

`decide` says whether another attempt follows the end of one, and how long to wait first. Only a lost host, a start
timeout, an unreadable input and an agent refusal that is not the job's own fault retry. The wait doubles from the
initial wait, with a jitter taken from the SHA-256 of the job id and the attempt, so one job's attempt always waits
the same time. `Prediction.encode` and `Prediction.decode` write and read what placement predicted for an attempt.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import AttemptEnd, Decision, JobId, RetryPolicy, decide

var policy = RetryPolicy(3, Optional[UInt64](), Optional[UInt64]())
var job = JobId.parse("job-1")

# The first lost host retries after the default 10 s plus its jitter.
var first = decide(policy, AttemptEnd.HostLost(), 1, job)
assert_true(first.is_retry())
assert_equal(first.wait_ns, UInt64(10_879_015_696))

# A job's own non-zero exit never retries, and the last attempt ends the job.
assert_true(decide(policy, AttemptEnd.Exited(), 1, job) == Decision.End())
assert_true(decide(policy, AttemptEnd.HostLost(), 3, job) == Decision.End())
```

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types import (
    CpuBasis,
    CpuPrediction,
    CurveMode,
    HostProjection,
    MemoryBasis,
    MemoryPrediction,
    Prediction,
    Slots,
)

var prediction = Prediction(
    UInt64(1_764_000_000_123),
    CurveMode.Shadow,
    CpuPrediction(22_000, CpuBasis.Named(), False, Optional[Slots]()),
    MemoryPrediction(4_096, MemoryBasis.NoProfile()),
    Optional[HostProjection](),
    Optional[HostProjection](),
)
var read = Prediction.decode(prediction.encode())
assert_true(Bool(read))
assert_true(read.value() == prediction)
assert_equal(read.value().cpu_at(3), UInt64(22_000))
```

## The scheduler's vocabulary: time, leases and levels

`js_types.sched` holds the small types the scheduler shares: `FarmTime`, the only time a pure core sees, `LeaseId`
and `LeaseKind`, `Qos` levels and `NodePhase`. A duration is a `UInt64` of nanoseconds, and the lease-timing
constants of `js_types.sched.fence` have `_NS` names. Its `LeaseId` and `Resources` are not the package root's.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types.sched import FarmTime, LeaseId, LeaseKind, NodePhase
from js_types.sched.fence import LEASE_GRACE_NS, SELF_FENCE_NS

# Farm time is in milliseconds; a duration added to it is nanoseconds.
var t = FarmTime.from_millis(1_000).saturating_add(500_000_000)
assert_equal(t.as_millis(), UInt64(1_500))
assert_true(SELF_FENCE_NS < LEASE_GRACE_NS)

# Leases order by term, then sequence, and print as term.sequence.
var earlier = LeaseId.new(1, 900)
var later = LeaseId.new(2, 1)
assert_true(earlier < later)
assert_equal(String(later), "2.1")
assert_true(LeaseKind.from_name("vm").value() == LeaseKind.Vm)
assert_true(LeaseKind.Vm.served_by("vm"))

# A phase that switches the session names its lease.
var phase = NodePhase.Preparing(later)
assert_true(phase.switching().value() == later)
```

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types.sched import Qos

var nightly = Qos.custom("nightly", 50)
assert_true(nightly < Qos.Batch())
assert_true(nightly.is_preemptible())

var refusal = String()
try:
    _ = Qos.custom("ci", 150)
except e:
    refusal = String(e)
assert_equal(refusal, "QoS name \"ci\" is a built-in level")
```

## Scheduled work

`js_types.sched` also holds what the front, the server and the daemon share about work: operation, waiter and worker
ids, the work key, the scheduler's resource vector, outcomes and the records of the control log. The resource vector
has fixed axes (CPU, memory, GPUs, VM slots and disk), and its arithmetic saturates.

<!-- mojo-hidden from std.testing import assert_equal, assert_true, assert_false -->
```mojo
from js_types.sched import OperationId, Resources, WorkKey

var node = Resources.new(UInt64(4000), UInt64(8589934592)).with_gpus(UInt64(1))
var request = Resources.new(UInt64(1000), UInt64(1073741824)).with_gpus(UInt64(1))
assert_true(node.fits(request))
var free = node.saturating_sub(request)
assert_false(free.fits(request))
assert_equal(String(OperationId(UInt64(7))), "op-7")
assert_true(WorkKey.new("main", "abc/3") < WorkKey.new("other", "abc/3"))
```

A data enum such as `Outcome` or `Failure` is built by a static method named as the Rust variant and read by an
`is_` method:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_types.sched import Failure, LostWhy, Outcome

var failed = Outcome.Failed(Failure.Lost(LostWhy.Fenced))
assert_true(failed.is_failed())
assert_equal(String(Failure.Lost(LostWhy.Fenced)), "Lost(Fenced)")
assert_equal(
    String(LostWhy.Fenced),
    "the node lost contact with the server and fenced the run",
)
```

A `ResultRef` is built only through `new`, which keeps the first 32 bytes of the id it is given and pads a shorter
one with zero bytes. `Failure` orders as the Rust enum does, by variant in declaration order, then a `Lost` by its
cause, and equal failures hash alike, so a failure can key a `Set` or a `Dict`:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.collections import Set
from js_types.sched import Failure, LostWhy, ResultRef

var short: List[UInt8] = [UInt8(1), UInt8(2)]
var stored = ResultRef.new(short, UInt64(10))
assert_equal(len(stored.id()), 32)
assert_equal(stored.id()[31], UInt8(0))

assert_true(Failure.Timeout() < Failure.Infra())
assert_true(Failure.MissingInput() < Failure.Lost(LostWhy.DaemonRestarted))
assert_true(Failure.Lost(LostWhy.DaemonRestarted) < Failure.Lost(LostWhy.Fenced))
var seen = Set[Failure]()
seen.add(Failure.Lost(LostWhy.Fenced))
seen.add(Failure.Lost(LostWhy.Fenced))
assert_equal(len(seen), 1)
```

## Load readings and learned curves

`js_types.sched.usage` holds `NodeLoad`, one reading an agent takes of its node. Two readings give the cores busy
and demanded in the window between them. `Curve` is the learned load of an action key by minute.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_types.sched.usage import NodeLoad

var before = NodeLoad.default()
before.seq = 1
before.mono_usec = 5_000_000
before.cpu_usage_usec = 1_000_000
var now = before.copy()
now.seq = 2
now.mono_usec = 15_000_000
now.cpu_usage_usec = 16_000_000

# 15 cpu-seconds in 10 seconds is 1.5 cores.
var busy = now.busy_millicores_since(before)
assert_equal(busy.value(), UInt32(1500))
assert_equal(now.demand_millicores_since(before, busy.value()), UInt32(1500))
```

<!-- mojo-hidden from std.testing import assert_equal, assert_true, assert_false -->
```mojo
from js_types.sched.usage import Curve, MinutePoint, RunEnd

var points: List[MinutePoint] = [
    MinutePoint(cores_milli=100, working_set_bytes=50),
    MinutePoint(cores_milli=900, working_set_bytes=20),
]
var curve = Curve.new(points^, 3)

# The last point stands for every later minute.
assert_equal(curve.at(99).value().cores_milli, UInt32(900))
assert_equal(curve.remaining_max_ws(1), UInt64(20))
assert_true(RunEnd.Clean.enters_cpu())
assert_false(RunEnd.KilledAtLimit.enters_cpu())
```

## Build files

`BUCK` builds the package with komira's `mojo_library`. Its `deps` are the full closure of the komira packages the
package uses: `json` (the version report), `containers` with `atomic_alias` (`TextMap` and `Dims` on the sorted
map and set) and `crypto` with `awslc` and `encoding` (the SHA-256 of the retry jitter). Komira is the git external
cell `komira` (`.buckconfig`), and the root `BUCK`'s `//:mojo`, which the farm lane builds (`docs/farm.md`), names
the package.
`buck2 build //src/js_types:js_types` runs every test of `tests/` and the examples above, and makes the package only
when they all pass. `coverage_held` holds its line coverage at komira's 99% target.
