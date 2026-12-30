# =============================================================================
# model.mojo: the answers of the calls, as typed records. A client of the port
# parses the cloud's answer into these once; nothing else in the package sees
# the cloud's JSON or XML.
#
# The port of `model.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from .error import SettingsError

# The longest region code, in bytes.
comptime MAX_REGION: Int = 32


struct Region(Copyable, Movable, Equatable, Comparable, Writable):
    """A region code: lower-case letters, digits and `-`, 1 to 32 characters.
    It becomes part of a host name of a request, so nothing else is
    accepted."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(code: String) raises SettingsError -> Self:
        """The region `code`. Raises `SettingsError.Region()` when it is not a
        region code."""
        var n = code.byte_length()
        if n < 1 or n > MAX_REGION:
            raise SettingsError.Region()
        for b in code.as_bytes():
            var ok = (b >= 0x61 and b <= 0x7A) or (b >= 0x30 and b <= 0x39) or b == 0x2D
            if not ok:
                raise SettingsError.Region()
        return Self(_checked=code)

    def as_str(self) -> String:
        """The region code as text."""
        return self._text

    def __eq__(self, other: Self) -> Bool:
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        return self._text != other._text

    def __lt__(self, other: Self) -> Bool:
        return self._text < other._text

    def __le__(self, other: Self) -> Bool:
        return self._text <= other._text

    def __gt__(self, other: Self) -> Bool:
        return self._text > other._text

    def __ge__(self, other: Self) -> Bool:
        return self._text >= other._text

    def write_to(self, mut writer: Some[Writer]):
        """Writes the region code."""
        writer.write(self._text)


@fieldwise_init
struct InstanceType(Copyable, Movable, Equatable, Comparable, Writable):
    """The name of an instance type (`p5.48xlarge`)."""

    var name: String

    def as_str(self) -> String:
        """The name as text."""
        return self.name

    def family(self) -> String:
        """The family: the name before its first `.` (`p5` of `p5.48xlarge`),
        or the whole name when it has none."""
        var bytes = self.name.as_bytes()
        for i in range(len(bytes)):
            if bytes[i] == 0x2E:
                return String(unsafe_from_utf8=bytes[0:i])
        return self.name

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return self.name != other.name

    def __lt__(self, other: Self) -> Bool:
        return self.name < other.name

    def __le__(self, other: Self) -> Bool:
        return self.name <= other.name

    def __gt__(self, other: Self) -> Bool:
        return self.name > other.name

    def __ge__(self, other: Self) -> Bool:
        return self.name >= other.name

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self.name)


@fieldwise_init
struct Zone(Copyable, Movable, Equatable, Comparable, Writable):
    """The name of an availability zone, as the cloud spells it."""

    var name: String

    def as_str(self) -> String:
        """The name as text."""
        return self.name

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return self.name != other.name

    def __lt__(self, other: Self) -> Bool:
        return self.name < other.name

    def __le__(self, other: Self) -> Bool:
        return self.name <= other.name

    def __gt__(self, other: Self) -> Bool:
        return self.name > other.name

    def __ge__(self, other: Self) -> Bool:
        return self.name >= other.name

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self.name)


@fieldwise_init
struct ArchName(Copyable, Movable, Equatable, Comparable, Writable):
    """An architecture as the cloud spells it (`x86_64`, `arm64`)."""

    var name: String

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return self.name != other.name

    def __lt__(self, other: Self) -> Bool:
        return self.name < other.name

    def __le__(self, other: Self) -> Bool:
        return self.name <= other.name

    def __gt__(self, other: Self) -> Bool:
        return self.name > other.name

    def __ge__(self, other: Self) -> Bool:
        return self.name >= other.name

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name."""
        writer.write(self.name)


