# =============================================================================
# js_job_service/validate_host.mojo -- the checks of a job's needs and of the
# host it asks for
# =============================================================================
#
# The port of `Asked`, `resources`, `isolation`, `Kept`, `host`,
# `major_version`, `accelerator_keys`, `wall`, `network`, `job_network` and
# `ISA_LEVEL_KEY` of crates/js-lease-server/src/job_api/validate.rs.
#
# What the job needs: a share of a host, or the whole host (`Asked`); the
# constraints admission reads (`Kept`), and the capabilities the tables record
# beside them: the ISA level, the least operating-system version, the Xcode
# build and the accelerator's keys, which `AcceleratorNeed.requested` checks
# with the booked GPUs. The capability vocabulary is the one a lease request
# speaks (design section 3.8).
#
# Differences from the Rust code:
# - `host` answers a `Hosted` (the `Kept` and the capabilities) where Rust
#   answers a tuple; the capabilities are a `TextMap`, which the caller turns
#   into the constraints' map once every key is in.
# - `wall` takes the ceiling in nanoseconds (`UInt64`); its whole seconds are
#   what `Duration::as_secs` gives.
# - An unknown enum number is a value none of the known constants equals.
# =============================================================================

from js_caps import XCODE
from js_jobs import Isolation, NetworkPolicy
from js_proto.job import Accelerator as AcceleratorMsg
from js_proto.job import Constraints as ConstraintsMsg
from js_proto.job import ExecMode as ExecModeMsg
from js_proto.job import Isolation as IsolationMsg
from js_proto.job import Needs as NeedsMsg
from js_proto.job import NetworkLevel as NetworkLevelMsg
from js_types import (
    ACCEL_COUNT_KEY,
    ACCEL_FORM_FACTOR_KEY,
    ACCEL_INTERCONNECT_KEY,
    ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY,
    ACCEL_VENDOR_KEY,
    ExecMode,
    IsaLevel,
    JobNetwork,
    MAX_OPEN_FILES,
    MIN_OPEN_FILES,
    OS_VERSION_KEY,
    Os,
    Resources,
    TextMap,
    normalise_arch,
)
from js_wire import is_xcode_build

from js_job_service.validate_fault import Fault

comptime ISA_LEVEL_KEY = "isa_level"
"""The capability key a job's least ISA level is recorded under: the key a
lease request names it by."""

comptime _NANOS_PER_SECOND: UInt64 = 1_000_000_000


def default_needs() -> NeedsMsg:
    """The `Needs` message a job that sends none has: every field unset."""
    return NeedsMsg(
        cpu_millis=UInt64(0),
        memory_bytes=UInt64(0),
        disk_bytes=None,
        gpus=UInt32(0),
        gpu_class=String(),
        whole_host=False,
        open_files=None,
    )


def default_constraints() -> ConstraintsMsg:
    """The `Constraints` message a job that sends none has: every field
    unset."""
    return ConstraintsMsg(
        os=String(),
        arch=String(),
        exec=ExecModeMsg(ExecModeMsg.EXEC_MODE_UNSPECIFIED),
        isa_level=String(),
        accelerator=None,
        isolation=IsolationMsg(IsolationMsg.ISOLATION_UNSPECIFIED),
        os_version=String(),
        xcode=String(),
        fuse_device=False,
    )


struct Asked(Copyable, Movable):
    """What the job needs: a share of a host (`Asked.shape`) or the whole host
    (`Asked.whole_host`)."""

    var whole: Bool
    """True when the job asks for the whole host."""
    var resources: Resources
    """The resources admission asks a host to hold: the share asked for, or
    the default (all zero) for the whole host."""

    def __init__(out self, whole: Bool, var resources: Resources):
        """The need of the whole host (`whole`) or of a share, `resources`."""
        self.whole = whole
        self.resources = resources^

    def is_whole_host(self) -> Bool:
        """Whether the job asks for the whole host."""
        return self.whole

    def shape(self) -> Resources:
        """The resources admission asks a host to hold."""
        return self.resources.copy()


