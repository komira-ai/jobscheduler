# =============================================================================
# shape.mojo: the capacity vector of a host on the wire (`WireShape`), the
# accelerator it states (`WireAccelerator`), one GPU device a host reports
# (`GpuDevice`), and the two checks of a hello that read them together.
#
# The port of the shape part of crates/js-agent-wire/src/hello.rs.
#
# Differences from the Rust code:
#
#   - Rust's `Hello::check_accelerator` and `Hello::check_gpu_devices` read
#     the hello's shape and devices; here they are the module functions
#     `check_accelerator(at, shape, devices)` and
#     `check_gpu_devices(at, shape, devices)`, so that `hello.mojo` calls them.
#     As in Rust, `check_gpu_devices` takes the `At` already at the field
#     `gpu_devices` (the caller passes `at.at("gpu_devices")`) and
#     `check_accelerator` the `At` of the hello itself.
#   - `Hello::accelerator` is `WireShape.derived_accelerator(devices)`, which
#     the hello calls with its own devices.
#   - `WireShape`, `WireAccelerator` and `GpuDevice` are `Equatable` (Rust
#     derives `PartialEq`), as Rust's tests compare them.
#   - `WireAccelerator.agrees_with` is public here (Rust's is private to the
#     module), so a test can reach it; `check` of each type is public for the
#     same reason a `pub(crate)` one is: `hello.mojo` calls `WireShape.check`
#     and `GpuDevice.check`.
# =============================================================================

from js_types import Accelerator, Model, Resources, TypeError, accelerator_of
from js_types.accel_vocab import same_optional
from json import JsonValue

from .check import At, distinct_u64, in_range, ident, opt_ident, text
from .codec import (
    DecodeError,
    begin_object,
    def_u64,
    end_object,
    expect_object,
    member,
    opt_string,
    opt_u64,
    opt_value,
    put_opt_string,
    put_opt_u64,
    put_string,
    put_u64,
    req_string,
    req_u32,
    req_u64,
)
from .error import Rule, ValidationError
from .limits import (
    MAX_CPU_MILLIS,
    MAX_DISK_BYTES,
    MAX_GPUS,
    MAX_GPU_TEXT_LEN,
    MAX_LEASE_CAP,
    MAX_MEMORY_BYTES,
)


