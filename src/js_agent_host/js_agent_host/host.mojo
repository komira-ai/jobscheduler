# =============================================================================
# host.mojo: the hello a Linux host sends: what was detected, lowered by the
# operator's flags.
#
# The port of `offer` and its helpers (`capped`, `class`, `capabilities`,
# `offered_disk_bytes`, `disk`, `memory_cap`, `id`) of `crates/js-agent/src/
# host.rs`, in the Rust order: detect the host, hold `--gpus`, `--cpu-millis`
# and `--memory-bytes` to what was detected, the GPU class, the capabilities,
# the disk, the memory cap of the cgroup, the host id, the GPU devices cut to
# the number offered, and last the hello. A refusal is an `OfferRefused` whose
# text is the Rust error's, word for word.
#
# Differences from Rust: the hello of a Mac is refused (its Xcode survey, bundle
# store and OS version probe are ported with the Mac agent); there is no bundle
# store, image reserve, signed identity or scratch quota in this hello, because
# the flags that ask for them are refused by name before `offer` is called.
# Programs are run through the caller's `CommandRunner`; files are read through
# the caller's `FileReader`.
# =============================================================================

from hostkeeper_hook import CommandRunner
from js_caps import (
    DISK_GIB,
    MEMORY_CAP_BYTES,
    detected_keys,
    is_mount_provider_key,
    report_only_keys,
)
from js_types import TextMap, normalise_arch
from js_wire import (
    DISPATCH_CAPABILITY,
    EGRESS_CAPABILITY,
    EGRESS_PORTS_CAPABILITY,
    HOST_JOBS_CAPABILITY,
    Hello,
    LOAD_ADMISSION_CAPABILITY,
    PER_JOB_CAPABILITY,
    Phase,
    ProtocolRange,
    SILENCE_BOUND_CAPABILITY,
    START_FENCE_CAPABILITY,
    WireShape,
)
from js_wire.limits import MAX_DISK_BYTES

from .cgroup import memory_bytes as cgroup_memory_bytes
from .facts import (
    GIB,
    Detected,
    Platform,
    accelerator,
    detect,
    free_bytes,
    host_id as machine_host_id,
    machine_id,
)
from .flags import AgentFlags, KeyValue
from .host_id import host_id_of
from .seams import FileReader

comptime _U64_MAX = UInt64(0xFFFF_FFFF_FFFF_FFFF)
comptime _VM_IMAGE = "vm.image"
comptime _SIM_PREFIX = "sim."


struct PreparedHello(Copyable, Movable):
    """The hello, and what the operator should be told about how it was made."""

    var hello: Hello
    """The hello to send."""
    var warnings: List[String]
    """Warnings, such as a failed GPU probe."""

    def __init__(out self, var hello: Hello, var warnings: List[String]):
        self.hello = hello^
        self.warnings = warnings^


@fieldwise_init
struct OfferRefused(Copyable, Movable, Writable):
    """Why the hello cannot be made: the text names the flag when a flag is at
    fault."""

    var message: String
    """What is wrong."""

    def write_to(self, mut writer: Some[Writer]):
        """Writes the message."""
        writer.write(self.message)


def capped(
    flag: String, wanted: Optional[UInt64], detected: UInt64
) raises OfferRefused -> UInt64:
    """The value of a flag that only lowers: the detected amount when the flag
    is absent, the flag's when it is not above it, otherwise a refusal naming
    the flag."""
    if not wanted:
        return detected
    var n = wanted.value()
    if n <= detected:
        return n
    raise OfferRefused(
        String(
            flag,
            ": ",
            n,
            " is above the ",
            detected,
            " detected; a flag only lowers what the host has",
        )
    )


def class_(
    given: Optional[String], count: UInt64, detected: Optional[String]
) raises OfferRefused -> Optional[String]:
    """The GPU class to report: the operator's name for it, or the detected
    one; none when no GPU is offered, and a refusal when one is named then."""
    if count == 0:
        if given:
            raise OfferRefused(
                String("--gpu-class: the host offers no GPU to name")
            )
        return None
    if given:
        return given.copy()
    return detected.copy()


def _is_detected(key: String) -> Bool:
    """Whether `key` is one a host reports itself and so cannot be given."""
    if (
        key == "os"
        or key == "arch"
        or key == PER_JOB_CAPABILITY
        or key == HOST_JOBS_CAPABILITY
        or key == START_FENCE_CAPABILITY
        or key == SILENCE_BOUND_CAPABILITY
        or key == DISPATCH_CAPABILITY
        or key == LOAD_ADMISSION_CAPABILITY
        or key == EGRESS_CAPABILITY
        or key == EGRESS_PORTS_CAPABILITY
        or key == _VM_IMAGE
    ):
        return True
    var own = detected_keys()
    for name in own:
        if name == key:
            return True
    if key.startswith(_SIM_PREFIX) or is_mount_provider_key(key):
        return True
    var reported = report_only_keys()
    for name in reported:
        if name == key:
            return True
    return False