@fieldwise_init
struct GpuInfo(Copyable, Movable, Equatable, Writable):
    """The GPUs of an instance type, as `GpuInfo` of `DescribeInstanceTypes`
    states one kind of them."""

    # `Name`.
    var name: String
    # `Manufacturer`.
    var manufacturer: String
    # `Count`.
    var count: UInt32
    # `MemoryInfo/SizeInMiB`, per GPU.
    var memory_mib: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name
            and self.manufacturer == other.manufacturer
            and self.count == other.count
            and self.memory_mib == other.memory_mib
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the record."""
        writer.write(
            "GpuInfo { name: ", self.name, ", manufacturer: ", self.manufacturer, ", count: ", self.count,
            ", memory_mib: ", self.memory_mib, " }",
        )


@fieldwise_init
struct InstanceTypeInfo(Copyable, Movable, Equatable):
    """One instance type of `DescribeInstanceTypes`."""

    # `InstanceType`.
    var name: InstanceType
    # `VCpuInfo/DefaultVCpus`.
    var vcpus: UInt32
    # `MemoryInfo/SizeInMiB`.
    var memory_mib: UInt64
    # `ProcessorInfo/SupportedArchitectures`.
    var architectures: List[ArchName]
    # `GpuInfo/Gpus`.
    var gpus: List[GpuInfo]
    # `InstanceStorageInfo/TotalSizeInGB`, when the type has instance storage.
    var instance_storage_gb: Optional[UInt64]
    # `BareMetal`.
    var bare_metal: Bool

    def __eq__(self, other: Self) -> Bool:
        if (
            self.name != other.name
            or self.vcpus != other.vcpus
            or self.memory_mib != other.memory_mib
            or self.bare_metal != other.bare_metal
            or len(self.architectures) != len(other.architectures)
            or len(self.gpus) != len(other.gpus)
        ):
            return False
        for i in range(len(self.architectures)):
            if self.architectures[i] != other.architectures[i]:
                return False
        for i in range(len(self.gpus)):
            if self.gpus[i] != other.gpus[i]:
                return False
        if self.instance_storage_gb and other.instance_storage_gb:
            return self.instance_storage_gb.value() == other.instance_storage_gb.value()
        return (not self.instance_storage_gb) and (not other.instance_storage_gb)

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct ZoneOffering(Copyable, Movable, Equatable, Comparable):
    """An instance type that a zone offers, as `DescribeInstanceTypeOfferings`
    states it."""

    # The type.
    var instance_type: InstanceType
    # The zone.
    var zone: Zone

    def __eq__(self, other: Self) -> Bool:
        return self.instance_type == other.instance_type and self.zone == other.zone

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.instance_type != other.instance_type:
            return self.instance_type < other.instance_type
        return self.zone < other.zone

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


@fieldwise_init
struct TypePrice(Copyable, Movable, Equatable):
    """The on-demand price of an instance type, in US dollars per hour as the
    decimal text of the Pricing API."""

    # The type.
    var instance_type: InstanceType
    # The price, as decimal text.
    var usd_per_hour: String

    def __eq__(self, other: Self) -> Bool:
        return self.instance_type == other.instance_type and self.usd_per_hour == other.usd_per_hour

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct ZonePrice(Copyable, Movable, Equatable):
    """The current spot price of an instance type in a zone, in US dollars per
    hour as the decimal text of `DescribeSpotPriceHistory`."""

    # The type.
    var instance_type: InstanceType
    # The zone.
    var zone: Zone
    # The price, as decimal text.
    var usd_per_hour: String

    def __eq__(self, other: Self) -> Bool:
        return (
            self.instance_type == other.instance_type
            and self.zone == other.zone
            and self.usd_per_hour == other.usd_per_hour
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct VcpuQuota(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The running-vCPU quota of a family group, as Service Quotas states it
    (information only)."""

    # The limit, in vCPUs.
    var limit: UInt32
    # The vCPUs in use, when the answer states them.
    var in_use: Optional[UInt32]

    def __eq__(self, other: Self) -> Bool:
        if self.limit != other.limit:
            return False
        if self.in_use and other.in_use:
            return self.in_use.value() == other.in_use.value()
        return (not self.in_use) and (not other.in_use)

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct BlockOffering(Copyable, Movable, Equatable):
    """One Capacity Block offering of `DescribeCapacityBlockOfferings`."""

    # `CapacityBlockOfferingId`.
    var id: String
    # `InstanceType`.
    var instance_type: InstanceType
    # `AvailabilityZone`.
    var zone: Zone
    # `InstanceCount`.
    var instance_count: UInt32
    # `StartDate`, in seconds since the Unix epoch (UTC).
    var start_unix_seconds: UInt64
    # `CapacityBlockDurationMinutes`.
    var duration_minutes: UInt64
    # `UpfrontFee`, as decimal text.
    var upfront_fee: String
    # `CurrencyCode`.
    var currency: String

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and self.instance_type == other.instance_type
            and self.zone == other.zone
            and self.instance_count == other.instance_count
            and self.start_unix_seconds == other.start_unix_seconds
            and self.duration_minutes == other.duration_minutes
            and self.upfront_fee == other.upfront_fee
            and self.currency == other.currency
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other