struct WireAccelerator(Copyable, Equatable, Movable):
    """The accelerator of a host on the wire: the canonical family, the
    spelling the host read it as and the least memory any device reported.
    The server derives the same vendor, family, spelling and count from the
    shape, and the least memory from the listed devices, and refuses a hello
    that says otherwise."""

    # Who makes it, such as `nvidia`.
    var vendor: String
    # The canonical family, such as `nvidia-a100`.
    var model: String
    # The full spelling the host read (`nvidia-a100-sxm4-80gb`), when it is not
    # the family name itself.
    var variant_spelling: Optional[String]
    # How many devices; equals `shape.gpus`.
    var count: UInt32
    # The least memory of any device, in bytes, when the host measured it.
    var memory_per_device_bytes: Optional[UInt64]

    def __init__(
        out self,
        var vendor: String,
        var model: String,
        var variant_spelling: Optional[String],
        count: UInt32,
        memory_per_device_bytes: Optional[UInt64],
    ):
        self.vendor = vendor^
        self.model = model^
        self.variant_spelling = variant_spelling^
        self.count = count
        self.memory_per_device_bytes = memory_per_device_bytes

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `vendor`, `model` and `count` (required) and
        `variant_spelling` and `memory_per_device_bytes` (optional)."""
        expect_object(v, "WireAccelerator")
        return Self(
            req_string(v, "vendor"),
            req_string(v, "model"),
            opt_string(v, "variant_spelling"),
            req_u32(v, "count"),
            opt_u64(v, "memory_per_device_bytes"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out a spelling
        and a memory that are none."""
        var sep = begin_object(buf)
        put_string(buf, sep, "vendor", self.vendor)
        put_string(buf, sep, "model", self.model)
        put_opt_string(buf, sep, "variant_spelling", self.variant_spelling)
        put_u64(buf, sep, "count", UInt64(self.count))
        put_opt_u64(buf, sep, "memory_per_device_bytes", self.memory_per_device_bytes)
        end_object(buf)

    def check(self, at: At) raises ValidationError:
        """Checks each string as an id, the count against `MAX_GPUS` and the
        memory against `MAX_MEMORY_BYTES`, each under its own
        `shape.accelerator.*` field."""
        ident(at.at("shape.accelerator.vendor"), self.vendor)
        ident(at.at("shape.accelerator.model"), self.model)
        if self.variant_spelling:
            ident(at.at("shape.accelerator.variant_spelling"), self.variant_spelling.value())
        in_range(at.at("shape.accelerator.count"), UInt64(self.count), 0, MAX_GPUS)
        if self.memory_per_device_bytes:
            in_range(
                at.at("shape.accelerator.memory_per_device_bytes"),
                self.memory_per_device_bytes.value(),
                0,
                MAX_MEMORY_BYTES,
            )

    def agrees_with(self, derived: Accelerator, class_: Model, least: Optional[UInt64]) -> Bool:
        """Whether this agrees with `derived`, what the server derives from the
        hello's own `gpu_class` (`class_`) and `gpus`. The count must equal
        `gpus`; a variant spelling must be the class, and without one the
        model must be the class itself (the agent read the class as a family,
        or as a name its table does not know). With a variant spelling the
        model must be this server's family for the class when this server's
        alias table knows it, and the vendor must be the table's whenever it
        does. The stated memory must be the `least` memory of the listed
        devices, and absent when none is listed. A class this server's table
        does not know is not held to it: an agent of a newer release may know
        it, so a hello is never refused for the table either side was built
        with."""
        var known = class_.canonical().known
        var model_agrees: Bool
        if self.variant_spelling:
            model_agrees = self.variant_spelling.value() == class_.as_str() and (
                not known or self.model == derived.model.as_str()
            )
        else:
            model_agrees = self.model == class_.as_str()
        return (
            model_agrees
            and (not known or self.vendor == derived.vendor.as_str())
            and self.count == derived.count
            and same_optional(self.memory_per_device_bytes, least)
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.vendor == other.vendor
            and self.model == other.model
            and same_optional(self.variant_spelling, other.variant_spelling)
            and self.count == other.count
            and same_optional(self.memory_per_device_bytes, other.memory_per_device_bytes)
        )


