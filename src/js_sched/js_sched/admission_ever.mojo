# =============================================================================
# admission_ever.mojo: admission of a request to a pool: whether anything could
# ever serve it (design 5.6, step 2), decided before the request is queued.
#
# The port of crates/js-sched/src/admission_ever.rs: `Admission`, `Path`,
# `HostState`, `HostView`, `CatalogView`, `PoolLimits`, `ProviderView`,
# `can_ever_serve`, and the private `inside` and `required`.
#
# This is not the `admission` package of this crate. That one admits an action
# to a worker by measured and predicted load, now, at placement; this one asks
# only whether some path could serve the request at all, once it is free or
# launched, and is asked once, before anything is recorded. Its answer is
# `Admitted.Refuse` only when no path exists, and that refusal is the plain
# constant `no-capable-host`. A host whose advertised network ceiling is below
# the request's level, or lacks one of its host ports, is not capable
# (`js_sched.ceiling`).
#
# `can_ever_serve` takes everything as values: the pool's hosts (`HostView`) and
# its machine providers (`ProviderView`), each with its catalog as the caller
# read it (`CatalogView`) and the pool's limits on it (`PoolLimits`). It reads
# no clock and calls no provider; the caller reads the catalogs before it asks.
#
# Differences from the Rust code:
# - The Rust enum `Admission` is the struct `Admitted`, so that it does not
#   share its name with `js_sched.admission.Admission`: `Admitted.Accept(path)`
#   and the constant `Admitted.Refuse`. The Rust enum `CatalogView` is a struct
#   with the static methods `Offers(offers)` and `Unread()`.
# - `ProviderView` here is not `js_sched.acquire.ProviderView`; import it from
#   this module. Neither is re-exported at the root.
# - `HostView`, `CatalogView`, `PoolLimits` and `ProviderView` do not implement
#   `==`: Rust derives it, and nothing compares two of them.
# - `PoolLimits.allow` and `ProviderView.may_offer`, private in Rust, are
#   public here: Mojo has no crate privacy. `inside` and `required` are public
#   for the same reason, and `required` is tested.
# - `required` builds a `TextMap` (Rust's `Capabilities` is a `BTreeMap`).
# =============================================================================

from js_caps import FLAG_SET, LAYERED_ROOTFS, VM_MOUNTS, mount_provider_key
from js_elastic import Offer, ProviderCaps
from js_types import (
    Capabilities,
    DISK_GIB_KEY,
    EXEC_KEY,
    HostId,
    Model,
    OS_VERSION_KEY,
    Requirements,
    Resources,
    Shape,
)

from .ceiling import ceiling_of, within_ceiling

# One GiB, the unit of the `disk-gib` capability.
comptime _GIB: UInt64 = 1 << 30


