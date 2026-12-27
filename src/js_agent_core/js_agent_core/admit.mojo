# =============================================================================
# admit.mojo: whether the agent takes a start, judged before anything is
# booked or made: the first rule the start breaks names the refusal, in the
# order the Rust agent judges them.
#
# The port of `admit`, `admit_body` and `admit_exclusive` of
# crates/js-agent/src/lifecycle/machine/mod.rs and exclusive.rs. A pure
# function of the start and of what the lifecycle holds (`Standing`), so the
# order of the rules is tested apart from the machine.
#
# Differences from Rust: the hold file of the update hook's drain (step J22),
# the bundle store, the scratch quota, the run-files directory, the FUSE
# device, the job file system (layers and mounts of the start), the host
# ports and the egress check are not ported in this step, so a start that asks
# for one of them is refused with the code the Rust agent gives a host
# without it (`bundle-unsupported`, `files-unsupported`, `fuse-*-not-allowed`,
# `rootfs-unsupported-here`, `input-not-allowed`, `egress-unchecked`,
# `xcode-not-held`, `run-unsupported`, `native-unsupported`), never run with
# the request ignored. The job environment check (`check_env`) and the
# refusal of named mounts by a runtime that cannot bind them
# (`binds_named_mounts`) are not ported either: this step's runtime takes no
# environment and binds every mount it is given. The rules of the wire (no wall time, a reserved label, a
# fence with no allocation, ...) are the reply's check (`HeartbeatReply.
# validate`), as in Rust, not this function's.
# =============================================================================

from js_types import JobNetwork
from js_wire import Isolation, JobSpec
from js_wire.refusal import (
    BUNDLE_UNSUPPORTED,
    FUSE_DEVICE_NOT_ALLOWED,
    FUSE_JOBS_NOT_ALLOWED,
    HOST_JOBS_NOT_ALLOWED,
    HOST_TAINTED,
    INPUT_NOT_ALLOWED,
    INVALID_MOUNT,
    LIMITS_EXCEED_SHAPE,
    NATIVE_UNSUPPORTED,
    NO_CAPACITY,
    ROOTFS_UNSUPPORTED_HERE,
    RUN_UNSUPPORTED,
    SILENCE_STOP,
    XCODE_NOT_HELD,
)

from .codes import (
    DETAIL_EGRESS_UNCHECKED,
    DETAIL_FILES_NEED_CONTAINER,
    DETAIL_FILES_UNSUPPORTED,
    DETAIL_GPU_UNSUPPORTED,
)
from .config import Capacity, MountRoots
from .exclusive import Hold
from .runtime import Refusal, ResolvedMount


@fieldwise_init
struct Given(ImplicitlyCopyable, Copyable, Movable):
    """What a job start asks for beyond its run spec: a VM, the FUSE device, a
    job file system, host ports or an Xcode. A run spec started by itself asks
    for none of them."""

    # A VM start.
    var vm: Bool
    # The FUSE device, with the job's own mount namespace.
    var fuse: Bool
    # The FUSE device alone.
    var fuse_device: Bool
    # Layers or mounts of a job file system.
    var rootfs: Bool
    # Host ports forwarded into the job.
    var host_ports: Bool
    # An Xcode build.
    var xcode: Bool

    @staticmethod
    def nothing() -> Self:
        """A start that asks for nothing beyond its run spec."""
        return Self(False, False, False, False, False, False)


@fieldwise_init
struct Standing(Copyable, Movable):
    """What the lifecycle holds when it judges a start."""

    # Whether the host is tainted.
    var tainted: Bool
    # The silence when it reached the bound; none before.
    var silenced: Optional[UInt64]
    # The whole-node lease the host is held for.
    var exclusive: Optional[Hold]
    # Whether the operator consents to host jobs.
    var allow_host_jobs: Bool
    # Whether the runtime's containers can use a GPU.
    var supports_gpus: Bool
    # Why the runtime refuses a VM start; none when it runs VMs.
    var vm_refusal: Optional[Refusal]
    # The shape the agent offers.
    var capacity: Capacity
    # The scratch disk the held jobs booked.
    var used_disk: UInt64
    # The GPUs the held jobs hold.
    var used_gpus: List[UInt32]
    # Whether a slot is free.
    var has_room: Bool


