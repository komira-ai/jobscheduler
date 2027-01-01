# =============================================================================
# model.mojo: the answers of the calls, as typed records. A client of the port
# parses the cloud's JSON into these once; nothing else in the package sees
# the cloud's JSON.
#
# The port of `model.rs` of the Rust crate js-provider-gce. Each type is
# `Equatable`, and `Comparable` where Rust derives `Ord`: the price table of
# the package is searched by that order.
# =============================================================================

from .error import SettingsError

# The longest zone name kept.
comptime MAX_ZONE: Int = 63

# The shortest and longest project id (Resource Manager: 6 to 30 characters).
comptime _PROJECT_MIN: Int = 6
comptime _PROJECT_MAX: Int = 30


def _lower(b: UInt8) -> Bool:
    """Whether `b` is a lower-case ASCII letter."""
    return b >= 0x61 and b <= 0x7A


def _digit(b: UInt8) -> Bool:
    """Whether `b` is an ASCII digit."""
    return b >= 0x30 and b <= 0x39


def _dashed_words(text: String) -> Bool:
    """Whether `text` is lower-case letters and digits joined by single `-`,
    with no `-` at either end."""
    var bytes = text.as_bytes()
    if len(bytes) == 0:
        return False
    var word = 0
    for b in bytes:
        if b == 0x2D:
            if word == 0:
                return False
            word = 0
        elif _lower(b) or _digit(b):
            word += 1
        else:
            return False
    return word > 0

struct Project(Copyable, Movable, Equatable, Comparable, Writable):
    """A Google Cloud project id, such as the configuration's `project` key names: 6 to 30 lower-case letters, digits and `-`, starting with a letter and not ending with `-`. Written as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(id: String) raises SettingsError -> Self:
        """The project `id`. Raises `SettingsError.Project` when `id` is not a
        project id."""
        var bytes = id.as_bytes()
        var n = len(bytes)
        if n < _PROJECT_MIN or n > _PROJECT_MAX:
            raise SettingsError.Project()
        if not _lower(bytes[0]) or bytes[n - 1] == 0x2D:
            raise SettingsError.Project()
        for b in bytes:
            if not (_lower(b) or _digit(b) or b == 0x2D):
                raise SettingsError.Project()
        return Self(_checked=id)

    def as_str(self) -> String:
        """The id as text."""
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
        """Writes the name's text."""
        writer.write(self._text)

struct Region(Copyable, Movable, Equatable, Comparable, Writable):
    """A region's name (`us-central1`): the name of a `Zone` without its last word. Written as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    def as_str(self) -> String:
        """The name as text."""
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
        """Writes the name's text."""
        writer.write(self._text)

struct Zone(Copyable, Movable, Equatable, Comparable, Writable):
    """A zone's name (`us-central1-a`): lower-case words of letters and digits joined by single `-`, at least two of them and at most 63 characters; its region is the name without the last word. Written as its text."""

    var _text: String

    def __init__(out self, *, _checked: String):
        self._text = _checked

    @staticmethod
    def new(name: String) raises SettingsError -> Self:
        """The zone `name`. Raises `SettingsError.Zone` when `name` is not a
        zone name."""
        var bytes = name.as_bytes()
        var has_dash = False
        for b in bytes:
            if b == 0x2D:
                has_dash = True
        if len(bytes) > MAX_ZONE or not has_dash or not _dashed_words(name):
            raise SettingsError.Zone(name)
        return Self(_checked=name)

    def region(self) -> Region:
        """The zone's region: its name without the last `-` and the word after
        it."""
        var bytes = self._text.as_bytes()
        var end = len(bytes)
        for i in range(len(bytes)):
            if bytes[i] == 0x2D:
                end = i
        return Region(_checked=String(unsafe_from_utf8=bytes[0:end]))

    def as_str(self) -> String:
        """The name as text."""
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
        """Writes the name's text."""
        writer.write(self._text)

