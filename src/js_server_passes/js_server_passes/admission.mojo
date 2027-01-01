# =============================================================================
# admission.mojo: admission of a submitted job (design 5.6, step 2): the views of
# the pool that `js_sched.admission_ever.can_ever_serve` decides over, built
# from the registry's hosts and the pool's launching machine providers, and the
# one decision a job submit takes from it before anything is recorded.
#
# The port of crates/js-lease-server/src/admit.rs without its `reports_*`
# functions (`caps.mojo`) and the tests of its capabilities (`test_caps.mojo`):
# `Launching`, `Admit` (here `PoolAdmit`), `JobAdmission`, `provider_view`,
# `registered` and `row_host`. `state_of` is in `caps.mojo`.
#
# The hosts are read from the registry (drain, cordon and silence; a taint is not
# read: a tainted host is capable) and from the `node/` rows of the job store
# (`node_rows`), so a submit to a server that did not take a host's hello still
# sees the host. A launching provider's catalog is read from the server's cache
# (`Catalogs.view`), which the tick fills: the read calls no provider and answers
# at once. A catalog the cache has never fetched is `CatalogView.Unread`, which
# counts as "may offer".
#
# A job with host isolation is offered only the registered hosts whose hello
# reported `host-jobs`, and no provider: a machine not launched yet has reported
# nothing. A host in both the registry and the rows is counted once, as the
# registry sees it. When the rows cannot be read the job is admitted and the
# failure logged: a refusal is never taken on less than the rows, and a job
# admitted that no host can take waits in the queue until its limits end it.
#
# Differences from the Rust code:
# - Public here: Mojo has no crate privacy.
# - `Admit` is `PoolAdmit`, so that it does not share its name with
#   `host_starts.Admit`. `Launching`, `PoolAdmit` and `JobAdmission` are generic
#   over the provider type `P` (Rust holds `Arc<dyn CapacityProvider>`), the
#   clock `C` of the catalogs' `Cached`, and `JobAdmission` also over the job
#   store's state store `S` and ids `I` and the registry's placer, session
#   source and clock.
# - `PoolAdmit(launching, cached)` is Rust's `Admit::new` and `PoolAdmit()` is
#   `Admit::default`.
# - `JobAdmission` is a `js_job_service.submit.Admission`: its `can_ever_serve`
#   is synchronous (Rust awaits the rows read on the pool for blocking calls).
# - The warning goes to a `LogSink` the caller gives (`LogSink()` writes to
#   stderr only), not to a `tracing` subscriber.
# - The job store is held as an `ArcPointer`, as Rust holds an `Arc`.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_elastic import CapacityProvider, Instant, Offer
from js_job_service.submit import Admission
from js_jobs import IdSource, Isolation, JobStore, ScaleMark
from js_jobs._log import LogField, LogLevel, LogSink
from js_registry import HostView as RegistryView
from js_registry import Placer, Registry, SessionSource
from js_sched.admission_ever import (
    Admitted,
    CatalogView,
    HostView,
    PoolLimits,
    ProviderView,
    can_ever_serve as _can_ever_serve,
)
from js_state import Store
from js_types import HostId, HostMark, HostState as RegistryState, Requirements

from .caps import reports_host_jobs, state_of
from .catalogs import Cached, Catalogs
from .node_rows import Seen, read

comptime UNREAD_ROWS = "the hosts' rows could not be read: the job is admitted unjudged"
"""What `JobAdmission.can_ever_serve` says when the rows cannot be read."""


struct Launching[P: CapacityProvider](Copyable, Movable):
    """A machine provider that launches for the pool, with what the pool lets
    it launch."""

    # The provider.
    var provider: Self.P
    # How many machines it may hold for the pool: its `provider_limits`
    # `max_machines`, else the pool's.
    var share: UInt32
    # The pool's `provider_limits` on it.
    var limits: PoolLimits

    def __init__(out self, var provider: Self.P, share: UInt32, var limits: PoolLimits):
        """`provider`, holding up to `share` machines for the pool under
        `limits`."""
        self.provider = provider^
        self.share = share
        self.limits = limits^


struct PoolAdmit[P: CapacityProvider, C: Clock](Copyable, Movable):
    """The pool's side of admission: its launching machine providers and the
    cache of their catalogs. The hosts are read at each decision."""

    var _launching: List[Launching[Self.P]]
    # The cache of the launching providers' catalogs; none with none.
    var _cached: Optional[Cached[Self.P, Self.C]]

    def __init__(out self):
        """Admission over no launching provider."""
        self._launching = List[Launching[Self.P]]()
        self._cached = Optional[Cached[Self.P, Self.C]]()

    def __init__(out self, var launching: List[Launching[Self.P]], var cached: Cached[Self.P, Self.C]):
        """Admission over `launching`, the pool's launching machine providers,
        whose catalogs are read from `cached`."""
        self._launching = launching^
        self._cached = Optional[Cached[Self.P, Self.C]](cached^)

    def providers(self) -> List[ProviderView]:
        """The views of the launching providers, each catalog as the cache holds
        it now."""
        var views = List[ProviderView]()
        if self._cached:
            ref cached = self._cached.value()
            var now = cached.now()
            var catalogs = cached.catalogs()
            for i in range(len(self._launching)):
                views.append(provider_view(self._launching[i], catalogs, now))
        return views^


