# =============================================================================
# testing_start.mojo: the records, host contexts and wire values the tests of
# the job start share.
#
# The port of the helpers of crates/js-lease-server/src/job_start_tests.rs and
# its five sibling test files that more than one test uses: `records`, `build`
# (and the `build_on`, `build_for`, `build_layered`, `build_providers`,
# `build_xcodes`, `build_vm`, `build_vm_on`, `build_classed` and `build_native`
# of the Rust files, each a `BeatContext` with its own fields set, which are
# `context`, `layered`, `classed_host` and `vm_host` here), `allow_list`,
# `open_ceiling`, `host_layer`, `mount_of`, `host_port`, `provided`,
# `with_xcode`, `bundle_digest`, `native_records`, `native_start`, `holding`,
# `start_open`, `client`, `classed`, `guest`, `vm_records` and `sized`
# (`sized_records`).
#
# This module is in the package, not in `tests/`, so that the tests of the start
# build on one copy and its lines are measured.
#
# Differences from the Rust code:
# - The Rust `build*` helpers each fill a `BeatContext` with one different field
#   set; here `context` is the context of a host that reports nothing and each
#   test sets the fields it reports, and `build` runs `start_of` over it with no
#   sinks of live logs (`NoLogs`). `refused` is the error a start gives, which
#   Rust's tests read from a `Result`.
# - A start has no `==`: `layers_text`, `mounts_text` and `host_ports_text` are
#   the JSON of a list of layers, mounts or host ports, which the tests compare.
# =============================================================================

from js_caps import FLAG_SET, XCODE, mount_provider_key
from js_jobs import (
    AllocationRecord,
    ClientName,
    DeclaredPort,
    JobClass,
    JobFiles,
    JobRecord,
    NetworkPolicy,
    SizedFrom,
    Needs,
    VmJob,
)
from js_jobs._ordered import OrderedMap, OrderedSet
from js_types import ExecMode, HostId, ImageDigestRef, JobNetwork, Resources, TextMap, VmImage
from js_wire import (
    EGRESS_CAPABILITY,
    EGRESS_PORTS_CAPABILITY,
    HostPort,
    JobMount,
    JobStartSpec,
    Layer,
    MountMode,
    MountSource,
    NetworkCeiling,
    PortProtocol,
    Propagation,
)
from js_wire.codec import text_of

from .limits import JobLimits
from .metrics import PassMetrics
from .start import BeatContext, NoLogs, StartClasses, Unsendable, start_of
from .testing import booked_share, placed, spec, tables


