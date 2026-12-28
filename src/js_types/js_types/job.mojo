# =============================================================================
# job.mojo: what a job is, said once: the container it runs and what it needs
# of a host.
#
# The port of `js_types::job` (crates/js-types/src/job.rs), and of
# `js_types::request` (crates/js-types/src/request.rs): `Request` and
# `RequestError` are defined here, and `request.mojo` names them.
#
# A job never names a cloud, an image of a machine or an instance type; those
# live in the pool that serves it. `JobContainer` is the container,
# `Requirements` is the host it needs. A lease request still carries resources
# and capabilities only, so `Requirements.from_request` reads `os`, `arch`,
# `isa_level`, `os_version`, `disk-gib`, `exec` and the `accelerator.*` keys
# from the capabilities the request requires. A job's image is built for one
# platform (`Os` and `Arch`): `Requirements.with_image_platform` adds it to
# what the request asked for.
#
# What the port does differently from Rust:
#
#   - `Requirements.from_request` takes a `Request`, and `Request.validate`
#     calls `Requirements.try_from_request`: in Rust the two files import each
#     other. Here `Request` and `RequestError` are defined in this module, so
#     that no import cycle arises, and `request.mojo` imports them from here.
#   - The capability keys `ARCH_KEY`, `ISA_LEVEL_KEY`, `OS_VERSION_KEY` and
#     `DISK_GIB_KEY` are defined in `shape.mojo` (which comes first) and
#     imported here.
#   - `Os` has no serde form: its wire text is its name (`Os.name`,
#     `Os.parse`).
#   - `Request.max_wall` is `max_wall_ns`, nanoseconds; `Request.labels` is a
#     `TextMap`.
#   - The platform `Option<(Os, Arch)>` of a `JobContainer` is an
#     `Optional[Platform]`.
#   - `Requirements.with_image_platform` returns the joined requirements and
#     leaves the ones it is called on as they were.
#   - Text that must be a whole number is read as Rust's `str::parse` of an
#     unsigned integer reads it: an optional leading `+`, then one or more
#     ASCII digits, nothing else, and a value that fits the type.
# =============================================================================

from ._debug import debug_quoted
from .accel import AcceleratorNeed
from .accel_vocab import AccelError
from .digest import DigestRef, DigestRefError
from .ids import ClassId, HostId
from .isa import Arch, IsaLevel, normalise_arch
from .labels import LabelError, Labels, ReservedKey
from .network import JobNetwork, PortMap
from .resources import Resources
from .shape import (
    ARCH_KEY,
    Capabilities,
    DISK_GIB_KEY,
    ISA_LEVEL_KEY,
    OS_VERSION_KEY,
)
from .text_map import TextMap

# The capability key a request names its operating system by.
comptime OS_KEY: StaticString = "os"
# The capability key a host reports its swap size under, in whole bytes, as
# its agent's hello stated it. A request cannot name it.
comptime SWAP_BYTES_KEY: StaticString = "swap-bytes"
# The capability key a host reports zswap under: present with the value `true`
# when its agent's hello stated zswap on, absent otherwise. A request cannot
# name it.
comptime ZSWAP_KEY: StaticString = "zswap"
# The capability key a host reports macOS's compressor-and-swap fact under:
# `true` when its agent's hello stated the compressor and swap active, `false`
# when it stated either inactive, absent when the hello stated nothing. A
# request cannot name it.
comptime COMPRESSOR_KEY: StaticString = "compressor"
# The capability key a request names the mode its host runs jobs in by. A host
# reports the mode it runs in under it.
comptime EXEC_KEY: StaticString = "exec"
# Bytes in a GiB.
comptime _GIB: UInt64 = 1 << 30
comptime _U64_MAX: UInt64 = 18446744073709551615
comptime _U32_MAX: UInt64 = 4294967295


