# =============================================================================
# pool.mojo: an elastic pool as the check loop and the status routes see it: what
# the file said about it, the provider and network mode it launches with, what the
# checks found, and the plan of the launch it would make next.
#
# The port of crates/js-lease-server/src/pool.rs. The plan is built from the same
# pieces a launch is: the network mode's steps (`NetworkMode.describe`), the
# provider's host preparation, the agent and the scheduler's address, rendered by
# a `PlanRenderer` with the secret slots masked, so the status routes never hold a
# secret: nothing here calls `NetworkMode.prepare`.
#
# What differs from the Rust crate: `Pool` is built from its fields, not from the
# file's `ElasticPlan` and the server's `Setup` (`Pool::new`, `build_mode`,
# `tls_paths` and `tailscale` wait for the step that gives `js_config` the elastic
# section); the mode is held as the built mode or the error that kept it from being
# built; the masked render is the seam `PlanRenderer`, which the bootstrap step
# implements; `Next` holds either the plan or the miss.
# =============================================================================

from clock import Clock

from js_elastic import (
    AcquireId,
    Artifact,
    BootPlan,
    BootStep,
    CapacityProvider,
    Demand,
    Dimension,
    HostName,
    Offer,
    SchedulerId,
)
from js_network import LaunchCtx, NetworkError, NetworkMode
from js_scaler import OrderedMap
from js_types import ExecMode, MemoryHeadroom, ProviderId, normalise_arch

from .checks import AgentPins, Checker, SharedHealth
from .journal import Journal
from .kinds import Floor
from .launch import BootError

# How long the key of a launch is said to be valid in the plan shown: ten
# minutes, as a launch asks for.
comptime _KEY_VALID_FOR_NS: UInt64 = 600_000_000_000

# The name the plan shown is made for. A launch names its host from the
# scheduler's id and a fresh acquire id; the plan shown is for no launch, so its
# name is a stand-in.
comptime _PREVIEW = "preview"


trait PlanRenderer(Copyable, Movable, Deinitable):
    """Renders a boot plan with every secret slot masked, as the status routes
    show it."""

    def render_masked(self, plan: BootPlan) raises BootError -> String:
        """The text of `plan` with each secret printed as `***`. Raises when the
        plan cannot be rendered."""
        ...


struct Wanted(Copyable, Movable):
    """What a launch would be for."""

    # The request, or `floor`.
    var request: String
    var demand: Demand

    def __init__(out self, *, var request: String, var demand: Demand):
        self.request = request^
        self.demand = demand^


struct NextLaunch(Copyable, Movable, Equatable):
    """The plan of the next launch."""

    var offer: String
    var zone: Optional[String]
    var name: String
    # The boot script with every secret printed as `***`; none when it cannot be
    # made.
    var plan: Optional[String]
    # Why there is no plan.
    var plan_error: Optional[String]
    var secret_slots: List[String]

    def __init__(
        out self,
        *,
        var offer: String,
        var zone: Optional[String],
        var name: String,
        var plan: Optional[String],
        var plan_error: Optional[String],
        var secret_slots: List[String],
    ):
        self.offer = offer^
        self.zone = zone^
        self.name = name^
        self.plan = plan^
        self.plan_error = plan_error^
        self.secret_slots = secret_slots^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.offer == other.offer
            and self.zone == other.zone
            and self.name == other.name
            and self.plan == other.plan
            and self.plan_error == other.plan_error
            and self.secret_slots == other.secret_slots
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct NoOffer(Copyable, Movable, Equatable):
    """A request no offer would serve."""

    var request: String
    # The dimension that fails: `catalog` when there are no offers, `available`
    # when an offer fits and none has capacity, else the first dimension an offer
    # fails.
    var dimension: String

    def __init__(out self, *, var request: String, var dimension: String):
        self.request = request^
        self.dimension = dimension^

    def __eq__(self, other: Self) -> Bool:
        return self.request == other.request and self.dimension == other.dimension

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct Next(Copyable, Movable):
    """The next launch, or why there is none: exactly one of the two is set."""

    var planned: Optional[NextLaunch]
    var no_offer: Optional[NoOffer]

    def __init__(out self, var planned: Optional[NextLaunch], var no_offer: Optional[NoOffer]):
        self.planned = planned^
        self.no_offer = no_offer^


struct Chosen(Copyable, Movable):
    """The offer `choose` picked, or the dimension that fails."""

    # The cheapest offer with capacity that serves the demand.
    var offer: Optional[Offer]
    # When none does, the dimension that fails; empty when one was chosen.
    var missing: String

    def __init__(out self, var offer: Optional[Offer], var missing: String):
        self.offer = offer^
        self.missing = missing^


