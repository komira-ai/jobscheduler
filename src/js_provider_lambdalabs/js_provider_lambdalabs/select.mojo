# =============================================================================
# select.mojo: the instance types as offers, and the choice among offers: the
# ones that fit a demand, best first.
#
# The port of `select.rs` of the Rust crate js-provider-lambdalabs.
#
# What differs from the Rust crate: `offers` returns the faults of the allow
# list (`Offered.faults`) where Rust logs them; the provider logs them.
# =============================================================================

from js_elastic import Demand, Offer, PriceUnit, Purchase, ProviderCaps
from js_types import Accelerator, Arch, ExecMode, Model, normalise_arch

from .catalog import Entry, entry
from .model import Architecture, InstanceTypeOffer
from .options import OptionTable

comptime _GIB: UInt64 = 1 << 30

comptime OS: StaticString = "linux"
"""The operating system of every instance type: Lambda launches Linux only."""


def arch_name(architecture: Architecture) -> String:
    """The offer's architecture in the one spelling: `x86_64`, `arm64`, and any
    other text the catalog gives through `normalise_arch`, so a catalog that
    says `aarch64` offers `arm64` and one this package does not know is kept as
    the catalog spells it."""
    if architecture == Architecture.X86_64():
        return Arch.X86_64.name()
    if architecture == Architecture.Arm64():
        return Arch.Arm64.name()
    return normalise_arch(architecture._text)


def capabilities(table: OptionTable) -> ProviderCaps:
    """What the provider could ever offer, from the same sources as `offers`:
    the one operating system, the architecture of every instance type Lambda
    documents as `offers` spells it, and the canonical accelerator model the
    catalog table gives each type of the allow list `table`, which is where an
    offer's accelerator comes from. An instance type of an architecture Lambda
    does not document reaches the catalog as its own text; the provider adds
    those its catalog has carried. A machine runs the agent, so it can be had
    whole and its jobs may declare host ports."""
    var os: List[String] = [String(OS)]
    var arch: List[String] = [arch_name(Architecture.X86_64()), arch_name(Architecture.Arm64())]
    var models = List[Model]()
    for row in table.rows():
        var known = entry(row.instance_type)
        if not known:
            continue
        var accelerator = known.value().accelerator()
        if accelerator:
            models.append(accelerator.value().model.copy())
    return ProviderCaps.new(os, arch, models, True, True)


def row_faults(table: OptionTable, types: List[InstanceTypeOffer]) -> List[String]:
    """What is wrong with the rows of the allow list `table` against Lambda's
    catalog `types` and the catalog table of this package, one line per row: a
    row that names no type Lambda offers (a typo, or a type Lambda withdrew), one
    the catalog table does not know (a type newer than this release), or one
    whose GPU count in Lambda's catalog is not the table's (the table is stale
    for it)."""
    var faults = List[String]()
    for row in table.rows():
        var name = row.instance_type.copy()
        var offered = Optional[InstanceTypeOffer]()
        for kind in types:
            if kind.name == name:
                offered = Optional[InstanceTypeOffer](kind.copy())
                break
        if not offered:
            faults.append(name + " is not offered")
            continue
        var known = entry(name)
        if not known:
            faults.append(name + " is not in the catalog table")
        elif offered.value().gpus != Int(known.value().count):
            faults.append(
                String(name, " has ", offered.value().gpus, " gpus in the catalog, not ", known.value().count)
            )
    return faults^


def _offered(table: OptionTable, kind: InstanceTypeOffer) -> Optional[Accelerator]:
    """The accelerator of the type `kind` when it can be offered: it is on the
    allow list `table`, the catalog table knows it, and Lambda's catalog gives
    it the table's GPU count."""
    if not table.get(kind.name):
        return None
    var known = entry(kind.name)
    if not known or Int(known.value().count) != kind.gpus:
        return None
    return known.value().accelerator()


struct Offered(Movable):
    """The offers of a catalog and the faults of the allow list found on the
    way."""

    # The offers, by type in the order Lambda gave them, and by region within a
    # type.
    var offers: List[Offer]
    # One line per row of the allow list that is skipped, as `row_faults`.
    var faults: List[String]

    def __init__(out self, var offers: List[Offer], var faults: List[String]):
        self.offers = offers^
        self.faults = faults^