def _parse_unsigned(text: String, max_value: UInt64) -> Optional[UInt64]:
    """The whole number `text` spells, as Rust's `str::parse` of an unsigned
    integer reads it (an optional `+`, then ASCII digits only), or None when it
    spells none or the number is above `max_value`."""
    var bytes = List[UInt8]()
    bytes.extend(Span(text.as_bytes()))
    var stop = len(bytes)
    var i = 0
    if stop > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i >= stop:
        return Optional[UInt64]()
    var acc = UInt64(0)
    while i < stop:
        var c = bytes[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return Optional[UInt64]()
        var digit = UInt64(c - UInt8(ord("0")))
        if acc > (max_value - digit) // 10:
            return Optional[UInt64]()
        acc = acc * 10 + digit
        i += 1
    return Optional[UInt64](acc)


def _opt_eq[T: Copyable & Equatable](a: Optional[T], b: Optional[T]) -> Bool:
    """Whether both optionals are empty, or both hold equal values."""
    if not a or not b:
        return not a and not b
    return a.value() == b.value()


def _list_eq[T: Copyable & Equatable](a: List[T], b: List[T]) -> Bool:
    """Whether both lists hold equal values in the same order."""
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


# =============================================================================
# ExecMode
# =============================================================================


struct ExecMode(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """How a host runs a job: `ExecMode.Container` or `ExecMode.SandboxExec`."""

    var _v: UInt8

    # In a container, through the host's container runtime.
    comptime Container = ExecMode(UInt8(0))
    # Natively, under a `sandbox-exec` profile (macOS).
    comptime SandboxExec = ExecMode(UInt8(1))

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def parse(text: String) raises UnknownExecMode -> Self:
        """The mode `text` names: `container` or `sandbox-exec`, exactly."""
        if text == "container":
            return Self.Container
        elif text == "sandbox-exec":
            return Self.SandboxExec
        raise UnknownExecMode(text.copy())

    def name(self) -> String:
        """The text that names the mode in a pool's `exec` and in a hello."""
        if self == Self.Container:
            return String("container")
        return String("sandbox-exec")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v


@fieldwise_init
struct UnknownExecMode(Copyable, Movable, Equatable, Writable):
    """A string that names no execution mode."""

    # The text that named none.
    var value: String

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "unknown execution mode ",
            debug_quoted(self.value),
            "; known: container, sandbox-exec",
        )

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value


# =============================================================================
# Os
# =============================================================================


struct Os(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """An operating system a job's image is built for: the closed set a start
    and a request name it by. On the wire it is its name (`Os.name`); any
    other text is refused by `Os.parse`."""

    var _v: UInt8

    # Linux: `linux`.
    comptime Linux = Os(UInt8(0))
    # macOS: `macos`.
    comptime Macos = Os(UInt8(1))

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def parse(text: String) raises UnknownOs -> Self:
        """`linux` or `macos`, exactly: no other spelling and no other case."""
        if text == "linux":
            return Self.Linux
        elif text == "macos":
            return Self.Macos
        raise UnknownOs(text.copy())

    def name(self) -> String:
        """The name a request, a host and a start use: `linux` or `macos`."""
        if self == Self.Linux:
            return String("linux")
        return String("macos")

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v


@fieldwise_init
struct UnknownOs(Copyable, Movable, Equatable, Writable):
    """A string that names no operating system of `Os`."""

    # The text that named none.
    var value: String

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "unknown operating system ",
            debug_quoted(self.value),
            "; known: linux, macos",
        )

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value


# =============================================================================
# ImageDigestRef
# =============================================================================


struct ImageRefError(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Writable
):
    """Why text is not an image reference with a digest."""

    var _v: UInt8

    # There is no `@` and so no digest.
    comptime NoDigest = ImageRefError(UInt8(0))
    # The digest is not `sha256:` followed by 64 lower case hex digits.
    comptime BadDigest = ImageRefError(UInt8(1))
    # The name before the `@` is empty or holds a character that is not
    # printable ASCII without spaces.
    comptime BadName = ImageRefError(UInt8(2))

    def __init__(out self, v: UInt8):
        self._v = v

    def write_to(self, mut writer: Some[Writer]):
        if self == Self.NoDigest:
            writer.write(
                "an image reference needs a digest: name@sha256:<64 hex digits>"
            )
        elif self == Self.BadDigest:
            writer.write(
                "the digest must be sha256: followed by 64 lower case hex digits"
            )
        else:
            writer.write(
                "the image name must be non-empty printable ASCII without spaces"
            )

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


struct ImageDigestRef(Copyable, Movable, Equatable):
    """An image reference that pins its content: `name[:tag]@sha256:<hex>`.
    The type holds the digest, so a value of it cannot name a tag that moves.
    The full grammar of the name (registry, path, tag) is checked where a run
    is started, not here."""

    var _v: DigestRef

    def __init__(out self, var core: DigestRef):
        self._v = core^

    @staticmethod
    def parse(text: String) raises ImageRefError -> Self:
        """The reference `text`; raises the `ImageRefError` naming what is
        missing or malformed."""
        try:
            return Self(DigestRef.parse(text))
        except e:
            if e == DigestRefError.NoDigest:
                raise ImageRefError.NoDigest
            elif e == DigestRefError.BadDigest:
                raise ImageRefError.BadDigest
            raise ImageRefError.BadName

    def name(self) -> String:
        """The name, with its tag if it has one."""
        return String(self._v.name())

    def digest(self) -> String:
        """The digest, as `sha256:<hex>`."""
        return String(self._v.digest())

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return not self == other


# =============================================================================
# JobContainer
# =============================================================================


@fieldwise_init
struct Platform(Copyable, Movable, Equatable):
    """The platform of an image manifest: its operating system and its CPU
    architecture."""

    var os: Os
    var arch: Arch

    def __eq__(self, other: Self) -> Bool:
        return self.os == other.os and self.arch == other.arch

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct JobContainer(Copyable, Movable, Equatable):
    """The job's container request: the image, command, platform, network and
    ports the job asks for. The host side builds its own per-lease container
    from it."""

    # The image, pinned by digest.
    var image: ImageDigestRef
    # The command and its arguments.
    var command: List[String]
    # The platform of the image manifest the digest pins, when the job names
    # it. None: not named (a job from before the field).
    var platform: Optional[Platform]
    # How much network the container has: `JobNetwork.None_` (loopback only)
    # unless the job asks for more. The agent's ceiling is the most it may ask
    # for.
    var network: JobNetwork
    # The ports the job declares, none by default. A host port is the agent's
    # to allow.
    var ports: List[PortMap]

    @staticmethod
    def new(var image: ImageDigestRef, var command: List[String]) -> Self:
        """The container that runs `command` in `image`, with no platform
        named, no network (`JobNetwork.None_`) and no ports."""
        return Self(
            image=image^,
            command=command^,
            platform=Optional[Platform](),
            network=JobNetwork.None_,
            ports=List[PortMap](),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.image == other.image
            and _list_eq(self.command, other.command)
            and _opt_eq(self.platform, other.platform)
            and self.network == other.network
            and _list_eq(self.ports, other.ports)
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


# =============================================================================
# RequirementsError, PlatformConflict
# =============================================================================


struct RequirementsError(Copyable, Movable, Equatable, Writable):
    """Why a request's `disk-gib`, `exec`, `isa_level`, `os_version` or
    `accelerator.*` capabilities are not a requirement. Build one with the
    static method of its variant."""

    var _tag: UInt8
    # The text refused: meaningful for BadDisk, BadExec, BadIsaLevel and
    # BadOsVersion.
    var value: String
    # The accelerator refusal: meaningful for BadAccelerator.
    var accel: Optional[AccelError]
    # The devices the need asks for: meaningful for CountNotBooked.
    var count: UInt32
    # The GPUs the resources book: meaningful for CountNotBooked.
    var gpus: UInt64

    def __init__(
        out self,
        tag: UInt8,
        var value: String,
        var accel: Optional[AccelError],
        count: UInt32,
        gpus: UInt64,
    ):
        self._tag = tag
        self.value = value^
        self.accel = accel^
        self.count = count
        self.gpus = gpus

    @staticmethod
    def BadDisk(var value: String) -> Self:
        """`disk-gib` is not a whole number of GiB that fits in bytes."""
        return Self(UInt8(0), value^, Optional[AccelError](), UInt32(0), UInt64(0))

    @staticmethod
    def BadExec(var value: String) -> Self:
        """`exec` names no execution mode."""
        return Self(UInt8(1), value^, Optional[AccelError](), UInt32(0), UInt64(0))

    @staticmethod
    def BadIsaLevel(var value: String) -> Self:
        """`isa_level` names no ISA level."""
        return Self(UInt8(2), value^, Optional[AccelError](), UInt32(0), UInt64(0))

    @staticmethod
    def BadOsVersion(var value: String) -> Self:
        """`os_version` is not a whole major version number."""
        return Self(UInt8(3), value^, Optional[AccelError](), UInt32(0), UInt64(0))

    @staticmethod
    def BadAccelerator(var value: AccelError) -> Self:
        """An `accelerator.*` key holds a value that is not valid."""
        return Self(
            UInt8(4), String(), Optional[AccelError](value^), UInt32(0), UInt64(0)
        )

    @staticmethod
    def CountWithoutModel() -> Self:
        """`accelerator.count` asks for devices without a model, from
        `accelerator.model` or the booked GPU class. A booked GPU count needs
        a class (a lease is stored with both), so a count names its model."""
        return Self(UInt8(5), String(), Optional[AccelError](), UInt32(0), UInt64(0))

    @staticmethod
    def CountNotBooked(count: UInt32, gpus: UInt64) -> Self:
        """`accelerator.count` asks for more devices than the request books in
        its resources, so the devices it needs would not be booked."""
        return Self(UInt8(6), String(), Optional[AccelError](), count, gpus)

    def is_bad_disk(self) -> Bool:
        """Whether this is `BadDisk`."""
        return self._tag == 0

    def is_bad_exec(self) -> Bool:
        """Whether this is `BadExec`."""
        return self._tag == 1

    def is_bad_isa_level(self) -> Bool:
        """Whether this is `BadIsaLevel`."""
        return self._tag == 2

    def is_bad_os_version(self) -> Bool:
        """Whether this is `BadOsVersion`."""
        return self._tag == 3

    def is_bad_accelerator(self) -> Bool:
        """Whether this is `BadAccelerator`."""
        return self._tag == 4

    def is_count_without_model(self) -> Bool:
        """Whether this is `CountWithoutModel`."""
        return self._tag == 5

    def is_count_not_booked(self) -> Bool:
        """Whether this is `CountNotBooked`."""
        return self._tag == 6

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == 0:
            writer.write(
                "disk-gib must be a whole number of GiB below 2^34, not ",
                debug_quoted(self.value),
            )
        elif self._tag == 1:
            writer.write(
                "exec must be container or sandbox-exec, not ",
                debug_quoted(self.value),
            )
        elif self._tag == 2:
            writer.write(
                "isa_level must be x86-64-v1 to x86-64-v4 or armv8.0-a to"
                " armv8.4-a, not ",
                debug_quoted(self.value),
            )
        elif self._tag == 3:
            writer.write(
                "os_version must be a whole major version number such as 26,"
                " not ",
                debug_quoted(self.value),
            )
        elif self._tag == 4:
            writer.write("accelerator: ")
            if self.accel:
                writer.write(self.accel.value())
        elif self._tag == 5:
            writer.write(
                "accelerator.model is required when accelerator.count is above"
                " zero"
            )
        else:
            writer.write(
                "accelerator.count ",
                self.count,
                " is more than the ",
                self.gpus,
                " gpus the request books",
            )

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag <= 3:
            return self.value == other.value
        elif self._tag == 4:
            return _opt_eq(self.accel, other.accel)
        elif self._tag == 5:
            return True
        return self.count == other.count and self.gpus == other.gpus

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct PlatformConflict(Copyable, Movable, Equatable, Writable):
    """The request asks for another operating system or architecture than the
    job's image is built for (`Requirements.with_image_platform`). It is its
    own type, not a `RequirementsError`, because reading a request never meets
    it."""

    # `os` or `arch`: the one that differs (`os` when both do).
    var os_or_arch: String

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "the request asks for another ",
            self.os_or_arch,
            " than the job's image is built for",
        )

    def __eq__(self, other: Self) -> Bool:
        return self.os_or_arch == other.os_or_arch

    def __ne__(self, other: Self) -> Bool:
        return self.os_or_arch != other.os_or_arch


# =============================================================================
# Request, RequestError (request.rs)
# =============================================================================


struct RequestError(Copyable, Movable, Equatable, Writable):
    """A request broke a rule that holds for every class and provider. Build
    one with the static method of its variant."""

    var _tag: UInt8
    # The label refusal: meaningful for Label.
    var label: Optional[LabelError]
    # The requirement refusal: meaningful for Requirements.
    var requirements: Optional[RequirementsError]

    def __init__(
        out self,
        tag: UInt8,
        var label: Optional[LabelError],
        var requirements: Optional[RequirementsError],
    ):
        self._tag = tag
        self.label = label^
        self.requirements = requirements^

    @staticmethod
    def WallTimeNotPositive() -> Self:
        """The maximum wall time was zero."""
        return Self(UInt8(0), Optional[LabelError](), Optional[RequirementsError]())

    @staticmethod
    def Label(var value: LabelError) -> Self:
        """A label was refused."""
        return Self(
            UInt8(1), Optional[LabelError](value^), Optional[RequirementsError]()
        )

    @staticmethod
    def Requirements(var value: RequirementsError) -> Self:
        """The `disk-gib`, `exec`, `isa_level` or `accelerator.*` capabilities
        are not a requirement."""
        return Self(
            UInt8(2), Optional[LabelError](), Optional[RequirementsError](value^)
        )

    def is_wall_time_not_positive(self) -> Bool:
        """Whether this is `WallTimeNotPositive`."""
        return self._tag == 0

    def is_label(self) -> Bool:
        """Whether this is `Label`."""
        return self._tag == 1

    def is_requirements(self) -> Bool:
        """Whether this is `Requirements`."""
        return self._tag == 2

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == 0:
            writer.write("the maximum wall time must be positive")
        elif self._tag == 1:
            writer.write(self.label.value())
        else:
            writer.write(self.requirements.value())

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            return True
        elif self._tag == 1:
            return _opt_eq(self.label, other.label)
        return _opt_eq(self.requirements, other.requirements)

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Request(Copyable, Movable, Equatable):
    """What a caller asks for: one run of a class with resources,
    capabilities, a wall time cap and labels. Fields are plain data;
    `Request.validate` applies the rules."""

    # The resource class the run is admitted under.
    var class_: ClassId
    # The resources the run needs.
    var resources: Resources
    # Capabilities a host must report.
    var capabilities: Capabilities
    # The longest the run may take, in nanoseconds. Required, and positive.
    var max_wall_ns: UInt64
    # Labels the caller supplies. The reserved prefix is refused.
    var labels: TextMap
    # The validation run id the caller minted, if the run belongs to a
    # validation.
    var validation_run: Optional[String]
    # A probe: the one host the run may be placed on, past that host's cordon.
    # A provider that cannot place a probe refuses it by name; none places it
    # on another host. None for every other run.
    var probe_host: Optional[HostId]

    def validate(self) raises RequestError -> Labels:
        """Applies the rules every request must meet: a positive wall time,
        labels free of reserved keys, and `disk-gib`, `exec` and `isa_level`
        capabilities that are requirements (`Requirements.try_from_request`).
        Returns the labels to stamp on every billable resource: the caller's,
        plus the validation run label when a validation run id is set."""
        if self.max_wall_ns == 0:
            raise RequestError.WallTimeNotPositive()
        try:
            _ = Requirements.try_from_request(self)
        except e:
            raise RequestError.Requirements(e.copy())
        var labels = _caller_labels(self.labels)
        if not self.validation_run:
            return labels^
        try:
            return labels^.with_reserved(
                ReservedKey.ValidationRun, self.validation_run.value()
            )
        except e:
            raise RequestError.Label(e.copy())

    def __eq__(self, other: Self) -> Bool:
        return (
            self.class_ == other.class_
            and self.resources == other.resources
            and self.capabilities == other.capabilities
            and self.max_wall_ns == other.max_wall_ns
            and self.labels == other.labels
            and _opt_eq(self.validation_run, other.validation_run)
            and _opt_eq(self.probe_host, other.probe_host)
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _caller_labels(supplied: TextMap) raises RequestError -> Labels:
    """The caller's labels, checked (`Labels.from_caller`)."""
    try:
        return Labels.from_caller(supplied)
    except e:
        raise RequestError.Label(e.copy())


# =============================================================================
# Requirements
# =============================================================================


@fieldwise_init
struct Requirements(Copyable, Movable, Equatable):
    """What a job needs of the host it runs on."""

    # CPU, memory, GPUs and the GPU class.
    var resources: Resources
    # The least disk, in bytes. None: not asked for.
    var disk_bytes: Optional[UInt64]
    # The operating system (`linux`, `macos`). None: any.
    var os: Optional[String]
    # The CPU architecture, canonical (`x86_64`, `arm64`; a request's `aarch64`
    # is read as `arm64`, and a name no release knows is kept as sent). None:
    # any.
    var arch: Optional[String]
    # The least ISA level, met by a level of the same family at least as high.
    # None: not asked for.
    var isa_level: Optional[IsaLevel]
    # The least major version of the host's operating system (`26`: macOS 26
    # or newer). None: any.
    var os_version: Optional[UInt32]
    # The mode the host runs jobs in. None: either.
    var exec: Optional[ExecMode]
    # The accelerators the job needs: its booked GPU count and class (`model`
    # the class as spelt, `count` the count), narrowed by the request's
    # `accelerator.*` keys (`AcceleratorNeed.requested`). None: none asked for.
    var accelerator: Optional[AcceleratorNeed]
    # The network level the job asks for. A lease request asks for none.
    var network: JobNetwork
    # The host ports the job declares, sorted ascending, each once. A lease
    # request declares none.
    var host_ports: List[UInt16]
    # The job names layers, mounts or host ports, so its host must report
    # `layered-rootfs=true`. A lease request names none.
    var layered_rootfs: Bool
    # The job runs in a VM and names mounts, so its host must report
    # `vm-mounts=true`; such a job is not `layered_rootfs` for its mounts,
    # which its guest makes. A lease request names none.
    var vm_mounts: Bool
    # The names of the node-local mount providers the job's layers and mounts
    # name, sorted, each once: its host must report
    # `mount-provider.<name>=true` for each. A lease request names none.
    var mount_providers: List[String]

    @staticmethod
    def from_request(request: Request) -> Self:
        """The requirements of a lease request: its resources, and `os`,
        `arch` (through `normalise_arch`), `isa_level`, `os_version`,
        `disk-gib`, `exec` and the accelerator from the capabilities it
        requires. A capability the request does not name is None: any. A
        `disk-gib`, `exec`, `isa_level`, `os_version` or `accelerator.*` key
        that is not valid makes all five read as not asked here, the
        accelerator then as the booked GPU count and class;
        `Request.validate` refuses such a request, so none that was admitted
        has one (`try_from_request` says why)."""
        try:
            return Self.try_from_request(request)
        except:
            return Self(
                resources=request.resources.copy(),
                disk_bytes=Optional[UInt64](),
                os=request.capabilities.get(String(OS_KEY)),
                arch=_arch_of(request),
                isa_level=Optional[IsaLevel](),
                os_version=Optional[UInt32](),
                exec=Optional[ExecMode](),
                accelerator=AcceleratorNeed.booked(request.resources),
                network=JobNetwork.None_,
                host_ports=List[UInt16](),
                layered_rootfs=False,
                vm_mounts=False,
                mount_providers=List[String](),
            )

    @staticmethod
    def try_from_request(request: Request) raises RequirementsError -> Self:
        """`from_request`, refusing a `disk-gib`, `exec`, `isa_level`,
        `os_version` or `accelerator.*` key that is not valid. The keys are
        read in that order and the first bad one is raised:
        `RequirementsError.BadDisk` when `disk-gib` is not a whole number of
        GiB whose size in bytes fits 64 bits; `BadExec` when `exec` is not a
        mode name; `BadIsaLevel` when `isa_level` is not a level name;
        `BadOsVersion` when `os_version` is not a whole number;
        `BadAccelerator` when an `accelerator.*` key is not valid;
        `CountWithoutModel` when `accelerator.count` is above zero and neither
        `accelerator.model` nor a booked GPU class names a model;
        `CountNotBooked` when it is above the GPUs the request books.
        `disk-gib=0` is valid and asks for nothing."""
        var disk_bytes = _disk_bytes_of(request.capabilities)
        var exec = _exec_of(request.capabilities)
        var isa_level = _isa_level_of(request.capabilities)
        var os_version = _os_version_of(request.capabilities)
        var accelerator = _need_of(request)
        return Self(
            resources=request.resources.copy(),
            disk_bytes=disk_bytes^,
            os=request.capabilities.get(String(OS_KEY)),
            arch=_arch_of(request),
            isa_level=isa_level^,
            os_version=os_version^,
            exec=exec^,
            accelerator=accelerator^,
            network=JobNetwork.None_,
            host_ports=List[UInt16](),
            layered_rootfs=False,
            vm_mounts=False,
            mount_providers=List[String](),
        )

    def with_image_platform(
        self, os: Os, arch: Arch
    ) raises PlatformConflict -> Self:
        """These requirements with the platform the job's image is built for:
        `os` and `arch` become `os` and `arch` by name (`Os.name`,
        `Arch.name`), so a placement that reads them only offers the job to a
        host of that platform. A value the request already named is kept when
        it is the same and never overwritten when it is not.

        The comparison is exact and case-sensitive, as `Requirements.os` and
        `Requirements.arch` are compared with a host's: a request's `arch` is
        already in the one spelling (`aarch64` is held as `arm64`), and a
        request's `Linux` is not `linux`.

        Raises `PlatformConflict` naming `os` or `arch` when the request named
        another value than the image's (`os` first)."""
        var joined = self.copy()
        joined.os = Optional[String](_platform_part(OS_KEY, self.os, os.name()))
        joined.arch = Optional[String](
            _platform_part(ARCH_KEY, self.arch, String(arch.name()))
        )
        return joined^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.resources == other.resources
            and _opt_eq(self.disk_bytes, other.disk_bytes)
            and _opt_eq(self.os, other.os)
            and _opt_eq(self.arch, other.arch)
            and _opt_eq(self.isa_level, other.isa_level)
            and _opt_eq(self.os_version, other.os_version)
            and _opt_eq(self.exec, other.exec)
            and _opt_eq(self.accelerator, other.accelerator)
            and self.network == other.network
            and _list_eq(self.host_ports, other.host_ports)
            and self.layered_rootfs == other.layered_rootfs
            and self.vm_mounts == other.vm_mounts
            and _list_eq(self.mount_providers, other.mount_providers)
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _disk_bytes_of(caps: Capabilities) raises RequirementsError -> Optional[UInt64]:
    """The least disk `disk-gib` names, in bytes; None when it is absent."""
    var text = caps.get(String(DISK_GIB_KEY))
    if not text:
        return Optional[UInt64]()
    var gib = _parse_unsigned(text.value(), _U64_MAX)
    if not gib or gib.value() > _U64_MAX // _GIB:
        raise RequirementsError.BadDisk(text.value().copy())
    return Optional[UInt64](gib.value() * _GIB)


def _exec_of(caps: Capabilities) raises RequirementsError -> Optional[ExecMode]:
    """The mode `exec` names; None when it is absent."""
    var text = caps.get(String(EXEC_KEY))
    if not text:
        return Optional[ExecMode]()
    try:
        return Optional[ExecMode](ExecMode.parse(text.value()))
    except:
        raise RequirementsError.BadExec(text.value().copy())


def _isa_level_of(caps: Capabilities) raises RequirementsError -> Optional[IsaLevel]:
    """The level `isa_level` names; None when it is absent."""
    var text = caps.get(String(ISA_LEVEL_KEY))
    if not text:
        return Optional[IsaLevel]()
    try:
        return Optional[IsaLevel](IsaLevel.parse(text.value()))
    except:
        raise RequirementsError.BadIsaLevel(text.value().copy())


def _os_version_of(caps: Capabilities) raises RequirementsError -> Optional[UInt32]:
    """The major version `os_version` names; None when it is absent."""
    var text = caps.get(String(OS_VERSION_KEY))
    if not text:
        return Optional[UInt32]()
    var version = _parse_unsigned(text.value(), _U32_MAX)
    if not version:
        raise RequirementsError.BadOsVersion(text.value().copy())
    return Optional[UInt32](UInt32(version.value()))


def _platform_part(
    key: StaticString, asked: Optional[String], image: String
) raises PlatformConflict -> String:
    """The value of one platform requirement once the image's `image` is added
    to what the request `asked`: the image's, unless the request named
    another."""
    if asked and asked.value() != image:
        raise PlatformConflict(String(key))
    return image.copy()


def _need_of(request: Request) raises RequirementsError -> Optional[AcceleratorNeed]:
    """The accelerator need of `request`: its `accelerator.*` keys over its
    booked GPU count and class (`AcceleratorNeed.requested`), refused when it
    asks for devices without a model or for more devices than it books."""
    var found = Optional[AcceleratorNeed]()
    try:
        found = AcceleratorNeed.requested(request.capabilities, request.resources)
    except e:
        raise RequirementsError.BadAccelerator(e.copy())
    if not found:
        return Optional[AcceleratorNeed]()
    var need = found.take()
    if need.count > 0 and need.model is None:
        raise RequirementsError.CountWithoutModel()
    var gpus = request.resources.gpus()
    if UInt64(need.count) <= gpus:
        return Optional[AcceleratorNeed](need^)
    raise RequirementsError.CountNotBooked(need.count, gpus)


def _arch_of(request: Request) -> Optional[String]:
    """The `arch` a request requires, in the one spelling."""
    var arch = request.capabilities.get(String(ARCH_KEY))
    if not arch:
        return Optional[String]()
    return Optional[String](String(normalise_arch(arch.value())))