def records() raises -> Tuple[JobRecord, AllocationRecord]:
    """A placed job's records on `host-a`, with the spec's network, ports,
    environment and files set: the network `allow-list`, the port 8080 to 80,
    `MODE=test` and the file `upload`."""
    var rig = tables()
    var job_spec = spec(None)
    job_spec.network = NetworkPolicy.AllowList
    var ports = List[DeclaredPort]()
    ports.append(DeclaredPort(host=8080, container=80))
    job_spec.ports = ports^
    var env = OrderedMap[String, String]()
    _ = env.insert("MODE", "test")
    job_spec.env = env^
    var files = OrderedMap[String, List[UInt8]]()
    _ = files.insert("upload", bytes_of("https://store/put"))
    job_spec.files = JobFiles.of_contents(files^)
    return placed(rig.jobs, "job-a", "host-a", job_spec^, booked_share())


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`, as a file's contents."""
    var out = List[UInt8]()
    for byte in text.as_bytes():
        out.append(byte)
    return out^


def allow_list() -> NetworkCeiling:
    """A host whose agent gives allow-list network and forwards host port
    8080."""
    var capabilities = TextMap()
    _ = capabilities.insert(String(EGRESS_CAPABILITY), "allow-list")
    _ = capabilities.insert(String(EGRESS_PORTS_CAPABILITY), "8080")
    try:
        return NetworkCeiling.from_capabilities(capabilities)
    except:
        return NetworkCeiling()


def open_ceiling() -> NetworkCeiling:
    """A host whose agent gives every network level and forwards no port."""
    var capabilities = TextMap()
    _ = capabilities.insert(String(EGRESS_CAPABILITY), "open")
    try:
        return NetworkCeiling.from_capabilities(capabilities)
    except:
        return NetworkCeiling()


def context(var ceiling: NetworkCeiling) raises -> BeatContext:
    """The context of `host-a` whose agent reports `ceiling` and nothing else:
    no `host-jobs`, no `layered-rootfs`, no `vm-mounts`, no provider, no Xcode,
    no guest image, no egress class and no trusted client, and no shape of the
    host known."""
    return BeatContext(
        host=HostId.new("host-a"),
        ceiling=ceiling^,
        host_jobs=False,
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
        xcodes=List[String](),
        vm_images=List[VmImage](),
        classes=StartClasses.none(),
        shape=None,
        os=None,
        polls_dispatch=False,
        metrics=PassMetrics(),
        limits=JobLimits.default(),
    )


def build_with(
    job: JobRecord, allocation: AllocationRecord, host: BeatContext
) raises Unsendable -> JobStartSpec:
    """The start of `job` for `allocation` to the host `host`, with no sinks of
    live logs."""
    return start_of(job, allocation, host, NoLogs())


def build(
    job: JobRecord, allocation: AllocationRecord, var ceiling: NetworkCeiling
) raises -> JobStartSpec:
    """The start of `job` for `allocation` to `host-a`, whose agent reports
    `ceiling` and no `host-jobs`."""
    return build_with(job, allocation, context(ceiling^))


def refused_with(
    job: JobRecord, allocation: AllocationRecord, host: BeatContext
) raises -> Unsendable:
    """Why the start of `job` for `allocation` to `host` is not sent; the test
    fails when it is."""
    try:
        _ = build_with(job, allocation, host)
    except error:
        return error^
    raise Error("the start of the job was built")


def refused(
    job: JobRecord, allocation: AllocationRecord, var ceiling: NetworkCeiling
) raises -> Unsendable:
    """Why the start of `job` for `allocation` to `host-a`, whose agent reports
    `ceiling`, is not sent; the test fails when it is."""
    return refused_with(job, allocation, context(ceiling^))


def layered(var ceiling: NetworkCeiling, layered_rootfs: Bool) raises -> BeatContext:
    """The context of `host-a` whose agent reports `ceiling` and, when
    `layered_rootfs`, the `layered-rootfs` capability."""
    var host = context(ceiling^)
    host.layered_rootfs = layered_rootfs
    return host^


def host_layer(path: String) -> Layer:
    """A host-path layer."""
    return Layer.from_host_path(path)


def mount_of(source: String, target: String) -> JobMount:
    """A mount of the host directory `source` at `target`, with every option at
    its default."""
    return JobMount(
        source=MountSource.from_host_path(source),
        target=target.copy(),
        mode=MountMode.ReadOnly,
        sub_path=None,
        no_exec=False,
        propagation=Propagation.Private,
    )


def host_port(port: UInt16) -> HostPort:
    """A host port the job reaches at the same port."""
    return HostPort(host_port=port, container_port=None, protocol=PortProtocol.Tcp)


def layers_text(layers: List[Layer]) -> String:
    """The JSON of `layers`, one text per layer joined with a comma."""
    var out = String()
    for layer in layers:
        var buf = List[UInt8]()
        layer.write_json(buf)
        out += text_of(buf) + ","
    return out^


def mounts_text(mounts: List[JobMount]) -> String:
    """The JSON of `mounts`, one text per mount joined with a comma."""
    var out = String()
    for mount in mounts:
        var buf = List[UInt8]()
        mount.write_json(buf)
        out += text_of(buf) + ","
    return out^


def host_ports_text(ports: List[HostPort]) -> String:
    """The JSON of `ports`, one text per port joined with a comma."""
    var out = String()
    for port in ports:
        var buf = List[UInt8]()
        port.write_json(buf)
        out += text_of(buf) + ","
    return out^


def has_key(start: JobStartSpec, key: String) -> Bool:
    """Whether the start's JSON has the member `key`."""
    return start.encode().find('"' + key + '":') >= 0


def provided(job: JobRecord, names: List[String]) -> JobRecord:
    """A job that requires the capabilities of the providers `names`, as a
    submit records them, with a provider layer of each."""
    var out = job.copy()
    for name in names:
        _ = out.spec.constraints.capabilities.insert(mount_provider_key(name), "true")
        out.spec.layers.append(Layer.from_provider(name, "trees/0123"))
    return out^


def with_xcode(job: JobRecord, build: String) -> JobRecord:
    """A job that names the Xcode build `build`, as a submit records it."""
    var out = job.copy()
    _ = out.spec.constraints.capabilities.insert(String(XCODE), build.copy())
    return out^


def bundle_digest() -> String:
    """The digest of the bundle images of the native tests."""
    return "b" * 64


def native_records(image_name: String) raises -> Tuple[JobRecord, AllocationRecord]:
    """A job as the build service submits a macOS task today: a bundle image
    named `image_name`, no command, the task flags as arguments, no network,
    `os=macos arch=arm64 exec=sandbox-exec`, and a read-only and a read-write
    host-path mount, both `no_exec`."""
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    job.spec.image = Optional[ImageDigestRef](
        ImageDigestRef.parse(image_name + "@sha256:" + bundle_digest())
    )
    job.spec.command = List[String]()
    var args = List[String]()
    args.append("--task")
    args.append("build")
    job.spec.args = args^
    job.spec.network = NetworkPolicy.Nothing
    job.spec.ports = List[DeclaredPort]()
    job.spec.constraints.os = Optional[String]("macos")
    job.spec.constraints.arch = Optional[String]("arm64")
    job.spec.constraints.exec = Optional[ExecMode](ExecMode.SandboxExec)
    var read = mount_of("/Users/ci/tree", "/work/.kbf-tree")
    read.no_exec = True
    var write = mount_of("/Users/ci/out", "/work/.kbf-out")
    write.no_exec = True
    write.mode = MountMode.ReadWrite
    var mounts = List[JobMount]()
    mounts.append(read^)
    mounts.append(write^)
    job.spec.mounts = mounts^
    return (job^, allocation^)


def native_start(job: JobRecord, allocation: AllocationRecord) raises -> JobStartSpec:
    """The start of a native job, to a host that reports `layered-rootfs`."""
    return build_with(job, allocation, layered(allow_list(), True))


def holding(
    keys: List[String], policy: NetworkPolicy
) raises -> Tuple[JobRecord, AllocationRecord]:
    """A native job holding the capabilities `keys` (each `true`), its network
    `policy`."""
    var made = native_records("reg/kbf-task")
    var job = made[0].copy()
    job.spec.network = policy
    for key in keys:
        _ = job.spec.constraints.capabilities.insert(key.copy(), String(FLAG_SET))
    return (job^, made[1].copy())


def start_open(job: JobRecord, allocation: AllocationRecord) raises -> JobStartSpec:
    """The start of `job` to a host whose agent gives the open network and
    reports `layered-rootfs`."""
    return build_with(job, allocation, layered(open_ceiling(), True))


def client(text: String) raises -> ClientName:
    """A client name."""
    return ClientName.parse(text)


def classed(
    class_: JobClass, policy: NetworkPolicy
) raises -> Tuple[JobRecord, AllocationRecord]:
    """A container job of `class_` at the network level `policy`, with no
    declared port."""
    var made = records()
    var job = made[0].copy()
    job.class_ = class_
    job.spec.network = policy
    job.spec.ports = List[DeclaredPort]()
    return (job^, made[1].copy())


def classed_host(
    egress_target: Bool, var trusted: OrderedSet[ClientName], layered_rootfs: Bool
) raises -> BeatContext:
    """The context of `host-a`, whose agent gives every network level and
    reports the egress class `target` when `egress_target`, and
    `layered-rootfs` when `layered_rootfs`, the configuration marking
    `trusted` trusted."""
    var host = context(open_ceiling())
    host.layered_rootfs = layered_rootfs
    host.classes = StartClasses(egress_target, trusted^)
    return host^


def guest() raises -> VmImage:
    """The guest image the VM jobs of the tests name."""
    return VmImage.of("linux-base", "c" * 64)


def vm_records() raises -> Tuple[JobRecord, AllocationRecord]:
    """A placed job that runs in a VM from `guest`, with no container image."""
    var made = records()
    var job = made[0].copy()
    job.spec.image = None
    job.spec.vm = Optional[VmJob](VmJob(image=guest(), outputs=List[String]()))
    return (job^, made[1].copy())


def vm_host(
    var reported: List[VmImage], layered_rootfs: Bool, vm_mounts: Bool
) raises -> BeatContext:
    """The context of `host-a`, whose agent reports the guest images `reported`,
    and `layered-rootfs` and `vm-mounts` as the flags say."""
    var host = context(allow_list())
    host.vm_images = reported^
    host.layered_rootfs = layered_rootfs
    host.vm_mounts = vm_mounts
    return host^


def sized_records(
    cpu_millis: UInt64, memory_bytes: UInt64, sized_from: Optional[SizedFrom]
) raises -> Tuple[JobRecord, AllocationRecord]:
    """A placed job asking `cpu_millis` and `memory_bytes` (zero: unnamed), and
    its allocation as `sized_from` sized it."""
    var made = records()
    var job = made[0].copy()
    var allocation = made[1].copy()
    job.spec.needs = Needs.shape(Resources.new(cpu_millis, memory_bytes, 0, None))
    allocation.sized_from = sized_from
    return (job^, allocation^)