struct GpuDevice(Copyable, Equatable, Movable):
    """One GPU device a host reports."""

    # The device index a job is told to use.
    var index: UInt32
    # The device's UUID.
    var uuid: String
    # The device's model name.
    var model: String
    # The device's memory in bytes.
    var memory_bytes: UInt64

    def __init__(out self, index: UInt32, var uuid: String, var model: String, memory_bytes: UInt64):
        self.index = index
        self.uuid = uuid^
        self.model = model^
        self.memory_bytes = memory_bytes

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `index`, `uuid`, `model` and `memory_bytes`, all required."""
        expect_object(v, "GpuDevice")
        return Self(
            req_u32(v, "index"),
            req_string(v, "uuid"),
            req_string(v, "model"),
            req_u64(v, "memory_bytes"),
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the four members in declaration order."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "index", UInt64(self.index))
        put_string(buf, sep, "uuid", self.uuid)
        put_string(buf, sep, "model", self.model)
        put_u64(buf, sep, "memory_bytes", self.memory_bytes)
        end_object(buf)

    def check(self, at: At) raises ValidationError:
        """Checks the index (below `MAX_GPUS`), the uuid and the model (text of
        at most `MAX_GPU_TEXT_LEN` bytes) and the memory (at most
        `MAX_MEMORY_BYTES`), each under its own `gpu_devices.*` field."""
        in_range(at.at("gpu_devices.index"), UInt64(self.index), 0, MAX_GPUS - 1)
        text(at.at("gpu_devices.uuid"), self.uuid, MAX_GPU_TEXT_LEN)
        text(at.at("gpu_devices.model"), self.model, MAX_GPU_TEXT_LEN)
        in_range(at.at("gpu_devices.memory_bytes"), self.memory_bytes, 0, MAX_MEMORY_BYTES)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.index == other.index
            and self.uuid == other.uuid
            and self.model == other.model
            and self.memory_bytes == other.memory_bytes
        )


def _least_memory(devices: List[GpuDevice]) -> Optional[UInt64]:
    """The least memory of any of `devices`; none when none is listed."""
    var least = Optional[UInt64]()
    for device in devices:
        if not least or device.memory_bytes < least.value():
            least = Optional[UInt64](device.memory_bytes)
    return least


struct WireShape(Copyable, Equatable, Movable):
    """The capacity vector of a host on the wire: what `js_types.Resources`
    holds, as plain fields, and the lease-count cap."""

    # Thousandths of a CPU core; at most `MAX_CPU_MILLIS`.
    var cpu_millis: UInt64
    # Bytes of memory; at most `MAX_MEMORY_BYTES`.
    var memory_bytes: UInt64
    # Whole GPU devices; at most `MAX_GPUS`.
    var gpus: UInt64
    # Bytes of scratch disk; at most `MAX_DISK_BYTES`. Absent reads as zero, so
    # a hello from a host that predates the field is a host with no disk to
    # book, and a shape with no disk is written without the field.
    var disk_bytes: UInt64
    # The class of the GPUs; required exactly when `gpus` is above zero.
    var gpu_class: Optional[String]
    # The most leases the host takes at once, when the host caps them; from 1 to
    # `MAX_LEASE_CAP`. Absent means the host states no cap.
    var max_leases: Optional[UInt64]
    # The accelerator the host reports, resolved by the agent: present exactly
    # when the host states a `gpu_class`. A hello from a host that predates the
    # field has none, and the hello derives the same facts from `gpu_class`,
    # `gpus` and the devices.
    var accelerator: Optional[WireAccelerator]

    def __init__(
        out self,
        cpu_millis: UInt64,
        memory_bytes: UInt64,
        gpus: UInt64,
        disk_bytes: UInt64,
        var gpu_class: Optional[String],
        max_leases: Optional[UInt64],
        var accelerator: Optional[WireAccelerator],
    ):
        self.cpu_millis = cpu_millis
        self.memory_bytes = memory_bytes
        self.gpus = gpus
        self.disk_bytes = disk_bytes
        self.gpu_class = gpu_class^
        self.max_leases = max_leases
        self.accelerator = accelerator^

    @staticmethod
    def from_json(v: JsonValue) raises DecodeError -> Self:
        """Reads `cpu_millis`, `memory_bytes` and `gpus` (required),
        `disk_bytes` (zero when absent) and `gpu_class`, `max_leases` and
        `accelerator` (none when absent or `null`)."""
        expect_object(v, "WireShape")
        var accelerator = Optional[WireAccelerator]()
        var stated = opt_value(v, "accelerator")
        if stated:
            accelerator = Optional[WireAccelerator](WireAccelerator.from_json(stated.value()))
        return Self(
            req_u64(v, "cpu_millis"),
            req_u64(v, "memory_bytes"),
            req_u64(v, "gpus"),
            def_u64(v, "disk_bytes"),
            opt_string(v, "gpu_class"),
            opt_u64(v, "max_leases"),
            accelerator^,
        )

    def write_json(self, mut buf: List[UInt8]):
        """Writes the members in declaration order, leaving out a zero
        `disk_bytes` and a `gpu_class`, `max_leases` and `accelerator` that
        are none."""
        var sep = begin_object(buf)
        put_u64(buf, sep, "cpu_millis", self.cpu_millis)
        put_u64(buf, sep, "memory_bytes", self.memory_bytes)
        put_u64(buf, sep, "gpus", self.gpus)
        if self.disk_bytes != 0:
            put_u64(buf, sep, "disk_bytes", self.disk_bytes)
        put_opt_string(buf, sep, "gpu_class", self.gpu_class)
        put_opt_u64(buf, sep, "max_leases", self.max_leases)
        if self.accelerator:
            member(buf, sep, "accelerator")
            self.accelerator.value().write_json(buf)
        end_object(buf)

    @staticmethod
    def from_resources(resources: Resources) -> Self:
        """The wire form of a resource vector, with no lease-count cap."""
        return Self(
            resources.cpu_millis(),
            resources.memory_bytes(),
            resources.gpus(),
            resources.disk_bytes(),
            resources.gpu_class(),
            None,
            None,
        )

    def derived_accelerator(self, devices: List[GpuDevice]) -> Optional[Accelerator]:
        """The accelerator the shape and its devices state: the `gpu_class`
        read as a model, `gpus` devices of it, and the least memory of
        `devices` as the measured memory (the variant's nominal memory when
        the alias table knows the class). None when there is no class, or the
        class is not a model name."""
        if not self.gpu_class:
            return None
        var model: Model
        try:
            model = Model.parse(self.gpu_class.value())
        except:
            return None
        var count = UInt32.MAX
        if self.gpus <= UInt64(UInt32.MAX):
            count = UInt32(self.gpus)
        return Optional[Accelerator](accelerator_of(model, count, _least_memory(devices)))

    def to_resources(self) raises TypeError -> Resources:
        """The resource vector, refusing a GPU class that does not match the
        GPU count."""
        var resources = Resources.new(self.cpu_millis, self.memory_bytes, self.gpus, self.gpu_class.copy())
        return resources^.with_disk_bytes(self.disk_bytes)

    def wire_accelerator(self, devices: List[GpuDevice]) -> Optional[WireAccelerator]:
        """The `WireAccelerator` an agent sends for this shape and its devices:
        the facts of `derived_accelerator` in wire form, with the least memory
        any of `devices` reported as the measured memory (none when none is
        listed). None when there is no accelerator to derive."""
        var derived = self.derived_accelerator(devices)
        if not derived:
            return None
        var found = derived.value().copy()
        var spelling = Optional[String]()
        if found.variant:
            spelling = Optional[String](found.variant.value().as_str())
        return Optional[WireAccelerator](
            WireAccelerator(
                found.vendor.as_str(),
                found.model.as_str(),
                spelling^,
                found.count,
                _least_memory(devices),
            )
        )

    def check(self, at: At) raises ValidationError:
        """Checks the numbers against their caps, the class as an id, that
        `gpus` is above zero exactly when a class is named, the lease cap
        (1 to `MAX_LEASE_CAP`) and the stated accelerator, each under its own
        `shape.*` field."""
        in_range(at.at("shape.cpu_millis"), self.cpu_millis, 0, MAX_CPU_MILLIS)
        in_range(at.at("shape.memory_bytes"), self.memory_bytes, 0, MAX_MEMORY_BYTES)
        in_range(at.at("shape.disk_bytes"), self.disk_bytes, 0, MAX_DISK_BYTES)
        in_range(at.at("shape.gpus"), self.gpus, 0, MAX_GPUS)
        var class_at = at.at("shape.gpu_class")
        opt_ident(class_at, self.gpu_class)
        if (self.gpus > 0) != Bool(self.gpu_class):
            raise class_at.fail(Rule.Inconsistent)
        if self.max_leases:
            in_range(at.at("shape.max_leases"), self.max_leases.value(), 1, MAX_LEASE_CAP)
        if self.accelerator:
            self.accelerator.value().check(at)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.gpus == other.gpus
            and self.disk_bytes == other.disk_bytes
            and same_optional(self.gpu_class, other.gpu_class)
            and self.max_leases == other.max_leases
            and same_optional(self.accelerator, other.accelerator)
        )


def check_accelerator(at: At, shape: WireShape, devices: List[GpuDevice]) raises ValidationError:
    """The hello's stated accelerator against the one its own class, `gpus` and
    devices derive: nothing stated passes; a stated one that disagrees (or has
    no class to derive from) is refused `Inconsistent` under
    `shape.accelerator`. `at` is the `At` of the hello."""
    if not shape.accelerator:
        return
    var stated = shape.accelerator.value().copy()
    var derived = shape.derived_accelerator(devices)
    if derived:
        var class_ = Model(_unchecked=shape.gpu_class.value())
        if stated.agrees_with(derived.value(), class_, _least_memory(devices)):
            return
    raise at.at("shape.accelerator").fail(Rule.Inconsistent)


def check_gpu_devices(at: At, shape: WireShape, devices: List[GpuDevice]) raises ValidationError:
    """The listed GPU devices: at most `MAX_GPUS` of them; when any is listed,
    as many as `shape.gpus`; no index twice; each device within its bounds.
    `at` is already at the field `gpu_devices`."""
    if len(devices) > Int(MAX_GPUS):
        raise at.fail(Rule.TooMany)
    var listed = len(devices) > 0
    var unequal = UInt64(len(devices)) != shape.gpus
    if listed and unequal:
        raise at.fail(Rule.Inconsistent)
    var indices = List[UInt64]()
    for device in devices:
        indices.append(UInt64(device.index))
    distinct_u64(at, indices)
    for device in devices:
        device.check(at)