struct Path(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The path that admitted a request."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # A capable host of the pool: one that could hold the request once it is
    # free.
    comptime CapableHost = Path(_v=0)
    # A machine provider that may offer a machine for it: an offer of its
    # catalog fits the request and the pool's limits, or its catalog could not
    # be read.
    comptime MayOffer = Path(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("CapableHost")
        else:
            writer.write("MayOffer")


struct Admitted(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether a request is admitted, and by which path."""

    # Whether something could serve it.
    var accepted: Bool
    # The path that admitted it; `Path.CapableHost` for a refusal, which has none.
    var path: Path

    def __init__(out self, *, accepted: Bool, path: Path):
        self.accepted = accepted
        self.path = path

    # Nothing could ever serve it: refuse it at once with `no-capable-host`, and
    # record nothing.
    comptime Refuse = Admitted(accepted=False, path=Path.CapableHost)

    @staticmethod
    def Accept(path: Path) -> Self:
        """Something could serve it, by `path`: queue it."""
        return Self(accepted=True, path=path)

    def __eq__(self, other: Self) -> Bool:
        if self.accepted != other.accepted:
            return False
        return not self.accepted or self.path == other.path

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Accept(<path>)` or `Refuse`."""
        if self.accepted:
            writer.write("Accept(", self.path, ")")
        else:
            writer.write("Refuse")


struct HostState(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What the pool's host table says of a host's presence and work."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Heard from, and holding no lease.
    comptime Serving = HostState(_v=0)
    # Heard from, and holding at least one lease.
    comptime Busy = HostState(_v=1)
    # Silent past its grace: unknown, not absent.
    comptime Lost = HostState(_v=2)
    # Cordoned: it takes no new work until the cordon ends, which it does by
    # intent.
    comptime Cordoned = HostState(_v=3)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Serving")
        elif self._v == 1:
            writer.write("Busy")
        elif self._v == 2:
            writer.write("Lost")
        else:
            writer.write("Cordoned")


@fieldwise_init
struct HostView(Copyable, Movable):
    """A host of the pool, as the caller reads it from its host table."""

    # The host.
    var id: HostId
    # Its presence and work. Every state is capable: a busy, lost or cordoned
    # host could serve the request once it is free, heard again or uncordoned.
    # A taint is not a state here: a tainted host is capable too, as a taint
    # ends (the agent clears it after clean re-checks, or an operator clears
    # it), so the view carries none.
    var state: HostState
    # Whether it is draining: leaving the pool, so never capable.
    var draining: Bool
    # What the pool books of it.
    var total: Resources
    # The capabilities it reports.
    var facts: Capabilities


struct CatalogView(Copyable, Movable):
    """A machine provider's catalog, as the caller could read it."""

    # Whether the catalog was read. When it was not (never fetched, or its fetch
    # failed) it may offer anything inside the provider's capabilities, and is
    # never read as an empty list.
    var is_read: Bool
    # The offers of a catalog that was read, unavailable ones included. An empty
    # list is a catalog that offers nothing.
    var offers: List[Offer]

    def __init__(out self, *, is_read: Bool, var offers: List[Offer]):
        self.is_read = is_read
        self.offers = offers^

    @staticmethod
    def Offers(var offers: List[Offer]) -> Self:
        """The catalog was read: these are its offers, unavailable ones
        included."""
        return Self(is_read=True, offers=offers^)

    @staticmethod
    def Unread() -> Self:
        """The catalog was never fetched, or its fetch failed."""
        return Self(is_read=False, offers=List[Offer]())


struct PoolLimits(Copyable, Movable):
    """The pool's limits on what one machine provider may launch for it (its
    `provider_limits` table)."""

    # The instance types (offer ids) it may launch; None: any.
    var allowed_instance_types: Optional[List[String]]
    # The highest price per hour, in cents; None: any. An offer with no price is
    # outside a price limit: the scaler drops unpriced offers when it picks one,
    # so such an offer would never be launched under the limit.
    var max_price_cents_per_hour: Optional[UInt64]

    def __init__(
        out self,
        var allowed_instance_types: Optional[List[String]] = None,
        max_price_cents_per_hour: Optional[UInt64] = None,
    ):
        self.allowed_instance_types = allowed_instance_types^
        self.max_price_cents_per_hour = max_price_cents_per_hour

    def allow(self, offer: Offer) -> Bool:
        """Whether `offer` is inside the limits."""
        var typed = True
        if self.allowed_instance_types:
            typed = False
            for id in self.allowed_instance_types.value():
                if id == offer.id:
                    typed = True
                    break
        var priced = True
        if self.max_price_cents_per_hour:
            priced = (
                Bool(offer.price_cents_per_hour)
                and offer.price_cents_per_hour.value() <= self.max_price_cents_per_hour.value()
            )
        return typed and priced


struct ProviderView(Copyable, Movable):
    """A machine provider of the pool, as the caller reads it."""

    # Whether it is the `static` kind: hosts that register themselves. It
    # launches nothing and has no catalog, so it never admits a request; its
    # hosts are among the `HostView`s.
    var kind_is_static: Bool
    # Whether it may launch for the pool. No key sets this yet; a caller gives
    # True.
    var enabled: Bool
    # How many machines it may hold for the pool. A provider with no share
    # launches nothing for it.
    var share: UInt32
    # What it says it could ever offer. Every offer of its catalog is inside
    # it, so a request outside it is not served by this provider even when its
    # catalog is `CatalogView.Unread`.
    var capabilities: ProviderCaps
    # Its catalog.
    var catalog: CatalogView
    # The pool's limits on it.
    var limits: PoolLimits

    def __init__(
        out self,
        *,
        kind_is_static: Bool,
        enabled: Bool,
        share: UInt32,
        var capabilities: ProviderCaps,
        var catalog: CatalogView,
        var limits: PoolLimits,
    ):
        self.kind_is_static = kind_is_static
        self.enabled = enabled
        self.share = share
        self.capabilities = capabilities^
        self.catalog = catalog^
        self.limits = limits^

    def may_offer(self, req: Requirements) -> Bool:
        """Whether it may offer a machine for `req`: it launches, is enabled and
        has a share, `req` is inside its capabilities, it forwards host ports
        when `req` declares any (`ProviderCaps.host_ports`; a platform without
        it is passed over), and its catalog is unread or has an offer that fits
        `req` (`Offer.fit`, which does not ask whether the offer is available
        now) and the limits. A provider has no network level to compare, so
        `req`'s level is not checked against it."""
        var launches = (not self.kind_is_static) and self.enabled and self.share > 0
        var offered = True
        if self.catalog.is_read:
            offered = False
            for offer in self.catalog.offers:
                var fits = True
                try:
                    offer.fit(req)
                except:
                    fits = False
                if fits and self.limits.allow(offer):
                    offered = True
                    break
        var ports = len(req.host_ports) == 0 or self.capabilities.host_ports
        return launches and inside(self.capabilities, req) and ports and offered


def can_ever_serve(
    req: Requirements, hosts: List[HostView], providers: List[ProviderView]
) -> Admitted:
    """Whether anything of the pool could ever serve `req`, in the design's
    order: a capable host in `hosts` admits it (`Path.CapableHost`); otherwise a
    provider of `providers` that may offer a machine for it (`Path.MayOffer`);
    otherwise it is refused.

    A host is capable when it is not draining, what the pool books of it holds
    `req`'s resources, and its facts satisfy `req`'s `os`, `arch`, `isa_level`,
    `os_version`, `disk-gib`, `exec`, `layered-rootfs`, `vm-mounts` and each
    `mount-provider.<name>` (as `Shape.satisfies` compares them), and the
    network ceiling its facts advertise (`ceiling_of`) covers `req`'s network
    level and host ports (`within_ceiling`; a host that advertises none has the
    level `none` and no port). Whether it is busy, lost, cordoned or tainted
    does not matter: each ends (placement alone skips a tainted host until its
    taint is cleared). A provider may offer only if it forwards host ports when
    `req` declares any; its level is not checked, and it is not asked for
    `layered-rootfs`, `vm-mounts` or a `mount-provider.<name>` key. A pool with
    no provider that launches admits only through a capable host."""
    var needed = required(req)
    var capable = False
    for host in hosts:
        var shape = Shape.new(host.total.copy(), host.facts.copy())
        var ceiling = ceiling_of(host.facts)
        var within = not Bool(within_ceiling(ceiling, req.network, req.host_ports))
        if not host.draining and shape.satisfies(req.resources, needed) and within:
            capable = True
            break
    if capable:
        return Admitted.Accept(Path.CapableHost)
    for provider in providers:
        if provider.may_offer(req):
            return Admitted.Accept(Path.MayOffer)
    return Admitted.Refuse


def inside(caps: ProviderCaps, req: Requirements) -> Bool:
    """Whether `req` is inside `caps`: its operating system and architecture,
    when it names them, are in the sets, and so is the canonical family of the
    model it needs (its `accelerator.model`, else its booked GPU class, resolved
    through the alias table), as the provider's accelerators are canonical. A
    booked class that is not a model name is in no provider's set; a need that
    names no model is inside."""
    var os = not req.os or req.os.value() in caps.os()
    var arch = not req.arch or req.arch.value() in caps.arch()
    var model = Optional[Model]()
    if req.accelerator:
        model = req.accelerator.value().model.copy()
    var class_ok = not req.resources.gpu_class()
    if model:
        class_ok = model.value().canonical().model in caps.accelerators()
    return os and arch and class_ok


def required(req: Requirements) -> Capabilities:
    """The capabilities a host must report for `req`, as a lease request names
    them: `os`, `arch`, `disk-gib` (rounded up to a whole GiB), `isa_level`,
    `os_version` and `exec`, each only when `req` names it,
    `layered-rootfs=true` when `req` names layers, mounts or host ports
    (`Requirements.layered_rootfs`), `vm-mounts=true` in its place for the
    mounts of a VM job (`Requirements.vm_mounts`), and
    `mount-provider.<name>=true` for each provider `req` names
    (`Requirements.mount_providers`)."""
    var out = Capabilities()
    if req.os:
        _ = out.insert(String("os"), req.os.value())
    if req.arch:
        _ = out.insert(String("arch"), req.arch.value())
    if req.disk_bytes:
        var bytes = req.disk_bytes.value()
        var gib = bytes // _GIB
        if bytes % _GIB != 0:
            gib += 1
        _ = out.insert(String(DISK_GIB_KEY), String(gib))
    if req.isa_level:
        _ = out.insert(String("isa_level"), String(req.isa_level.value()))
    if req.os_version:
        _ = out.insert(String(OS_VERSION_KEY), String(req.os_version.value()))
    if req.exec:
        _ = out.insert(String(EXEC_KEY), req.exec.value().name())
    if req.layered_rootfs:
        _ = out.insert(String(LAYERED_ROOTFS), String(FLAG_SET))
    if req.vm_mounts:
        _ = out.insert(String(VM_MOUNTS), String(FLAG_SET))
    for name in req.mount_providers:
        _ = out.insert(mount_provider_key(name), String(FLAG_SET))
    return out^