struct JobAdmission[
    S: Store, I: IdSource, P: CapacityProvider, C: Clock, L: Placer, Q: SessionSource, K: Clock
](Admission, Copyable, Movable):
    """Admission of a submitted job (design section 5.6, step 2, `SubmitJob`
    step 3): the hosts that register (a job runs on no other host), and the
    pool's launching machine providers. A job with host isolation is offered
    only the registered hosts whose hello reported `host-jobs`, and no provider.

    The hosts are the registry's and every host whose `node/` row the job store
    holds, a host in both counted once as the registry sees it. When the rows
    cannot be read the job is admitted and the failure logged."""

    var _admit: PoolAdmit[Self.P, Self.C]
    var _registry: Registry[Self.L, Self.Q, Self.K]
    var _jobs: ArcPointer[JobStore[Self.S, Self.I]]
    var _log: LogSink

    def __init__(
        out self,
        var admit: PoolAdmit[Self.P, Self.C],
        var registry: Registry[Self.L, Self.Q, Self.K],
        var jobs: ArcPointer[JobStore[Self.S, Self.I]],
        log: LogSink = LogSink(),
    ):
        """Admission over the hosts of `registry` and the `node/` rows of
        `jobs`, and the launching providers of `admit`; the warning goes to
        `log`."""
        self._admit = admit^
        self._registry = registry^
        self._jobs = jobs^
        self._log = log.copy()

    def can_ever_serve(self, wanted: Requirements, isolation: Isolation) -> Bool:
        """False only when no host and no catalog could ever serve `wanted`; true
        without judging when the rows of the job store cannot be read."""
        var on_the_machine = isolation == Isolation.Host
        var rows = List[Seen]()
        try:
            rows = read(self._registry, self._jobs[])
        except error:
            var fields = List[LogField]()
            fields.append(LogField(String("error"), String(error)))
            self._log.say_fields(LogLevel.Warn, String(UNREAD_ROWS), fields)
            return True
        var held = self._registry.hosts()
        var hosts = List[HostView]()
        for i in range(len(held)):
            ref host = held[i]
            if on_the_machine and not _claims_host_jobs(host):
                continue
            hosts.append(registered(host))
        for i in range(len(rows)):
            ref seen = rows[i]
            if _held_here(held, seen.host()):
                continue
            if on_the_machine and not seen.reports_host_jobs():
                continue
            hosts.append(row_host(seen))
        var providers = List[ProviderView]()
        if not on_the_machine:
            providers = self._admit.providers()
        return _can_ever_serve(wanted, hosts, providers) != Admitted.Refuse


def _held_here(held: List[RegistryView], host: HostId) -> Bool:
    """Whether the registry holds `host`."""
    for i in range(len(held)):
        if held[i].id == host:
            return True
    return False


def _claims_host_jobs(host: RegistryView) -> Bool:
    """Whether a host's hello claim reports that its agent runs host jobs."""
    if not host.claim:
        return False
    return reports_host_jobs(host.claim.value().capabilities())


def provider_view[
    P: CapacityProvider
](one: Launching[P], catalogs: Catalogs[P], now: Instant) -> ProviderView:
    """`one`'s provider as admission sees it at `now`: enabled (no key turns a
    provider off), with its share and limits, its capabilities, and its catalog
    as `catalogs` holds it. A provider that launches nothing (`static`) has no
    catalog, and none is read."""
    var launches = one.provider.can_launch()
    var catalog = CatalogView.Offers(List[Offer]())
    if launches:
        catalog = catalogs.view(one.provider.id(), now)
    return ProviderView(
        kind_is_static=not launches,
        enabled=True,
        share=one.share,
        capabilities=one.provider.capabilities(),
        catalog=catalog^,
        limits=one.limits.copy(),
    )


def registered(host: RegistryView) -> HostView:
    """A host of the registry as admission sees it, on the shape the registry
    places it on (`HostView.placement_shape`: what the host is booked at, what it
    reported, with its validated accelerator facts). A taint, reported or
    announced, does not show: a tainted host is capable, as its taint ends and
    placement alone skips it meanwhile. It is draining when it is being released
    (`HostMark.Releasing`: it is leaving the pool, and nothing ends the mark);
    lost when it is not live (silent past its grace, or not heard since a
    restart). A drain mark (`HostMark.Draining`) is not leaving: `undrain` ends
    it. Nor is the phase an agent announces when it is told to stop
    (`draining`): the agent comes back, as after a restart. Such a host stays
    capable."""
    var placed = host.placement_shape()
    var releasing = False
    if host.mark:
        releasing = host.mark.value() == HostMark.Releasing
    return HostView(
        id=host.id.copy(),
        state=state_of(host.state != RegistryState.Live, Bool(host.cordon_until), len(host.leases) != 0),
        draining=releasing,
        total=placed.resources().copy(),
        facts=placed.capabilities().copy(),
    )


def row_host(seen: Seen) -> HostView:
    """A host known only by its row as admission sees it: lost when it was last
    heard longer ago than the registry's longest grace, serving otherwise;
    draining when its row carries the mark of a release (`ScaleMark.Releasing`,
    which nothing ends); on the shape the registry would place it on. A draining
    mark (`ScaleMark.Draining`) and a taint are not leaving, as for a host the
    registry holds."""
    var releasing = False
    if seen.mark:
        releasing = seen.mark.value() == ScaleMark.Releasing
    return HostView(
        id=seen.host(),
        state=state_of(seen.lost, False, False),
        draining=releasing,
        total=seen.placed.resources().copy(),
        facts=seen.placed.capabilities().copy(),
    )