struct MachineTypeName(Copyable, Movable, Equatable, Comparable, Writable):
    """A machine type's name as the cloud spells it (`a3-highgpu-8g`). Written as its text."""

    var _text: String

    def __init__(out self, var text: String):
        """The name `text`, as it is given."""
        self._text = text^

    def as_str(self) -> String:
        """The name as text."""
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
        """Writes the name's text."""
        writer.write(self._text)

struct AcceleratorTypeName(Copyable, Movable, Equatable, Comparable, Writable):
    """An accelerator type's name as the cloud spells it (`nvidia-tesla-t4`). Written as its text."""

    var _text: String

    def __init__(out self, var text: String):
        """The name `text`, as it is given."""
        self._text = text^

    def as_str(self) -> String:
        """The name as text."""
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
        """Writes the name's text."""
        writer.write(self._text)

struct ArchName(Copyable, Movable, Equatable, Comparable, Writable):
    """A machine type's `architecture` as the cloud spells it (`X86_64`, `ARM64`, or a value this release does not know, such as `ARCHITECTURE_UNSPECIFIED`). Written as its text."""

    var _text: String

    def __init__(out self, var text: String):
        """The name `text`, as it is given."""
        self._text = text^

    def as_str(self) -> String:
        """The name as text."""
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
        """Writes the name's text."""
        writer.write(self._text)

struct SeriesName(Copyable, Movable, Equatable, Comparable, Writable):
    """A machine series as the Cloud Billing catalog names it in a SKU of its cores or memory, in lower case (`n1` for "N1 Predefined Instance Core", `a2` for "A2 Instance Core"). Written as its text."""

    var _text: String

    def __init__(out self, var text: String):
        """The name `text`, as it is given."""
        self._text = text^

    def as_str(self) -> String:
        """The name as text."""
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
        """Writes the name's text."""
        writer.write(self._text)


def _arch_eq(a: Optional[ArchName], b: Optional[ArchName]) -> Bool:
    """Whether two optional architectures are both absent or both present and
    equal."""
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return (not a) and (not b)


