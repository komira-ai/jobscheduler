# =============================================================================
# translate.mojo: one instance type as offers: one per (availability zone,
# purchase option) for on-demand and spot, and one per Capacity Block
# offering.
#
# The port of `translate.rs` of the Rust crate js-provider-ec2. The Rust
# `BTreeSet` and `BTreeMap` of a sale are lists here: the zones ascending and
# distinct, the blocks in the order their offers are wanted.
# =============================================================================

from js_elastic import BlockTerms, Offer, PriceUnit, Purchase, Quota
from js_types import Accelerator, Arch, ExecMode

from .api import PurchaseKind
from .gpu import translate
from .model import BlockOffering, InstanceType, InstanceTypeInfo, Zone
from .price import hourly_share

# Bytes in a MiB.
comptime _MIB: UInt64 = 1 << 20

# Bytes in a GB, the unit of `InstanceStorageInfo.TotalSizeInGB`.
comptime _GB: UInt64 = 1_000_000_000

# The operating system of every offer: the catalog offers Linux machines.
comptime _OS: StaticString = "linux"

comptime _MAX: UInt64 = ~UInt64(0)


@fieldwise_init
struct Dropped(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a type has no offer at all."""

    var _v: Int

    # None of its architectures is one the scheduler runs (an `i386`-only or a
    # Mac type).
    comptime Arch = Dropped(_v=0)
    # Its GPU has no name to spell a model with.
    comptime Unnamed = Dropped(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Arch")
        else:
            writer.write("Unnamed")


@fieldwise_init
struct Machine(Copyable, Movable):
    """What a type gives, whatever zone and purchase option: an offer with no
    zone, price, purchase option or quota yet, and the pass-through spelling
    of its GPU when the translation table does not know it."""

    # The offer.
    var offer: Offer
    # The spelling of the GPU, when the table does not know it.
    var unknown_gpu: Optional[String]


@fieldwise_init
struct SpotCents(Copyable, Movable):
    """The spot price of a zone, in cents per hour."""

    # The zone.
    var zone: Zone
    # The price, in cents.
    var cents: UInt64


@fieldwise_init
struct QuotaOf(Copyable, Movable):
    """The quota of a purchase option."""

    # The option.
    var kind: PurchaseKind
    # Its quota.
    var quota: Quota


@fieldwise_init
struct BlockSale(Copyable, Movable):
    """A Capacity Block offering with its upfront price in cents."""

    # The offering.
    var offering: BlockOffering
    # The upfront price, in cents.
    var upfront_cents: UInt64


@fieldwise_init
struct Sale(Copyable, Movable):
    """Where and how a type is sold, read from the cloud's answers."""

    # The zones whose offering lists the type, ascending and distinct.
    var zones: List[Zone]
    # The on-demand price in cents per hour, if the type has one.
    var on_demand: Optional[UInt64]
    # The spot price of each zone that has one, in cents per hour.
    var spot: List[SpotCents]
    # The quota of each purchase option the account has one for.
    var quota: List[QuotaOf]
    # The Capacity Block offerings of the type with their upfront price in
    # cents, sorted by zone and offering id.
    var blocks: List[BlockSale]


def _arch(info: InstanceTypeInfo) -> Optional[Arch]:
    """The architecture of a type: the first of its supported architectures
    that the scheduler runs (so `aarch64` is `arm64`)."""
    for name in info.architectures:
        try:
            return Optional[Arch](Arch.parse(name.name))
        except:
            pass
    return Optional[Arch]()


def _saturating_mul(a: UInt64, b: UInt64) -> UInt64:
    if a != 0 and b > _MAX // a:
        return _MAX
    return a * b


def machine(info: InstanceTypeInfo) raises Dropped -> Machine:
    """What `info` gives in any zone: CPU (`vcpus` whole cores), memory, the
    instance store as disk, the accelerators from `gpu.translate`, Linux, the
    architecture, containers.

    The disk is the type's instance store; a type with none states 0, because
    the root volume a launch attaches is sized by the launch side to the
    pool's shape, not by the type. Raises `Dropped` when the type has no
    architecture the scheduler runs or its GPU no name."""
    var arch = _arch(info)
    if not arch:
        raise Dropped.Arch
    var gpus = translate(info.gpus)
    var accelerator = Optional[Accelerator]()
    var unknown_gpu = Optional[String]()
    if gpus._v == 3:
        raise Dropped.Unnamed
    if gpus._v == 1:
        accelerator = gpus.accelerator.copy()
    elif gpus._v == 2:
        unknown_gpu = Optional[String](gpus.accelerator.value().model.as_str())
        accelerator = gpus.accelerator.copy()
    var storage = _saturating_mul(info.instance_storage_gb.or_else(0), _GB)
    var offer = Offer(
        id=info.name.as_str(),
        zone=Optional[String](),
        cpu_millis=UInt64(info.vcpus) * 1000,
        memory_bytes=_saturating_mul(info.memory_mib, _MIB),
        disk_bytes=storage,
        accelerator=accelerator^,
        os=String(_OS),
        arch=arch.value().name(),
        # DescribeInstanceTypes does not say which ISA level a type's CPU
        # reaches, so the offer states none and fits no demand that asks for a
        # level.
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )
    return Machine(offer=offer^, unknown_gpu=unknown_gpu^)


def _offer_id(instance_type: InstanceType, kind: PurchaseKind, offering: Optional[String]) -> String:
    """The id of an offer of `instance_type` bought as `kind`: `type/option`
    (`p5.48xlarge/spot`), and for a Capacity Block
    `type/capacity-block/offering`. The zone is the offer's own field."""
    if offering:
        return instance_type.as_str() + "/" + kind.name() + "/" + offering.value()
    return instance_type.as_str() + "/" + kind.name()


def _quota_of(sale: Sale, kind: PurchaseKind) -> Optional[Quota]:
    for entry in sale.quota:
        if entry.kind == kind:
            return Optional[Quota](entry.quota.copy())
    return Optional[Quota]()


def _spot_of(sale: Sale, zone: Zone) -> Optional[UInt64]:
    for entry in sale.spot:
        if entry.zone == zone:
            return Optional[UInt64](entry.cents)
    return Optional[UInt64]()


def _sold(
    machine: Machine,
    instance_type: InstanceType,
    sale: Sale,
    kind: PurchaseKind,
    zone: Zone,
    price: Optional[UInt64],
) -> Offer:
    var offer = machine.offer.copy()
    offer.id = _offer_id(instance_type, kind, None)
    offer.zone = Optional[String](zone.as_str())
    offer.price_cents_per_hour = price
    offer.purchase = Optional[Purchase](kind.purchase())
    offer.quota = _quota_of(sale, kind)
    return offer^


def offers_for(
    machine: Machine, instance_type: InstanceType, sale: Sale, purchase: List[PurchaseKind]
) -> List[Offer]:
    """The offers of `machine` for the options `purchase` lists, and for no
    other: for on-demand and spot, one per zone of `sale`, available, priced
    from `sale` (None when the answer has no price for it, so the offer is
    listed and unpriced) and carrying the quota of that option; for capacity
    blocks, one per offering, priced at its upfront fee over its instance
    hours and carrying its terms and no quota (instances in a Capacity Block
    do not count against the on-demand limits). Sorted by zone, then the order
    of `purchase`, then the offering."""
    var offers = List[Offer]()
    for kind in purchase:
        if kind == PurchaseKind.OnDemand:
            for zone in sale.zones:
                offers.append(_sold(machine, instance_type, sale, kind, zone, sale.on_demand))
        elif kind == PurchaseKind.Spot:
            for zone in sale.zones:
                offers.append(_sold(machine, instance_type, sale, kind, zone, _spot_of(sale, zone)))
        else:
            for block in sale.blocks:
                var offering = block.offering.copy()
                var offer = machine.offer.copy()
                offer.id = _offer_id(instance_type, kind, Optional[String](offering.id))
                offer.zone = Optional[String](offering.zone.as_str())
                offer.price_cents_per_hour = hourly_share(
                    block.upfront_cents, offering.instance_count, offering.duration_minutes
                )
                offer.purchase = Optional[Purchase](kind.purchase())
                offer.block = Optional[BlockTerms](
                    BlockTerms(
                        offering=offering.id,
                        start_unix_seconds=offering.start_unix_seconds,
                        duration_minutes=offering.duration_minutes,
                        upfront_cents=block.upfront_cents,
                        instances=offering.instance_count,
                    )
                )
                offers.append(offer^)
    return _by_zone(offers^)


def _zone_text(offer: Offer) -> String:
    if offer.zone:
        return offer.zone.value()
    return String()


def _by_zone(var offers: List[Offer]) -> List[Offer]:
    """The offers sorted by zone, equal zones in the order given (a stable
    insertion sort)."""
    var sorted = List[Offer]()
    for i in range(len(offers)):
        var zone = _zone_text(offers[i])
        var at = len(sorted)
        while at > 0 and _zone_text(sorted[at - 1]) > zone:
            at -= 1
        sorted.insert(at, offers[i].copy())
    return sorted^