def resources(
    needs: Optional[NeedsMsg], constraints: ConstraintsMsg
) raises Fault -> Asked:
    """The resources of `needs` (absent: none), the GPU class taken from
    `gpu_class`, else from the accelerator model of `constraints`. Raises
    `spec.needs` for a whole-host need beside any other, `spec.needs.gpus` for
    a class and no GPU, `spec.needs.gpuClass` for GPUs and no class,
    `spec.needs.openFiles` for an ask outside `MIN_OPEN_FILES` to
    `MAX_OPEN_FILES`."""
    var given = default_needs()
    if needs:
        given = needs.value().copy()
    if given.whole_host:
        var alone = (
            given.cpu_millis == 0
            and given.memory_bytes == 0
            and not given.disk_bytes
            and given.gpus == 0
            and given.gpu_class.byte_length() == 0
            and not given.open_files
        )
        if not alone:
            raise Fault.field("spec.needs")
        return Asked(True, Resources.default())
    # The accelerator's model is the class only of a job that counts GPUs: a
    # class without a count is refused by name, a model without one asks for
    # no GPU.
    var model = Optional[String]()
    if Bool(constraints.accelerator) and given.gpus > 0:
        model = constraints.accelerator.value().model.copy()
    var class_ = model^
    if given.gpu_class.byte_length() > 0:
        class_ = Optional[String](given.gpu_class.copy())
    var made: Resources
    try:
        made = Resources.new(
            given.cpu_millis, given.memory_bytes, UInt64(given.gpus), class_^
        )
    except:
        # A class with no GPU, or GPUs of no class.
        if given.gpus == 0:
            raise Fault.field("spec.needs.gpus")
        raise Fault.field("spec.needs.gpuClass")
    var open_files = UInt64(0)
    if given.open_files:
        var files = given.open_files.value()
        if files < MIN_OPEN_FILES or files > MAX_OPEN_FILES:
            raise Fault.field("spec.needs.openFiles")
        open_files = files
    var disk = UInt64(0)
    if given.disk_bytes:
        disk = given.disk_bytes.value()
    return Asked(False, made^.with_disk_bytes(disk).with_open_files(open_files))


def isolation(value: IsolationMsg) raises Fault -> Isolation:
    """How the job is confined: unspecified reads as contained, an unknown
    value is refused naming `spec.constraints.isolation`."""
    if (
        value.value == IsolationMsg.ISOLATION_UNSPECIFIED
        or value.value == IsolationMsg.ISOLATION_CONTAINED
    ):
        return Isolation.Contained
    if value.value == IsolationMsg.ISOLATION_HOST:
        return Isolation.Host
    raise Fault.field("spec.constraints.isolation")


struct Kept(Copyable, Movable):
    """The constraints admission reads, each none when the job leaves it
    empty."""

    var os: Optional[String]
    """The operating system, a name `Os` knows."""
    var arch: Optional[String]
    """The architecture, `aarch64` as `arm64`."""
    var exec: Optional[ExecMode]
    """How the host runs the job."""
    var isa_level: Optional[IsaLevel]
    """The least ISA level."""
    var os_version: Optional[UInt32]
    """The least major version of the host's operating system."""

    def __init__(
        out self,
        var os: Optional[String],
        var arch: Optional[String],
        var exec: Optional[ExecMode],
        var isa_level: Optional[IsaLevel],
        var os_version: Optional[UInt32],
    ):
        """The constraints with these members."""
        self.os = os^
        self.arch = arch^
        self.exec = exec^
        self.isa_level = isa_level^
        self.os_version = os_version^


struct Hosted(Movable):
    """The constraints of a job and the capabilities the tables record beside
    them."""

    var kept: Kept
    """The constraints admission reads."""
    var capabilities: TextMap
    """The capabilities recorded so far: the ISA level, the operating-system
    version, the Xcode build and the accelerator's keys."""

    def __init__(out self, var kept: Kept, var capabilities: TextMap):
        """The constraints `kept` and the `capabilities` beside them."""
        self.kept = kept^
        self.capabilities = capabilities^


def _given(text: String) -> Optional[String]:
    """`text`, none when it is empty."""
    if text.byte_length() == 0:
        return None
    return text.copy()


