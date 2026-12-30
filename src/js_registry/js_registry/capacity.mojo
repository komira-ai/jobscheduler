# =============================================================================
# capacity.mojo: the `static` machine provider: the registry's host table
# behind one `js_elastic.CapacityProvider`.
#
# The port of crates/js-registry/src/capacity.rs. Its machines are the hosts
# that run the agent and register themselves through `Registry.hello`. It never
# launches one, so it has nothing to acquire, release or put in a catalog, and
# what it answers about a machine it reads from the host table:
#
#   - `acquire` is refused with `RefusalCode.Capacity` for every request, and
#     books, records and changes nothing: the caller falls through to its next
#     provider.
#   - `release` is refused as `Claim.Foreign` for every reference and leaves
#     the host table as it is: this provider launched none of its machines.
#   - `observe` answers `Present` while the host is in the table and live,
#     `Unknown` while it is in the table and silent (lost, or awaiting its
#     first hello since a restart), and `Absent` only once the table no longer
#     holds it: silence never frees. A host its placer holds work on is never
#     forgotten, so such a host never observes `Absent`.
#
# It is a handle over the `Registry` it was made from: each call takes the
# registry's one lock once, like every other registry call, and reads the
# registry's own clock.
#
# Differences from Rust:
#   - The provider is generic over the registry's placer, session source and
#     clock, as the registry is.
#   - A `BTreeSet<String>` of capabilities is the sorted list `ProviderCaps`
#     keeps; a count that does not fit `UInt32` stops at `UInt32.MAX`.
# =============================================================================

from clock import Clock
from js_elastic import (
    AcquireRequest,
    Acquired,
    BootStep,
    Capacity,
    CapacityProvider,
    Claim,
    Held,
    Hello as ElasticHello,
    HostRef,
    HostStatus,
    NoEvents,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ReadyCatalog,
    Reason,
    Refusal as ElasticRefusal,
    RefusalCode,
    Released,
)
from js_types import HostId, HostMark, HostState, Model, ProviderId, normalise_arch

from .host_view import HostView
from .placer import Placer
from .registry import Registry
from .session import SessionSource

# The capability key under which a host reports its operating system.
comptime OS_KEY: StaticString = "os"

# The capability key under which a host reports its CPU architecture.
comptime ARCH_KEY: StaticString = "arch"


def _host_id(text: String) -> Optional[HostId]:
    """The host id `text`, or none when it is not one."""
    try:
        return Optional[HostId](HostId.new(text))
    except:
        return Optional[HostId]()


def _releasing(view: HostView) -> Bool:
    return Bool(view.mark) and view.mark.value() == HostMark.Releasing


def _status(view: HostView) -> HostStatus:
    """The status of a host: being given back when it is marked releasing,
    else active when it is live, and a status of its own (`lost`, `awaiting`)
    when it is silent."""
    if _releasing(view):
        return HostStatus.Terminating()
    if view.state == HostState.Live:
        return HostStatus.Active()
    if view.state == HostState.Lost:
        return HostStatus.Unknown(String("lost"))
    return HostStatus.Unknown(String("awaiting"))


def _held(view: HostView) -> Held:
    """A host as a machine of this provider: its host id is its reference and
    its name."""
    var id = view.id.as_str()
    return Held(
        id=HostRef(id),
        acquire=String(),
        name=Optional[String](id),
        offer=String(),
        zone=Optional[String](),
        status=_status(view),
        ends_unix_seconds=Optional[UInt64](),
    )