def dimension_name(dimension: Dimension) -> String:
    """The name of a dimension an offer can fail, as the status page spells it."""
    if dimension == Dimension.Os:
        return "os"
    if dimension == Dimension.Arch:
        return "arch"
    if dimension == Dimension.IsaLevel:
        return "isa_level"
    if dimension == Dimension.Exec:
        return "exec"
    if dimension == Dimension.CpuMillis:
        return "cpu_millis"
    if dimension == Dimension.MemoryBytes:
        return "memory_bytes"
    if dimension == Dimension.DiskBytes:
        return "disk_bytes"
    if dimension == Dimension.AcceleratorVendor:
        return "accelerator_vendor"
    if dimension == Dimension.AcceleratorModel:
        return "gpu_class"
    if dimension == Dimension.AcceleratorCount:
        return "gpus"
    if dimension == Dimension.AcceleratorMemory:
        return "accelerator_memory"
    if dimension == Dimension.AcceleratorInterconnect:
        return "accelerator_interconnect"
    return "accelerator_form_factor"


def _fit_named(offer: Offer, demand: Demand) -> Optional[Dimension]:
    """`Offer.fit`, except that an offer with no accelerators at all fails a
    demand for them by `gpus` (the count it lacks), as the status page always
    said, not by the vendor or model, which it has none of either."""
    try:
        offer.fit(demand)
        return Optional[Dimension]()
    except dimension:
        if (
            dimension == Dimension.AcceleratorVendor
            or dimension == Dimension.AcceleratorModel
        ) and not offer.accelerator:
            return Optional[Dimension](Dimension.AcceleratorCount)
        return Optional[Dimension](dimension)


def _gpus(offer: Offer) -> UInt32:
    if offer.accelerator:
        return offer.accelerator.value().count
    return 0


def _cheaper(a: Offer, b: Offer) -> Bool:
    """Whether `a` sorts before `b`: lowest price (none last), then fewest GPUs,
    then id, then zone (none first)."""
    var price_a = a.price_cents_per_hour.or_else(UInt64.MAX)
    var price_b = b.price_cents_per_hour.or_else(UInt64.MAX)
    if price_a != price_b:
        return price_a < price_b
    if _gpus(a) != _gpus(b):
        return _gpus(a) < _gpus(b)
    if a.id != b.id:
        return a.id < b.id
    if not a.zone:
        return Bool(b.zone)
    if not b.zone:
        return False
    return a.zone.value() < b.zone.value()


def choose(offers: List[Offer], demand: Demand) -> Chosen:
    """The cheapest offer with capacity that serves `demand`: lowest price, then
    fewest GPUs, then id, then zone. Else the dimension that fails: the first
    dimension some offer fails, else `available` when the ones that fit have no
    capacity, else `catalog` when there is no offer."""
    var cheapest = Optional[Int]()
    var first_miss = Optional[Dimension]()
    for i in range(len(offers)):
        var fit = _fit_named(offers[i], demand)
        if fit:
            if not first_miss:
                first_miss = fit.copy()
            continue
        if not offers[i].available:
            continue
        if not cheapest or _cheaper(offers[i], offers[cheapest.value()]):
            cheapest = Optional[Int](i)
    if cheapest:
        return Chosen(Optional[Offer](offers[cheapest.value()].copy()), String(""))
    if len(offers) == 0:
        return Chosen(Optional[Offer](), String("catalog"))
    if first_miss:
        return Chosen(Optional[Offer](), dimension_name(first_miss.value()))
    return Chosen(Optional[Offer](), String("available"))


def preview_host() raises -> HostName:
    """The name of the host the plan shown is for."""
    return HostName.derive(SchedulerId.new(_PREVIEW), AcquireId.new(_PREVIEW))


def _secret_slots(plan: BootPlan) -> List[String]:
    """The slots a plan names: each secret file a step writes."""
    var slots = List[String]()
    for ref step in plan.host_prep:
        if step.is_secret_file():
            slots.append(step.slot.value.copy())
    for ref step in plan.network:
        if step.is_secret_file():
            slots.append(step.slot.value.copy())
    return slots^


