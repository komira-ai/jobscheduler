# =============================================================================
# translate.mojo: one machine type in one zone as offers: one per provisioning
# model the configuration lists and the type is sold on, for the type with its
# built-in accelerators, and for an N1 type also one per accelerator the zone
# offers to attach and number of it the N1 table allows.
#
# The port of `translate.rs` of the Rust crate js-provider-gce. Which types
# have which accelerators: the accelerator-optimized types (A2, A3, A4, A4X,
# G2, G4) list theirs in `accelerators`, which states them; an N1 type has none
# built in and takes the T4, P4 or V100 attached, in a zone whose
# `acceleratorTypes` list offers it; every other type has none.
# =============================================================================

from js_elastic import Offer, PriceUnit, Purchase
from js_types import Accelerator, Arch, ExecMode

from .api import PurchaseKind
from .gpu import Translated, translate
from .model import AcceleratorTypeName, AttachedAccelerator, MachineTypeInfo
from .price import Prices
from .quota import RegionQuotas

# Bytes in a MiB.
comptime _MIB: UInt64 = 1 << 20

# The operating system of every offer: the catalog offers Linux machines.
comptime _OS: StaticString = "linux"


@fieldwise_init
struct ArchRow(Copyable, Movable):
    """One row of the architecture table: a machine type name prefix and the
    architecture of the series."""

    # The prefix of the machine type's name.
    var prefix: String
    # The architecture of the series.
    var arch: Arch


def _arch_row(mut rows: List[ArchRow], prefix: String, arch: Arch):
    rows.append(ArchRow(prefix, arch))


def arch_rows() -> List[ArchRow]:
    """The architecture of a series whose machine types do not state one, as
    the machine families resource page (its architecture row) and the Arm VMs
    page give it: Arm for C4A, N4A, Tau T2A and A4X, x86 for the others listed.
    A series with no row and no stated architecture has no offer."""
    var rows = List[ArchRow]()
    _arch_row(rows, "c4a-", Arch.Arm64)
    _arch_row(rows, "n4a-", Arch.Arm64)
    _arch_row(rows, "t2a-", Arch.Arm64)
    _arch_row(rows, "a4x-", Arch.Arm64)
    _arch_row(rows, "e2-", Arch.X86_64)
    _arch_row(rows, "n1-", Arch.X86_64)
    _arch_row(rows, "n2-", Arch.X86_64)
    _arch_row(rows, "n2d-", Arch.X86_64)
    _arch_row(rows, "c3-", Arch.X86_64)
    _arch_row(rows, "c3d-", Arch.X86_64)
    _arch_row(rows, "z3-", Arch.X86_64)
    _arch_row(rows, "a2-", Arch.X86_64)
    _arch_row(rows, "a3-", Arch.X86_64)
    _arch_row(rows, "a4-", Arch.X86_64)
    _arch_row(rows, "g2-", Arch.X86_64)
    _arch_row(rows, "g4-", Arch.X86_64)
    return rows^


@fieldwise_init
struct SoldRow(Copyable, Movable):
    """One row of the sale table: a machine type name prefix and the
    provisioning models a series is sold on, where it is not sold on both."""

    # The prefix of the machine type's name.
    var prefix: String
    # The models the series is sold on.
    var kinds: List[PurchaseKind]


def _sold_row(mut rows: List[SoldRow], prefix: String, spot: Bool):
    var kinds = List[PurchaseKind]()
    if spot:
        kinds.append(PurchaseKind.Spot)
    rows.append(SoldRow(prefix, kinds^))


def sold_rows() -> List[SoldRow]:
    """The provisioning models a series is sold on, where it is not sold on
    both, from the consumption options of the accelerator-optimized machine
    family and the page on creating a VM with attached GPUs, and the GPU quota
    table: none for A4X and A4X Max, Spot only for A4, A3 Ultra and A3 High
    with 1, 2 or 4 GPUs. The reservation and scheduled models these types are
    also sold on are not offered by this catalog."""
    var rows = List[SoldRow]()
    _sold_row(rows, "a4x-", False)
    _sold_row(rows, "a4-", True)
    _sold_row(rows, "a3-ultragpu-", True)
    _sold_row(rows, "a3-highgpu-1g", True)
    _sold_row(rows, "a3-highgpu-2g", True)
    _sold_row(rows, "a3-highgpu-4g", True)
    return rows^


def sold(machine: String, kind: PurchaseKind) -> Bool:
    """Whether a machine type named `machine` is sold as `kind`."""
    for row in sold_rows():
        if machine.startswith(row.prefix):
            for known in row.kinds:
                if known == kind:
                    return True
            return False
    return True