struct StaticCapacity[P: Placer, S: SessionSource, C: Clock](CapacityProvider, Copyable, Movable):
    """The `static` provider: the hosts of one `Registry`, which register
    themselves and are never launched. A copy of it is the same provider."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var _registry: Registry[Self.P, Self.S, Self.C]

    def __init__(out self, registry: Registry[Self.P, Self.S, Self.C]):
        """The provider over the host table of `registry`. It holds a handle,
        so it sees every change made through any copy of the registry."""
        self._registry = registry.copy()

    def id(self) -> ProviderId:
        """The registry's pool id."""
        return self._registry.pool_id()

    def can_launch(self) -> Bool:
        """Always false: the hosts register themselves."""
        return False

    def capabilities(self) -> ProviderCaps:
        """The operating systems, architectures (in the one spelling
        `normalise_arch` gives) and GPU classes the hosts in the table
        reported at their last hello. A host that has not said hello since a
        restart has reported nothing and adds nothing; a GPU class that is not
        in the agent's spelling is left out. Whole-host jobs and host ports are
        offered when any host has reported."""
        var hosts = self._registry.hosts()
        var os = List[String]()
        var arch = List[String]()
        var accelerators = List[Model]()
        var any = False
        for view in hosts:
            if not view.claim:
                continue
            any = True
            ref claim = view.claim.value()
            var reported = claim.capabilities()
            var named_os = reported.get(String(OS_KEY))
            if named_os:
                os.append(named_os.value().copy())
            var named_arch = reported.get(String(ARCH_KEY))
            if named_arch:
                arch.append(normalise_arch(named_arch.value()))
            var class_ = claim.resources().gpu_class()
            if class_:
                try:
                    accelerators.append(Model.parse(class_.value()).canonical().model.copy())
                except:
                    pass
        return ProviderCaps.new(os, arch, accelerators, any, any)

    def catalog(self) -> ReadyCatalog:
        """Empty and complete: a static provider has nothing to launch. It is
        an answer, not an error."""
        return ReadyCatalog.offers(List[Offer]())

    def capacity(self) -> Capacity:
        """The hosts in the table that are not being given back (live, lost,
        awaiting or draining), and zero more: it can add none."""
        var kept = UInt64(0)
        var hosts = self._registry.hosts()
        for view in hosts:
            if not _releasing(view):
                kept += 1
        var supplied = UInt32.MAX
        if kept < UInt64(UInt32.MAX):
            supplied = UInt32(kept)
        return Capacity(supplied=supplied, can_add=Optional[UInt32](UInt32(0)))

    def host_prep(self, offer: Offer) -> List[BootStep]:
        """None: nothing is launched, so nothing is prepared."""
        return List[BootStep]()

    def payload_limit(self) -> Int:
        """Zero: no payload is carried, since nothing boots."""
        return 0

    def acquire(self, request: AcquireRequest) -> Acquired:
        """Refused with `RefusalCode.Capacity` and `Reason.NotAllowed`, for
        every request and every repeat of one. Nothing is booked or
        recorded."""
        return Acquired.Refused(ElasticRefusal(code=RefusalCode.Capacity, reason=Reason.NotAllowed()))

    def list(self) raises ProviderError -> List[Held]:
        """Every host in the table, in id order, lost and awaiting ones
        included: the host id is the reference and the name, and there is no
        acquire id, offer or zone. The registry answers from memory, so this
        never fails."""
        var out = List[Held]()
        var hosts = self._registry.hosts()
        for view in hosts:
            out.append(_held(view))
        return out^

    def release(self, id: HostRef) -> Released:
        """Refused as `Claim.Foreign` for every reference, and the host table
        is left alone: this provider launched none of its machines."""
        return Released.Refused(Claim.Foreign)

    def observe(self, id: HostRef) -> Observed:
        """Present while the table holds the host and it is live; unknown while
        it holds it silent, and for a reference that is not a host id; absent
        once the table does not hold it."""
        var host = _host_id(id.as_str())
        if not host:
            return Observed.Unknown()
        var hosts = self._registry.hosts()
        for view in hosts:
            if view.id == host.value():
                if view.state == HostState.Live:
                    return Observed.Present(_status(view))
                return Observed.Unknown()
        return Observed.Absent()

    def verify_instance(self, hello: ElasticHello) -> Optional[HostRef]:
        """The host named `hello.name` when the instance its id is bound to
        (from the first hello that named one) has the id `hello.instance_id`;
        none for a hello with no instance id, a host bound to no instance or
        another one, and a name the table does not hold. It only reads:
        admission stays in `Registry.hello`."""
        if not hello.instance_id:
            return Optional[HostRef]()
        var host = _host_id(hello.name)
        if not host:
            return Optional[HostRef]()
        var bindings = self._registry.bindings()
        var bound = bindings.get(host.value())
        if not bound:
            return Optional[HostRef]()
        var instance = bound.value().instance()
        if instance and instance.value().instance_id == hello.instance_id.value():
            return Optional[HostRef](HostRef(host.value().as_str()))
        return Optional[HostRef]()