struct Pool[P: CapacityProvider, N: NetworkMode & Copyable & Deinitable, R: PlanRenderer](Copyable, Movable):
    """An elastic pool."""

    var name: String
    var kind: String
    var network_kind: String
    var exec: Optional[ExecMode]
    var launch: String
    var max_instances: Int
    var max_spend_per_hour_cents: UInt64
    var health: SharedHealth
    var floor_demand: Demand
    var memory: MemoryHeadroom
    var _provider: Self.P
    # The network mode the pool launches with; none when it could not be built,
    # and `_mode_error` says why.
    var _mode: Optional[Self.N]
    var _mode_error: Optional[NetworkError]
    var _floor: Floor
    var _advertise: Optional[String]
    var _agents: OrderedMap[String, Artifact]
    var _renderer: Self.R

    def __init__(
        out self,
        *,
        var name: String,
        var kind: String,
        var network_kind: String,
        var exec: Optional[ExecMode],
        var launch: String,
        max_instances: Int,
        max_spend_per_hour_cents: UInt64,
        var health: SharedHealth,
        var provider: Self.P,
        var mode: Optional[Self.N],
        var mode_error: Optional[NetworkError],
        var floor: Floor,
        var floor_demand: Demand,
        memory: MemoryHeadroom,
        var advertise: Optional[String],
        var agents: OrderedMap[String, Artifact],
        var renderer: Self.R,
    ):
        self.name = name^
        self.kind = kind^
        self.network_kind = network_kind^
        self.exec = exec^
        self.launch = launch^
        self.max_instances = max_instances
        self.max_spend_per_hour_cents = max_spend_per_hour_cents
        self.health = health^
        self.floor_demand = floor_demand^
        self.memory = memory
        self._provider = provider^
        self._mode = mode^
        self._mode_error = mode_error^
        self._floor = floor^
        self._advertise = advertise^
        self._agents = agents^
        self._renderer = renderer^

    def provider_id(self) -> ProviderId:
        """The id of the pool's provider, which its cached catalog is kept
        under."""
        return self._provider.id()

    def checker[
        C: Clock & Copyable
    ](self, clock: C, journal: Journal) -> Checker[Self.P, Self.N, C]:
        """The check loop of this pool."""
        var pins = Optional[AgentPins]()
        if self.launch == "live":
            pins = Optional[AgentPins](AgentPins(self._agents.keys()))
        return Checker[Self.P, Self.N, C](
            pool=self.name.copy(),
            provider=self._provider.copy(),
            mode=self._mode.copy(),
            mode_error=self._mode_error.copy(),
            floor=self._floor.copy(),
            pins=pins^,
            clock=clock.copy(),
            health=self.health.copy(),
            journal=journal.copy(),
        )

    def next_launch(self, wanted: Wanted, offers: List[Offer]) raises -> Next:
        """The launch that would serve `wanted` out of `offers`, or why none
        would."""
        var chosen = choose(offers, wanted.demand)
        if chosen.offer:
            return Next(Optional[NextLaunch](self._planned(chosen.offer.value())), None)
        return Next(
            None,
            Optional[NoOffer](
                NoOffer(request=wanted.request.copy(), dimension=chosen.missing.copy())
            ),
        )

    def _planned(self, offer: Offer) raises -> NextLaunch:
        var host = preview_host()
        var name = host.as_str()
        var plan = Optional[String]()
        var plan_error = Optional[String]()
        var slots = List[String]()
        try:
            var boot = self._boot_plan(offer, host^)
            plan = Optional[String](self._renderer.render_masked(boot))
            slots = _secret_slots(boot)
        except reason:
            plan_error = Optional[String](String(reason))
        return NextLaunch(
            offer=offer.id.copy(),
            zone=offer.zone.copy(),
            name=name^,
            plan=plan^,
            plan_error=plan_error^,
            secret_slots=slots^,
        )

    def _boot_plan(self, offer: Offer, var host: HostName) raises BootError -> BootPlan:
        """The plan of `offer` on `host`, or why it cannot be made."""
        if not self._advertise:
            raise BootError("server.advertise_url is not set")
        var arch = normalise_arch(offer.arch)
        var agent = self._agents.get(arch)
        if not agent:
            raise BootError("the agent binary for " + arch + " is not available")
        if not self._mode:
            if self._mode_error:
                raise BootError(String(self._mode_error.value()))
            raise BootError("the network mode is not built")
        var advertised = self._advertise.value()
        var end = advertised.byte_length()
        while end > 0 and advertised.as_bytes()[end - 1] == UInt8(ord("/")):
            end -= 1
        var base = String(advertised[byte=:end])
        var ctx = LaunchCtx(self.name.copy(), host.copy(), _KEY_VALID_FOR_NS)
        return BootPlan(
            agent=agent.value().copy(),
            scheduler_url=base^,
            pool=self.name.copy(),
            host=host^,
            host_prep=self._provider.host_prep(offer),
            network=self._mode.value().describe(ctx),
        )