def _u64_eq(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    """Whether two optional numbers are both absent or both present and
    equal."""
    if Bool(a) and Bool(b):
        return a.value() == b.value()
    return (not a) and (not b)


@fieldwise_init
struct AttachedAccelerator(Copyable, Movable, Equatable):
    """One entry of a machine type's `accelerators`: accelerators built into
    the type."""

    # `guestAcceleratorType`: the accelerator type's name, not a URL.
    var type_name: AcceleratorTypeName
    # `guestAcceleratorCount`: how many of them the guest sees.
    var count: UInt32

    def __eq__(self, other: Self) -> Bool:
        return self.type_name == other.type_name and self.count == other.count

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct MachineTypeInfo(Copyable, Movable, Equatable):
    """One machine type in one zone, from `machineTypes.aggregatedList` (a
    type is listed once per zone that offers it)."""

    # `name`.
    var name: MachineTypeName
    # `zone`: the zone's name, not a URL.
    var zone: Zone
    # `guestCpus`.
    var vcpus: UInt32
    # `memoryMb`, which is in MiB (an `n1-standard-1` states 3840).
    var memory_mib: UInt64
    # `accelerators`; empty for a type with none built in.
    var accelerators: List[AttachedAccelerator]
    # `architecture`, when the answer gives one.
    var arch: Optional[ArchName]

    def __eq__(self, other: Self) -> Bool:
        if (
            self.name != other.name
            or self.zone != other.zone
            or self.vcpus != other.vcpus
            or self.memory_mib != other.memory_mib
            or len(self.accelerators) != len(other.accelerators)
            or not _arch_eq(self.arch, other.arch)
        ):
            return False
        for i in range(len(self.accelerators)):
            if self.accelerators[i] != other.accelerators[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct AcceleratorTypeInfo(Copyable, Movable, Equatable):
    """One accelerator type in one zone, from
    `acceleratorTypes.aggregatedList`: the zone offers it, to attach to a
    machine type that takes attached accelerators."""

    # `name`.
    var name: AcceleratorTypeName
    # `zone`: the zone's name, not a URL.
    var zone: Zone
    # `maximumCardsPerInstance`.
    var max_per_instance: UInt32

    def __eq__(self, other: Self) -> Bool:
        return (
            self.name == other.name and self.zone == other.zone and self.max_per_instance == other.max_per_instance
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct Money(Copyable, Movable, Equatable):
    """An amount of money as the Cloud Billing API's `Money` gives it."""

    # `currencyCode` (`USD`).
    var currency: String
    # `units`: the whole units, as the text the answer writes them (`"2"`).
    var units: String
    # `nanos`: billionths of a unit.
    var nanos: Int32

    def __eq__(self, other: Self) -> Bool:
        return self.currency == other.currency and self.units == other.units and self.nanos == other.nanos

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct UsageType(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable):
    """How a SKU is consumed, from its `category.usageType`: the two the
    catalog reads (a client leaves out a SKU of any other, such as a
    commitment)."""

    var _v: UInt8

    # `OnDemand`: the price of the standard provisioning model.
    comptime OnDemand = UsageType(_v=0)
    # `Preemptible`: the price of Spot VMs.
    comptime Preemptible = UsageType(_v=1)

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


struct PricedItem(Copyable, Movable, Equatable, Comparable):
    """What a SKU prices, as a client reads it from the SKU's description and
    category: the cores or the memory of a series, or an accelerator type.
    `kind` is one of the constants below and `name` the series or the
    accelerator type's name. Ordered cores, then memory, then accelerators, and
    by name within one kind."""

    # One vCPU of a series for an hour.
    comptime CORES: Int = 0
    # One GiB of memory of a series for an hour.
    comptime MEMORY: Int = 1
    # One accelerator of a type for an hour.
    comptime ACCELERATOR: Int = 2

    # Which of the three.
    var kind: Int
    # The series' or the accelerator type's name.
    var name: String

    def __init__(out self, kind: Int, var name: String):
        self.kind = kind
        self.name = name^

    @staticmethod
    def Cores(series: SeriesName) -> Self:
        """One vCPU of `series` for an hour."""
        return Self(Self.CORES, series.as_str())

    @staticmethod
    def Memory(series: SeriesName) -> Self:
        """One GiB of memory of `series` for an hour."""
        return Self(Self.MEMORY, series.as_str())

    @staticmethod
    def Accelerator(type_name: AcceleratorTypeName) -> Self:
        """One accelerator of `type_name` for an hour."""
        return Self(Self.ACCELERATOR, type_name.as_str())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return self.kind < other.kind
        return self.name < other.name

    def __le__(self, other: Self) -> Bool:
        return self == other or self < other

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return self == other or other < self


@fieldwise_init
struct SkuPrice(Copyable, Movable, Equatable):
    """One SKU of the Compute Engine service from the Cloud Billing Catalog
    API's `services.skus.list`, offered in the region asked for: what it
    prices, how it is consumed and the unit price of the rate that starts at
    zero usage."""

    # What it prices.
    var item: PricedItem
    # `category.usageType`.
    var usage: UsageType
    # The unit price of the current pricing and the tier with
    # `startUsageAmount` zero.
    var unit_price: Money

    def __eq__(self, other: Self) -> Bool:
        return self.item == other.item and self.usage == other.usage and self.unit_price == other.unit_price

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct QuotaMetric(Copyable, Movable, Equatable):
    """One entry of a region's `quotas` from `regions.get`. A client keeps a
    whole number that is not negative and fails a value that is not one as
    unreadable."""

    # `metric` (`CPUS`, `PREEMPTIBLE_NVIDIA_H100_GPUS`).
    var metric: String
    # `limit`.
    var limit: UInt64
    # `usage`, when the answer gives it.
    var usage: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return self.metric == other.metric and self.limit == other.limit and _u64_eq(self.usage, other.usage)

    def __ne__(self, other: Self) -> Bool:
        return not self == other