def _sorted_regions(kind: InstanceTypeOffer, only: Optional[List[String]]) -> List[String]:
    """The regions of `kind` that have capacity and that `only` allows, sorted,
    each once."""
    var found = List[String]()
    for region in kind.regions:
        var allowed = True
        if only:
            allowed = False
            for wanted in only.value():
                if wanted == region.name:
                    allowed = True
        if not allowed:
            continue
        var at = len(found)
        var seen = False
        while at > 0 and found[at - 1] >= region.name:
            if found[at - 1] == region.name:
                seen = True
                break
            at -= 1
        if not seen:
            found.insert(at, region.name.copy())
    return found^


def offers(table: OptionTable, types: List[InstanceTypeOffer], only: Optional[List[String]]) -> Offered:
    """One offer per (type, region with capacity now). A type is offered when it
    is a row of the allow list `table`, the catalog table of this package knows
    it, and the API gives it the table's GPU count; its accelerator is the
    table's. A row that fails any of these is skipped and named in the faults,
    and the rows beside it are still offered. A type the table knows and `table`
    does not list is not offered. A type with no region that has capacity has no
    offer. When `only` is set, only the regions it lists are offered."""
    var found = List[Offer]()
    for kind in types:
        var accelerator = _offered(table, kind)
        if not accelerator:
            continue
        for region in _sorted_regions(kind, only):
            found.append(
                Offer(
                    id=kind.name.copy(),
                    zone=Optional[String](region.copy()),
                    cpu_millis=UInt64(kind.vcpus) * 1000,
                    memory_bytes=UInt64(kind.memory_gib) * _GIB,
                    disk_bytes=_saturating_gib(kind.storage_gib),
                    accelerator=accelerator.copy(),
                    os=String(OS),
                    arch=arch_name(kind.architecture),
                    # The catalog does not say which ISA level an instance type's
                    # CPU reaches, so the offer states none and fits no demand
                    # that asks for a level.
                    isa_level=None,
                    exec=ExecMode.Container,
                    price_cents_per_hour=Optional[UInt64](kind.price_cents_per_hour),
                    price_unit=PriceUnit.UsCents,
                    available=True,
                    purchase=Optional[Purchase](Purchase.OnDemand()),
                    quota=None,
                    block=None,
                )
            )
    return Offered(found^, row_faults(table, types))


def _saturating_gib(gib: Int) -> UInt64:
    """`gib` GiB in bytes, at most `UInt64.MAX`."""
    var n = UInt64(gib)
    if n > UInt64.MAX >> 30:
        return UInt64.MAX
    return n * _GIB


def _before(a: Offer, b: Offer) -> Bool:
    """Whether `a` is tried before `b`: the cheaper (an offer with no price
    after every priced one), then the one with fewer GPUs, then the lower id,
    then the lower zone."""
    if Bool(a.price_cents_per_hour) != Bool(b.price_cents_per_hour):
        return Bool(a.price_cents_per_hour)
    if a.price_cents_per_hour and a.price_cents_per_hour.value() != b.price_cents_per_hour.value():
        return a.price_cents_per_hour.value() < b.price_cents_per_hour.value()
    var a_gpus = UInt32(0)
    if a.accelerator:
        a_gpus = a.accelerator.value().count
    var b_gpus = UInt32(0)
    if b.accelerator:
        b_gpus = b.accelerator.value().count
    if a_gpus != b_gpus:
        return a_gpus < b_gpus
    if a.id != b.id:
        return a.id < b.id
    if Bool(a.zone) != Bool(b.zone):
        return not a.zone
    return Bool(a.zone) and a.zone.value() < b.zone.value()


def _fits(offer: Offer, demand: Demand) -> Bool:
    """Whether `offer` is available and fits `demand`."""
    if not offer.available:
        return False
    try:
        offer.fit(demand)
    except:
        return False
    return True


def candidates(offers: List[Offer], demand: Demand) -> List[Offer]:
    """The offers that are available and fit `demand`, in the order to try
    them: cheapest first (an offer with no price last), then fewest GPUs, then
    id, then zone. The price orders and never excludes. No offer means no
    capacity."""
    var fits = List[Offer]()
    for offer in offers:
        if not _fits(offer, demand):
            continue
        # An unpriced offer sorts after every priced one: no price is not a
        # cheap price.
        var at = len(fits)
        while at > 0 and _before(offer, fits[at - 1]):
            at -= 1
        fits.insert(at, offer.copy())
    return fits^
