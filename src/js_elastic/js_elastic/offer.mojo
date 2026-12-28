# =============================================================================
# offer.mojo: what one launchable thing would give, and whether it fits a job:
# `Offer` and the words around it (`Purchase`, `Quota`, `BlockTerms`,
# `PriceUnit`), and `Dimension`, the part of a demand an offer fails.
#
# The port of `js_elastic::offer` (crates/js-elastic/src/offer.rs).
#
# What the port does differently from Rust:
#
#   - `Demand` is a `comptime` alias of `Requirements`.
#   - `Offer.fit` raises the `Dimension` it would return as an error.
#   - `Accelerator` is not `Writable`, so an offer writes its accelerator as
#     `Some(<model>)` or `None`.
# =============================================================================

from js_types import (
    Accelerator,
    AcceleratorMiss,
    ExecMode,
    IsaLevel,
    Requirements,
)
from js_types._debug import debug_quoted
from js_types.accel_vocab import same_optional
from .ids import _bool_text

# What a job needs of a host. The scaler and the matcher read one definition.
comptime Demand = Requirements


@fieldwise_init
struct PriceUnit(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The unit a price is quoted in. Written as its variant name."""

    var _v: UInt8

    # US cents.
    comptime UsCents = PriceUnit(_v=0)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        writer.write("UsCents")


struct Purchase(Copyable, Movable, Equatable, Writable):
    """How a machine from an offer is bought: the purchase option a catalog
    states for it. A provider's configured `purchase` list orders these when
    offers tie on everything else (design 5.6, step 5). Build one with the
    static method of its variant; `Other` holds the option as the catalog
    spells it in `text`."""

    var _tag: UInt8
    # The catalog's spelling: meaningful for Other.
    var text: String

    def __init__(out self, *, _tag: UInt8, var text: String):
        self._tag = _tag
        self.text = text^

    @staticmethod
    def OnDemand() -> Self:
        """Bought by the hour at the list price, kept until released."""
        return Self(_tag=0, text=String())

    @staticmethod
    def Spot() -> Self:
        """Spare capacity at a lower price, which the cloud may take back."""
        return Self(_tag=1, text=String())

    @staticmethod
    def CapacityBlock() -> Self:
        """Capacity reserved for a fixed block of time."""
        return Self(_tag=2, text=String())

    @staticmethod
    def Reserved() -> Self:
        """Capacity held by a reservation the account already has."""
        return Self(_tag=3, text=String())

    @staticmethod
    def Other(var text: String) -> Self:
        """A purchase option the catalog names that none of the others is, as
        the catalog spells it."""
        return Self(_tag=4, text=text^)

    def is_on_demand(self) -> Bool:
        """Whether this is `OnDemand`."""
        return self._tag == 0

    def is_spot(self) -> Bool:
        """Whether this is `Spot`."""
        return self._tag == 1

    def is_capacity_block(self) -> Bool:
        """Whether this is `CapacityBlock`."""
        return self._tag == 2

    def is_reserved(self) -> Bool:
        """Whether this is `Reserved`."""
        return self._tag == 3

    def is_other(self) -> Bool:
        """Whether this is `Other`."""
        return self._tag == 4

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 4:
            return self.text == other.text
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name, and `Other` with its text quoted."""
        if self._tag == 0:
            writer.write("OnDemand")
        elif self._tag == 1:
            writer.write("Spot")
        elif self._tag == 2:
            writer.write("CapacityBlock")
        elif self._tag == 3:
            writer.write("Reserved")
        else:
            writer.write("Other(", debug_quoted(self.text), ")")


@fieldwise_init
struct QuotaLimit(Copyable, Movable, Equatable, Writable):
    """One limit of a `Quota`, in units of the thing it counts (vCPUs or
    accelerators)."""

    # The most the account may run.
    var limit: UInt32
    # How many run now, when the provider says; None: not reported.
    var in_use: Optional[UInt32]

    def __eq__(self, other: Self) -> Bool:
        return self.limit == other.limit and same_optional(
            self.in_use, other.in_use
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `QuotaLimit { limit: 8, in_use: Some(2) }`."""
        writer.write(
            "QuotaLimit { limit: ", self.limit, ", in_use: ", _opt_u32(self.in_use), " }"
        )


def _opt_u32(value: Optional[UInt32]) -> String:
    if value:
        return String("Some(", value.value(), ")")
    return String("None")


def _opt_u64(value: Optional[UInt64]) -> String:
    if value:
        return String("Some(", value.value(), ")")
    return String("None")


def _opt_text(value: Optional[String]) -> String:
    if value:
        return String("Some(", debug_quoted(value.value()), ")")
    return String("None")


def _opt_limit(value: Optional[QuotaLimit]) -> String:
    if value:
        return String("Some(", value.value(), ")")
    return String("None")


@fieldwise_init
struct Quota(Copyable, Movable, Equatable, Writable):
    """A provider account's limits on running machines, for the group of
    machine types and the purchase option an offer belongs to, as the provider
    reported them: one on their vCPUs and one on their accelerators, each None
    when the provider states no such limit for the group (a cloud may limit a
    GPU family by its GPUs only). It is information: nothing removes, delays or
    marks an offer because of it."""

    # The limit on the vCPUs of running machines. None: not stated.
    var vcpus: Optional[QuotaLimit]
    # The limit on the accelerators (GPUs) of running machines, of the offer's
    # accelerator model. None: not stated.
    var accelerators: Optional[QuotaLimit]

    def __eq__(self, other: Self) -> Bool:
        return same_optional(self.vcpus, other.vcpus) and same_optional(
            self.accelerators, other.accelerators
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Quota { vcpus: None, accelerators: None }`."""
        writer.write(
            "Quota { vcpus: ",
            _opt_limit(self.vcpus),
            ", accelerators: ",
            _opt_limit(self.accelerators),
            " }",
        )


@fieldwise_init
struct BlockTerms(Copyable, Movable, Equatable, Writable):
    """The terms of a reserved block of machines that an offer of
    `Purchase.CapacityBlock` would buy. The price of the offer is the block's
    upfront price spread over its machines and hours."""

    # The provider's id of the offering, which a purchase names.
    var offering: String
    # When the block starts, in seconds since the Unix epoch (UTC).
    var start_unix_seconds: UInt64
    # How long the block lasts, in minutes.
    var duration_minutes: UInt64
    # The price of the whole block, paid up front, in US cents (rounded up).
    var upfront_cents: UInt64
    # How many machines the block holds.
    var instances: UInt32

    def __eq__(self, other: Self) -> Bool:
        return (
            self.offering == other.offering
            and self.start_unix_seconds == other.start_unix_seconds
            and self.duration_minutes == other.duration_minutes
            and self.upfront_cents == other.upfront_cents
            and self.instances == other.instances
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `BlockTerms { offering: "x", start_unix_seconds: 1, ... }`."""
        writer.write(
            "BlockTerms { offering: ",
            debug_quoted(self.offering),
            ", start_unix_seconds: ",
            self.start_unix_seconds,
            ", duration_minutes: ",
            self.duration_minutes,
            ", upfront_cents: ",
            self.upfront_cents,
            ", instances: ",
            self.instances,
            " }",
        )


@fieldwise_init
struct Dimension(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The dimension of a `Demand` that an `Offer` fails. Written as its
    variant name."""

    var _v: UInt8

    # The operating system differs.
    comptime Os = Dimension(_v=0)
    # The CPU architecture differs.
    comptime Arch = Dimension(_v=1)
    # The demand asks for an ISA level the offer does not state, or states one
    # of another family or a lower one.
    comptime IsaLevel = Dimension(_v=2)
    # The execution mode differs.
    comptime Exec = Dimension(_v=3)
    # The offer has less CPU.
    comptime CpuMillis = Dimension(_v=4)
    # The offer has less memory.
    comptime MemoryBytes = Dimension(_v=5)
    # The offer has less disk.
    comptime DiskBytes = Dimension(_v=6)
    # The offer's accelerators are of another vendor, or it has none.
    comptime AcceleratorVendor = Dimension(_v=7)
    # The offer's accelerators are of another model (compared by canonical
    # family and, for a full spelling, by its variant's facts), or it has none.
    comptime AcceleratorModel = Dimension(_v=8)
    # The offer has fewer accelerators.
    comptime AcceleratorCount = Dimension(_v=9)
    # The offer's accelerators have less memory per device, or it is not known.
    comptime AcceleratorMemory = Dimension(_v=10)
    # The offer's accelerators are linked by another kind or a smaller domain,
    # or how is not known.
    comptime AcceleratorInterconnect = Dimension(_v=11)
    # The offer's accelerators are of another form factor, or it is not known.
    comptime AcceleratorFormFactor = Dimension(_v=12)

    @staticmethod
    def of_miss(miss: AcceleratorMiss) -> Dimension:
        """The dimension an accelerator miss is."""
        if miss == AcceleratorMiss.Vendor:
            return Dimension.AcceleratorVendor
        if miss == AcceleratorMiss.Model:
            return Dimension.AcceleratorModel
        if miss == AcceleratorMiss.Count:
            return Dimension.AcceleratorCount
        if miss == AcceleratorMiss.Memory:
            return Dimension.AcceleratorMemory
        if miss == AcceleratorMiss.Interconnect:
            return Dimension.AcceleratorInterconnect
        return Dimension.AcceleratorFormFactor

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        var names = List[String]()
        names.append("Os")
        names.append("Arch")
        names.append("IsaLevel")
        names.append("Exec")
        names.append("CpuMillis")
        names.append("MemoryBytes")
        names.append("DiskBytes")
        names.append("AcceleratorVendor")
        names.append("AcceleratorModel")
        names.append("AcceleratorCount")
        names.append("AcceleratorMemory")
        names.append("AcceleratorInterconnect")
        names.append("AcceleratorFormFactor")
        writer.write(names[Int(self._v)])


@fieldwise_init
struct Offer(Copyable, Movable, Equatable, Writable):
    """What one launchable thing would give: the provider's id for it, where,
    its size, its platform and its price."""

    # The provider's name for it; opaque to the core.
    var id: String
    # Where it would run. One offer per zone with capacity.
    var zone: Optional[String]
    # CPU in thousandths of a core.
    var cpu_millis: UInt64
    # Memory in bytes.
    var memory_bytes: UInt64
    # Disk in bytes.
    var disk_bytes: UInt64
    # The accelerators, resolved through the alias table (`accelerator_of`).
    # None when there are none.
    var accelerator: Optional[Accelerator]
    # The operating system (`linux`, `macos`).
    var os: String
    # The CPU architecture, canonical: `x86_64` or `arm64` (every constructor
    # of an offer reads a source's `aarch64` as `arm64`; an architecture no
    # release knows is kept as the source spells it).
    var arch: String
    # The highest ISA level a machine from this offer supports. None: not
    # stated, and then the offer fits no demand that asks for a level.
    var isa_level: Optional[IsaLevel]
    # The mode a host from this offer runs jobs in.
    var exec: ExecMode
    # The price per hour, in the smallest part of the unit. None: not priced.
    var price_cents_per_hour: Optional[UInt64]
    # The unit of the price.
    var price_unit: PriceUnit
    # Whether the catalog has capacity for it now.
    var available: Bool
    # How a machine from it is bought. None: the catalog does not say. It is
    # not part of the fit.
    var purchase: Optional[Purchase]
    # The account's limits for this offer's machine group and purchase option,
    # as information only. None: not known (the provider has none, the account
    # has no entry, or the read failed).
    var quota: Optional[Quota]
    # The terms of the reserved block an offer of `Purchase.CapacityBlock`
    # buys; None for every other offer.
    var block: Optional[BlockTerms]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.id == other.id
            and same_optional(self.zone, other.zone)
            and self.cpu_millis == other.cpu_millis
            and self.memory_bytes == other.memory_bytes
            and self.disk_bytes == other.disk_bytes
            and same_optional(self.accelerator, other.accelerator)
            and self.os == other.os
            and self.arch == other.arch
            and same_optional(self.isa_level, other.isa_level)
            and self.exec == other.exec
            and same_optional(
                self.price_cents_per_hour, other.price_cents_per_hour
            )
            and self.price_unit == other.price_unit
            and self.available == other.available
            and same_optional(self.purchase, other.purchase)
            and same_optional(self.quota, other.quota)
            and same_optional(self.block, other.block)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Offer { id: "x", zone: None, ... }`: the accelerator as
        `Some(<model>)` or `None`."""
        var accelerator = String("None")
        if self.accelerator:
            accelerator = String("Some(", self.accelerator.value().model, ")")
        var isa = String("None")
        if self.isa_level:
            isa = String("Some(", self.isa_level.value(), ")")
        var purchase = String("None")
        if self.purchase:
            purchase = String("Some(", self.purchase.value(), ")")
        var quota = String("None")
        if self.quota:
            quota = String("Some(", self.quota.value(), ")")
        var block = String("None")
        if self.block:
            block = String("Some(", self.block.value(), ")")
        writer.write(
            "Offer { id: ",
            debug_quoted(self.id),
            ", zone: ",
            _opt_text(self.zone),
            ", cpu_millis: ",
            self.cpu_millis,
            ", memory_bytes: ",
            self.memory_bytes,
            ", disk_bytes: ",
            self.disk_bytes,
            ", accelerator: ",
            accelerator,
            ", os: ",
            debug_quoted(self.os),
            ", arch: ",
            debug_quoted(self.arch),
            ", isa_level: ",
            isa,
            ", exec: ",
            self.exec,
            ", price_cents_per_hour: ",
            _opt_u64(self.price_cents_per_hour),
            ", price_unit: ",
            self.price_unit,
            ", available: ",
            _bool_text(self.available),
            ", purchase: ",
            purchase,
            ", quota: ",
            quota,
            ", block: ",
            block,
            " }",
        )

    def fit(self, demand: Requirements) raises Dimension:
        """Whether a host from this offer would serve `demand`: the same
        platform where the demand names one, an ISA level of the same family
        at least as high where the demand asks for one (an offer that states
        no level serves no such demand), at least the CPU, memory and disk
        asked for (the disk both as the `disk-gib` requirement and as the
        scratch disk the request books), and the accelerators the demand
        needs. Whether the offer is available is not part of the fit.

        The accelerator need is resolved through the alias table and compared
        with `AcceleratorNeed.met_by`. The GPUs the demand books must also be
        at most the offer's count, and a demand that books GPUs of a class
        that is not a model name fits no offer. A demand with no accelerator
        and no GPUs fits any offer, GPU offers included.

        Returns normally when it fits. Raises the first `Dimension` it fails:
        platform first (the ISA level after the architecture), then size, then
        the accelerator in the order above."""
        if demand.os:
            if demand.os.value() != self.os:
                raise Dimension.Os
        if demand.arch:
            if demand.arch.value() != self.arch:
                raise Dimension.Arch
        if demand.isa_level:
            if not self.isa_level:
                raise Dimension.IsaLevel
            if not self.isa_level.value().satisfies(demand.isa_level.value()):
                raise Dimension.IsaLevel
        if demand.exec:
            if demand.exec.value() != self.exec:
                raise Dimension.Exec
        if demand.resources.cpu_millis() > self.cpu_millis:
            raise Dimension.CpuMillis
        if demand.resources.memory_bytes() > self.memory_bytes:
            raise Dimension.MemoryBytes
        if demand.disk_bytes:
            if demand.disk_bytes.value() > self.disk_bytes:
                raise Dimension.DiskBytes
        if demand.resources.disk_bytes() > self.disk_bytes:
            raise Dimension.DiskBytes
        self._accelerator_fit(demand)

    def _accelerator_fit(self, demand: Requirements) raises Dimension:
        """The accelerator part of `fit`."""
        if demand.accelerator:
            try:
                demand.accelerator.value().met_by(self.accelerator.copy())
            except miss:
                raise Dimension.of_miss(miss)
        elif demand.resources.gpu_class():
            raise Dimension.AcceleratorModel
        var have = UInt64(0)
        if self.accelerator:
            have = UInt64(self.accelerator.value().count)
        if demand.resources.gpus() > have:
            raise Dimension.AcceleratorCount