@fieldwise_init
struct Dropped(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a machine has no offer at all."""

    var _v: UInt8

    # Its architecture is not stated and no row of the table gives it.
    comptime Arch = Dropped(_v=0)
    # Its accelerator type name has no letter or digit to spell a model with.
    comptime Unnamed = Dropped(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Arch` or `Unnamed`."""
        if self._v == 0:
            writer.write("Arch")
        else:
            writer.write("Unnamed")


@fieldwise_init
struct Machine(Copyable, Movable):
    """What a machine gives, whatever provisioning model: an offer with no id,
    price, purchase option or quota yet, and the pass-through spelling of its
    accelerator when the translation table does not know it."""

    # The offer.
    var offer: Offer
    # The pass-through spelling of an accelerator the table does not know.
    var unknown_accelerator: Optional[String]


def _lower(text: String) -> String:
    var out = List[UInt8]()
    for b in text.as_bytes():
        if b >= 0x41 and b <= 0x5A:
            out.append(b + 32)
        else:
            out.append(b)
    return String(unsafe_from_utf8=out)


def _arch(info: MachineTypeInfo) -> Optional[Arch]:
    """The architecture of `info`: its stated `architecture` (`X86_64`,
    `ARM64`) read in lower case, or else the row of the table whose prefix
    starts its name."""
    if info.arch:
        try:
            return Optional[Arch](Arch.parse(_lower(info.arch.value().as_str())))
        except:
            pass
    for row in arch_rows():
        if info.name.as_str().startswith(row.prefix):
            return Optional[Arch](row.arch)
    return Optional[Arch]()


def machine(info: MachineTypeInfo, accelerator: Optional[AttachedAccelerator]) raises Dropped -> Machine:
    """What `info` gives with `accelerator` (its built-in accelerators, or
    ones attached to it): CPU (`vcpus` whole cores), memory, the accelerators
    from `gpu.translate`, Linux, the architecture, containers, in the zone of
    `info`, available.

    The disk is `0`: a Compute Engine machine type has no disk of its own, and
    the boot disk a launch attaches is sized by the launch side to the pool's
    shape. Raises `Dropped` when the architecture cannot be determined or the
    accelerator has no name."""
    var arch = _arch(info)
    if not arch:
        raise Dropped.Arch
    var found = Optional[Accelerator]()
    var unknown_accelerator = Optional[String]()
    if accelerator:
        var translated = translate(accelerator.value().type_name, accelerator.value().count)
        if translated.is_unnamed():
            raise Dropped.Unnamed
        if translated.is_unknown():
            unknown_accelerator = Optional[String](String(translated.accelerator().model))
        found = Optional[Accelerator](translated.accelerator())
    # The CPU is whole cores in thousandths; the memory saturates at the largest number of bytes.
    var memory_bytes = UInt64.MAX
    if UInt64(info.memory_mib) <= UInt64.MAX // _MIB:
        memory_bytes = info.memory_mib * _MIB
    var offer = Offer(
        id=String(),
        zone=Optional[String](info.zone.as_str()),
        cpu_millis=UInt64(info.vcpus) * 1000,
        memory_bytes=memory_bytes,
        disk_bytes=0,
        accelerator=found^,
        os=String(_OS),
        arch=arch.value().name(),
        # A machine type does not say which ISA level its CPU reaches, so the offer states none and
        # fits no demand that asks for a level.
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=None,
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )
    return Machine(offer^, unknown_accelerator^)


def offer_id(info: MachineTypeInfo, attached: Optional[AttachedAccelerator], kind: PurchaseKind) -> String:
    """The id of an offer of `info` with `attached` accelerators bought as
    `kind`: the type and the provisioning model (`a3-megagpu-8g/spot`), and
    for attached accelerators the type, `+`, the accelerator, `x` and the
    number (`n1-standard-8+nvidia-tesla-t4x2/spot`). The zone is the offer's
    own field."""
    if attached:
        return String(
            info.name, "+", attached.value().type_name, "x", attached.value().count, "/", kind.name()
        )
    return String(info.name, "/", kind.name())


def offers_for(
    info: MachineTypeInfo,
    attached: Optional[AttachedAccelerator],
    machine: Machine,
    prices: Prices,
    quotas: Optional[RegionQuotas],
    purchase: List[PurchaseKind],
) -> List[Offer]:
    """The offers of `machine`, the machine type `info` with `attached`
    accelerators (or its built-in ones), for the provisioning models
    `purchase` lists in its order and the type is sold on, and for no other:
    each priced from `prices` (none when a part has no SKU, so the offer is
    listed and unpriced) and carrying the quota of `quotas` it counts against
    (none when the quotas could not be read)."""
    var accelerators = attached.copy()
    if not accelerators and len(info.accelerators) > 0:
        accelerators = Optional[AttachedAccelerator](info.accelerators[0].copy())
    var out = List[Offer]()
    for kind in purchase:
        if not sold(info.name.as_str(), kind):
            continue
        var offer = machine.offer.copy()
        offer.id = offer_id(info, attached, kind)
        offer.price_cents_per_hour = prices.hourly(info.name, info.vcpus, info.memory_mib, accelerators, kind)
        offer.purchase = Optional[Purchase](kind.purchase())
        if quotas:
            var type_name = Optional[AcceleratorTypeName]()
            if accelerators:
                type_name = Optional[AcceleratorTypeName](accelerators.value().type_name.copy())
            offer.quota = quotas.value().quota_for(info.name, type_name, kind)
        out.append(offer^)
    return out^