def capabilities(
    platform: Platform, given: List[KeyValue]
) raises OfferRefused -> TextMap:
    """The capabilities to report: the operator's, and `os` and `arch` as
    detected, the architecture in the one spelling (`arm64`, never
    `aarch64`). A key the host reports itself is refused: the first given that
    is one."""
    for pair in given:
        if _is_detected(pair.key):
            raise OfferRefused(
                String(
                    "--capability: ", pair.key, " is detected and cannot be set"
                )
            )
    var out = TextMap()
    for pair in given:
        _ = out.insert(pair.key.copy(), pair.value.copy())
    _ = out.insert(String("os"), platform.os.copy())
    _ = out.insert(String("arch"), normalise_arch(platform.arch))
    return out^


def offered_disk_bytes(free: UInt64, low_water_gib: Optional[UInt64]) -> UInt64:
    """The bytes of disk to offer: `free` minus the low-water mark of
    `low_water_gib` GiB, at least 0 and at most what the wire takes."""
    var low_water = UInt64(0)
    if low_water_gib:
        var gib = low_water_gib.value()
        if gib > _U64_MAX // GIB:
            low_water = _U64_MAX
        else:
            low_water = gib * GIB
    var left = UInt64(0)
    if free > low_water:
        left = free - low_water
    return min(left, MAX_DISK_BYTES)


def offer[
    R: CommandRunner, F: FileReader
](
    flags: AgentFlags,
    platform: Platform,
    mut runner: R,
    files: F,
    agent_version: String,
    euid: UInt32,
) raises OfferRefused -> PreparedHello:
    """Detects the host and applies the flags: the hello of a Linux host, and
    the warnings to tell the operator. A Linux host whose cgroup path limits
    its memory reports the limit as `memory-cap-bytes`. `euid` is the user the
    agent runs as, who may own the facts file of `--host-id-from-facts`. The
    hello of a Mac is refused: this release does not serve it yet."""
    if platform.is_macos():
        raise OfferRefused(
            String(
                "the hello of a Mac is not served by this release yet; the"
                " Rust release of js-agent serves it"
            )
        )
    var no_metal = List[String]()
    var found = Optional[Detected]()
    try:
        found = Optional[Detected](detect(platform, runner, files, no_metal))
    except e:
        raise OfferRefused(e.message.copy())
    return _prepare(
        flags, platform, runner, files, agent_version, euid, found.value().copy()
    )


def _host_id[
    R: CommandRunner, F: FileReader
](
    flags: AgentFlags, platform: Platform, mut runner: R, files: F, euid: UInt32
) raises OfferRefused -> String:
    """The id to register under: the flags' choice, else the salted hash of
    the machine id."""
    try:
        var given = host_id_of(flags.host_id, flags.host_id_from_facts, euid, files)
        if given:
            return given.value()
    except e:
        raise OfferRefused(e.message.copy())
    try:
        return machine_host_id(machine_id(platform, runner, files))
    except e:
        raise OfferRefused(
            String("cannot read the machine id (", e, "); pass --host-id")
        )


def _prepare[
    R: CommandRunner, F: FileReader
](
    flags: AgentFlags,
    platform: Platform,
    mut runner: R,
    files: F,
    agent_version: String,
    euid: UInt32,
    detected: Detected,
) raises OfferRefused -> PreparedHello:
    """The hello of what `detected` found, lowered by `flags`."""
    var gpus = capped("--gpus", flags.gpus, detected.gpus.count)
    var cpu_millis = capped("--cpu-millis", flags.cpu_millis, detected.cpu_millis)
    var memory = capped("--memory-bytes", flags.memory_bytes, detected.memory_bytes)
    var gpu_class = class_(flags.gpu_class, gpus, detected.gpus.class_)
    var caps = capabilities(platform, flags.capabilities)
    if flags.scratch_low_water_gib and not flags.scratch_root:
        raise OfferRefused(
            String("--scratch-low-water-gib: needs --scratch-root")
        )
    var warnings = detected.warnings.copy()
    var disk_bytes = UInt64(0)
    if flags.scratch_root:
        try:
            var free = free_bytes(runner, flags.scratch_root.value())
            disk_bytes = offered_disk_bytes(free, flags.scratch_low_water_gib)
            _ = caps.insert(String(DISK_GIB), String(disk_bytes // GIB))
        except why:
            warnings.append(
                String(
                    "--scratch-root: cannot read the free disk (",
                    why,
                    "); disk-gib is not reported",
                )
            )
    var cap = cgroup_memory_bytes(files)
    if cap:
        _ = caps.insert(String(MEMORY_CAP_BYTES), String(cap.value()))
    var id = _host_id(flags, platform, runner, files, euid)
    var devices = detected.gpus.devices.copy()
    var keep = Int(min(gpus, UInt64(len(devices))))
    while len(devices) > keep:
        _ = devices.pop()
    var accel = accelerator(gpu_class, gpus, devices)
    var labels = TextMap()
    for pair in flags.labels:
        _ = labels.insert(pair.key.copy(), pair.value.copy())
    var shape = WireShape(
        cpu_millis, memory, gpus, disk_bytes, gpu_class^, None, accel^
    )
    var hello = Hello(
        ProtocolRange.this(),
        id^,
        flags.pool.copy(),
        agent_version.copy(),
        None,
        shape^,
        caps^,
        devices^,
        labels^,
        Phase.Serving,
        [],
        None,
        None,
        detected.swap_bytes.copy(),
        detected.zswap.copy(),
        detected.compressor.copy(),
        None,
    )
    return PreparedHello(hello^, warnings^)