def host(constraints: ConstraintsMsg) raises Fault -> Hosted:
    """The constraints of a job, and the capabilities the tables record beside
    them. Raises the `Fault` of the first of `os`, `exec`, `isaLevel`,
    `osVersion` and `xcode` (in that order) that is not valid."""
    var os = _given(constraints.os)
    if os:
        try:
            _ = Os.parse(os.value())
        except:
            raise Fault.field("spec.constraints.os")
    var arch = Optional[String]()
    var arch_given = _given(constraints.arch)
    if arch_given:
        arch = normalise_arch(arch_given.value())
    var exec = Optional[ExecMode]()
    if constraints.exec.value == ExecModeMsg.EXEC_MODE_UNSPECIFIED:
        pass
    elif constraints.exec.value == ExecModeMsg.EXEC_MODE_CONTAINER:
        exec = ExecMode.Container
    elif constraints.exec.value == ExecModeMsg.EXEC_MODE_SANDBOX_EXEC:
        exec = ExecMode.SandboxExec
    else:
        raise Fault.field("spec.constraints.exec")
    var isa_level = Optional[IsaLevel]()
    var isa_text = _given(constraints.isa_level)
    if isa_text:
        try:
            isa_level = IsaLevel.parse(isa_text.value())
        except:
            raise Fault.field("spec.constraints.isaLevel")
    var os_version = Optional[UInt32]()
    var version_text = _given(constraints.os_version)
    if version_text:
        os_version = major_version(version_text.value())
        if not os_version:
            raise Fault.field("spec.constraints.osVersion")
    var xcode = _given(constraints.xcode)
    if Bool(xcode) and not is_xcode_build(xcode.value()):
        raise Fault.field("spec.constraints.xcode")
    var capabilities = TextMap()
    if os_version:
        _ = capabilities.insert(
            String(OS_VERSION_KEY), String(os_version.value())
        )
    if xcode:
        _ = capabilities.insert(String(XCODE), xcode.value().copy())
    if isa_text:
        _ = capabilities.insert(
            String(ISA_LEVEL_KEY), isa_text.value().copy()
        )
    if constraints.accelerator:
        var keys = accelerator_keys(constraints.accelerator.value())
        var names = keys.keys()
        var values = keys.values()
        for i in range(len(names)):
            _ = capabilities.insert(names[i].copy(), values[i].copy())
    return Hosted(
        Kept(os^, arch^, exec^, isa_level^, os_version^), capabilities^
    )


def major_version(text: String) -> Optional[UInt32]:
    """The major version `text` states: one to four ASCII digits with no
    leading zero, and at least 1; none for any other text."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 4:
        return None
    var value = UInt32(0)
    for b in bytes:
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        value = value * 10 + UInt32(b - UInt8(ord("0")))
    if bytes[0] == UInt8(ord("0")):
        return None
    return value


def accelerator_keys(accelerator: AcceleratorMsg) -> TextMap:
    """The `accelerator.*` capability entries of `accelerator`, one per field
    it gives."""
    var out = TextMap()
    if accelerator.vendor:
        _ = out.insert(String(ACCEL_VENDOR_KEY), accelerator.vendor.value().copy())
    if accelerator.model:
        _ = out.insert(String(ACCEL_MODEL_KEY), accelerator.model.value().copy())
    if accelerator.count:
        _ = out.insert(
            String(ACCEL_COUNT_KEY), String(accelerator.count.value())
        )
    if accelerator.memory_per_device_gib:
        _ = out.insert(
            String(ACCEL_MEMORY_GIB_KEY),
            String(accelerator.memory_per_device_gib.value()),
        )
    if accelerator.interconnect:
        _ = out.insert(
            String(ACCEL_INTERCONNECT_KEY), accelerator.interconnect.value().copy()
        )
    if accelerator.form_factor:
        _ = out.insert(
            String(ACCEL_FORM_FACTOR_KEY), accelerator.form_factor.value().copy()
        )
    return out^


def wall(seconds: Optional[UInt64], ceiling_ns: UInt64) raises Fault -> UInt64:
    """The wall limit in seconds: present, above 0, and at most the ceiling
    (whole seconds of `ceiling_ns`). Raises `Fault.wall_not_positive` for an
    absent limit and for 0, `Fault.wall_above_ceiling` for one above the
    ceiling."""
    if not seconds or seconds.value() == 0:
        raise Fault.wall_not_positive()
    if seconds.value() > ceiling_ns // _NANOS_PER_SECOND:
        raise Fault.wall_above_ceiling()
    return seconds.value()


def network(level: NetworkLevelMsg) raises Fault -> NetworkPolicy:
    """The network policy of the level `level`; unspecified is none. Raises
    `spec.network` for a level this release does not know."""
    if (
        level.value == NetworkLevelMsg.NETWORK_LEVEL_UNSPECIFIED
        or level.value == NetworkLevelMsg.NETWORK_LEVEL_NONE
    ):
        return NetworkPolicy.Nothing
    if level.value == NetworkLevelMsg.NETWORK_LEVEL_ALLOW_LIST:
        return NetworkPolicy.AllowList
    if level.value == NetworkLevelMsg.NETWORK_LEVEL_OPEN:
        return NetworkPolicy.Open
    raise Fault.field("spec.network")


def job_network(policy: NetworkPolicy) -> JobNetwork:
    """The network level admission asks a host's ceiling to cover."""
    if policy == NetworkPolicy.Nothing:
        return JobNetwork.None_
    if policy == NetworkPolicy.AllowList:
        return JobNetwork.AllowList
    return JobNetwork.Open