def _refusal(code: StaticString, why: String) -> Refusal:
    return Refusal(String(code), why.copy())


def _holds(list: List[UInt32], value: UInt32) -> Bool:
    for v in list:
        if v == value:
            return True
    return False


def admit(
    spec: JobSpec,
    given: Given,
    standing: Standing,
    mounts: MountRoots,
    mut resolved: List[ResolvedMount],
) -> Optional[Refusal]:
    """The refusal of the first rule `spec` breaks, or none when the agent
    takes it; the mounts it resolves are appended to `resolved`."""
    if standing.tainted:
        return _refusal(HOST_TAINTED, "this host is tainted")
    if standing.silenced:
        return _refusal(SILENCE_STOP, "the server was not heard for " + String(standing.silenced.value()) + " ms")
    if spec.bundle:
        return _refusal(BUNDLE_UNSUPPORTED, "this agent holds no bundle store")
    if given.vm:
        if standing.vm_refusal:
            return standing.vm_refusal.value().copy()
    else:
        if given.xcode:
            return _refusal(XCODE_NOT_HELD, "this agent runs no Xcode")
        if spec.native:
            return _refusal(NATIVE_UNSUPPORTED, "this agent runs no native jobs")
        if spec.run:
            return _refusal(RUN_UNSUPPORTED, "this agent runs an image's own command and no run body yet")
    if standing.exclusive:
        ref hold = standing.exclusive.value()
        if hold.lease != spec.lease_id:
            return _refusal(NO_CAPACITY, "this host is held whole for another lease")
        if not hold.ready:
            return _refusal(NO_CAPACITY, "this host is not ready for its whole-node lease")
    var host = spec.isolation == Isolation.Host
    if host and not standing.allow_host_jobs:
        return _refusal(HOST_JOBS_NOT_ALLOWED, "this agent runs no host jobs")
    if given.fuse:
        return _refusal(FUSE_JOBS_NOT_ALLOWED, "this agent gives no job the FUSE device")
    if given.fuse_device:
        return _refusal(FUSE_DEVICE_NOT_ALLOWED, "this agent gives no job the FUSE device alone")
    if len(spec.files) > 0 and host:
        return _refusal(DETAIL_FILES_NEED_CONTAINER, "run files are delivered to contained jobs only")
    if len(spec.files) > 0:
        return _refusal(DETAIL_FILES_UNSUPPORTED, "this agent has no run files directory")
    if len(spec.gpu_indices) > 0 and not standing.supports_gpus:
        return _refusal(DETAIL_GPU_UNSUPPORTED, "containers on this host cannot use a GPU")
    var disk = spec.limits.disk_bytes.value() if spec.limits.disk_bytes else UInt64(0)
    ref offered = standing.capacity
    var fits = (
        spec.limits.cpu_millis <= offered.cpu_millis
        and spec.limits.memory_bytes <= offered.memory_bytes
        and disk <= offered.disk_bytes
    )
    for gpu in spec.gpu_indices:
        if not offered.offers_gpu(gpu):
            fits = False
    if not fits:
        return _refusal(LIMITS_EXCEED_SHAPE, "the job is larger than the machine")
    var free_disk = offered.disk_bytes - standing.used_disk if offered.disk_bytes > standing.used_disk else UInt64(0)
    var room = disk <= free_disk and standing.has_room
    for gpu in spec.gpu_indices:
        if _holds(standing.used_gpus, gpu):
            room = False
    if not room:
        return _refusal(NO_CAPACITY, "the job does not fit what is free")
    for mount in spec.mounts:
        try:
            resolved.append(mounts.resolve(mount))
        except e:
            return _refusal(INVALID_MOUNT, e.message)
    if not given.vm and given.rootfs:
        return _refusal(ROOTFS_UNSUPPORTED_HERE, "this agent assembles no job file system")
    if given.host_ports:
        return _refusal(INPUT_NOT_ALLOWED, "this agent forwards no host port")
    if not host and not given.vm and spec.network != JobNetwork.None_:
        return _refusal(DETAIL_EGRESS_UNCHECKED, "this agent checks no egress")
    return None
