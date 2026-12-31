# =============================================================================
# test_pool.mojo: an elastic pool as the check loop and the status routes see it:
# the offer a request would be launched at, why none would, and the masked plan of
# the launch.
#
# The port of the unit tests of crates/js-lease-server/src/pool.rs (the preview
# name, the dimension a request misses on, the ISA level) and new tests of the rest
# of the file's rules (the spelling of every dimension, the order in which the
# cheapest offer is chosen, a catalog of no offers, offers with no capacity, the
# slots a masked plan names, the four ways a plan cannot be made). The provider and
# the network mode are stand-ins; the masked render is `PlanRenderer`, the seam
# that the bootstrap step fills, here a renderer that prints a secret file's
# contents as `***` as the real one does.
#
# The API assumed of `js_scaler_shell.pool`:
#   - `dimension_name(dimension: Dimension) -> String`: the spelling of the
#     status page (the Rust `DIMENSIONS` table).
#   - `choose(offers: List[Offer], demand: Demand) -> Chosen`: `Chosen.offer:
#     Optional[Offer]` is the cheapest offer with capacity that serves the
#     demand; when none does, `Chosen.missing: String` is the dimension that
#     fails, `catalog` or `available`.
#   - `preview_host() -> HostName`.
#   - `trait PlanRenderer(Copyable, Movable)`: `def render_masked(self, plan:
#     BootPlan) raises BootError -> String` (`BootError` is
#     `js_scaler_shell.launch.BootError`).
#   - `Wanted(request: String, demand: Demand)`; `NextLaunch(offer, zone: Optional,
#     name, plan: Optional[String], plan_error: Optional[String], secret_slots:
#     List[String])`; `NoOffer(request, dimension)`; `Next` with `planned:
#     Optional[NextLaunch]` and `no_offer: Optional[NoOffer]`, exactly one set.
#   - `Pool[P: CapacityProvider, N: NetworkMode & Copyable & Deinitable, R: PlanRenderer]`, made with
#     keywords `name`, `kind`, `network_kind`, `exec: Optional[ExecMode]`, `launch`,
#     `max_instances: Int`, `max_spend_per_hour_cents: UInt64`, `health:
#     SharedHealth`, `provider`, `mode: Optional[N]`, `mode_error:
#     Optional[NetworkError]`, `floor: Floor`, `floor_demand: Demand`, `memory:
#     MemoryHeadroom`, `advertise: Optional[String]`, `agents:
#     OrderedMap[String, Artifact]`, `renderer`; `provider_id()`, `next_launch(self,
#     wanted: Wanted, offers: List[Offer]) -> Next`.
#
# Not ported: `the_tls_files_are_the_certificate_then_the_key` (it tests
# `tls_paths`, which belongs to `build_mode`, left to the step that gives
# `js_config` the elastic section).
#
# Catches: a preview name that is not a host name of a scheduler, a status that
# names the model of a CPU-only catalog (which has none to differ), a dimension
# with no name (shown as `available` though nothing fits), an offer that is not
# the cheapest chosen, a tie broken in the wrong order, an offer with no capacity
# launched at, an empty catalog read as a missing capacity, a plan that holds a
# secret or misses the slots it names, a plan made with no address or agent, and
# a mode's error that is lost.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_elastic import (
    AcquireRequest,
    Acquired,
    Artifact,
    BootPlan,
    BootStep,
    Capacity,
    CapacityProvider,
    Demand,
    Dimension,
    Held,
    Hello,
    HostName,
    HostRef,
    NoEvents,
    Observed,
    Offer,
    ProviderCaps,
    ProviderError,
    ReadyCatalog,
    Released,
    SlotName,
)
from js_network import Contribution, LaunchCtx, NetworkError, NetworkMode
from js_scaler import OrderedMap
from js_scaler.fixtures import GIB, accel, demand as fixture_demand, offer as fixture_offer
from js_scaler_shell.checks import SharedHealth
from js_scaler_shell.kinds import Floor
from js_scaler_shell.launch import BootError
from js_scaler_shell.pool import (
    Chosen,
    NextLaunch,
    Next,
    Pool,
    PlanRenderer,
    Wanted,
    choose,
    dimension_name,
    preview_host,
)
from js_types import (
    Accelerator,
    AcceleratorNeed,
    ExecMode,
    IsaLevel,
    MemoryHeadroom,
    Model,
    ProviderId,
    Resources,
    Vendor,
)

comptime _URL = "https://sched.example.org:7301"
comptime _TEN_MINUTES_NS: UInt64 = 600_000_000_000


def _cpu(id: String) raises -> Offer:
    """An available, priced linux x86_64 offer `id` with no accelerator."""
    var made = fixture_offer(id, 10)
    made.accelerator = Optional[Accelerator]()
    return made^


def _with(id: String, model: String, count: UInt32 = 1) raises -> Offer:
    var made = fixture_offer(id, 10)
    made.accelerator = accel(model, count)
    return made^


def _named(offers: List[Offer], wanted: Demand) -> String:
    """What `choose` says is missing, or `chosen:<id>` when it chose."""
    var chosen = choose(offers, wanted)
    if chosen.offer:
        return "chosen:" + chosen.offer.value().id
    return chosen.missing


def _offers(*items: Offer) -> List[Offer]:
    var out = List[Offer]()
    for item in items:
        out.append(item.copy())
    return out^


def _accelerator_demand(model: String, count: UInt32) raises -> Demand:
    var made = fixture_demand()
    var need = AcceleratorNeed.default()
    need.model = Optional[Model](Model.parse(model))
    need.count = count
    made.accelerator = Optional[AcceleratorNeed](need^)
    return made^


def test_the_preview_name_is_a_host_name() raises:
    """(ported) The name the plan shown is made for is a host name of a
    scheduler: it has the prefix of one and is the same at each call."""
    var name = preview_host().as_str()
    assert_true(name.startswith("js-"), name)
    assert_equal(name, preview_host().as_str())


def test_an_offer_without_accelerators_is_named_by_its_count() raises:
    """(ported) An offer with no accelerators against a demand for some is named
    by `gpus`, the count it lacks, whether the demand names a model or only a
    vendor; an offer of another model is named `gpu_class`, one of another vendor
    `accelerator_vendor`. A status that named the model of a CPU-only catalog
    would name a model it has none of."""
    var wanted = _accelerator_demand("nvidia-a10", 1)
    assert_equal(_named(_offers(_cpu("cpu")), wanted), "gpus")
    assert_equal(_named(_offers(_with("gpu", "nvidia-h100")), wanted), "gpu_class")
    var need = AcceleratorNeed.default()
    need.vendor = Optional[Vendor](Vendor.parse("amd"))
    wanted.accelerator = Optional[AcceleratorNeed](need^)
    assert_equal(
        _named(_offers(_with("gpu", "nvidia-h100")), wanted), "accelerator_vendor"
    )
    assert_equal(_named(_offers(_cpu("cpu")), wanted), "gpus")


def test_a_request_that_misses_only_on_the_level_is_named_isa_level() raises:
    """(ported) A demand for ISA level x86-64-v3 against offers that state none
    and one that states a lower level is named `isa_level`; an offer of a higher
    level is chosen; with no level asked for the cheapest of the offers is
    chosen."""
    var wanted = fixture_demand()
    wanted.accelerator = Optional[AcceleratorNeed]()
    wanted.resources = Resources.new(1000, GIB, 0, Optional[String]())
    wanted.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v3"))
    var none = _cpu("none")
    var low = _cpu("low")
    low.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v2"))
    var v4 = _cpu("v4")
    v4.isa_level = Optional[IsaLevel](IsaLevel.parse("x86-64-v4"))
    assert_equal(_named(_offers(none, low), wanted), "isa_level")
    assert_equal(_named(_offers(low, v4), wanted), "chosen:v4")
    wanted.isa_level = Optional[IsaLevel]()
    assert_equal(_named(_offers(none, low), wanted), "chosen:low")


def test_every_dimension_has_its_status_page_name() raises:
    """(new) Each of the thirteen dimensions an offer can fail has its own
    spelling on the status page, as the Rust table gives it; none is empty and
    none is repeated, so a dimension is never shown as `available`."""
    var dimensions = List[Dimension]()
    dimensions.append(Dimension.Os)
    dimensions.append(Dimension.Arch)
    dimensions.append(Dimension.IsaLevel)
    dimensions.append(Dimension.Exec)
    dimensions.append(Dimension.CpuMillis)
    dimensions.append(Dimension.MemoryBytes)
    dimensions.append(Dimension.DiskBytes)
    dimensions.append(Dimension.AcceleratorVendor)
    dimensions.append(Dimension.AcceleratorModel)
    dimensions.append(Dimension.AcceleratorCount)
    dimensions.append(Dimension.AcceleratorMemory)
    dimensions.append(Dimension.AcceleratorInterconnect)
    dimensions.append(Dimension.AcceleratorFormFactor)
    var names: List[String] = [
        "os",
        "arch",
        "isa_level",
        "exec",
        "cpu_millis",
        "memory_bytes",
        "disk_bytes",
        "accelerator_vendor",
        "gpu_class",
        "gpus",
        "accelerator_memory",
        "accelerator_interconnect",
        "accelerator_form_factor",
    ]
    assert_equal(len(dimensions), 13)
    for i in range(13):
        assert_equal(dimension_name(dimensions[i]), names[i])
        for j in range(i):
            assert_true(names[i] != names[j])


def test_the_cheapest_offer_with_capacity_wins_then_fewest_gpus_then_id_then_zone() raises:
    """(new) Among the offers that serve the demand and have capacity the
    cheapest is chosen; at one price the one with the fewest GPUs, then the lowest
    id, then the lowest zone; an offer with no price is chosen last; one with no
    capacity is never chosen."""
    var wanted = _accelerator_demand("nvidia-a10", 1)
    var dear = fixture_offer("dear", 300)
    var cheap = fixture_offer("cheap", 100)
    assert_equal(_named(_offers(dear, cheap), wanted), "chosen:cheap")

    var big = fixture_offer("a-big", 100)
    big.accelerator = accel("nvidia-a10", 2)
    var small = fixture_offer("z-small", 100)
    assert_equal(_named(_offers(big, small), wanted), "chosen:z-small")

    var second = fixture_offer("b", 100)
    var first = fixture_offer("a", 100)
    assert_equal(_named(_offers(second, first), wanted), "chosen:a")

    var far = fixture_offer("same", 100)
    far.zone = Optional[String]("z2")
    var near = fixture_offer("same", 100)
    near.zone = Optional[String]("z1")
    var chosen = choose(_offers(far, near), wanted)
    assert_equal(chosen.offer.value().zone.value(), "z1")

    var unpriced = fixture_offer("free?", 100)
    unpriced.price_cents_per_hour = Optional[UInt64]()
    assert_equal(_named(_offers(unpriced, dear), wanted), "chosen:dear")
    assert_equal(_named(_offers(unpriced), wanted), "chosen:free?")

    var full = fixture_offer("full", 1)
    full.available = False
    assert_equal(_named(_offers(full, dear), wanted), "chosen:dear")


def test_no_offers_is_the_catalog_dimension() raises:
    """(new) A catalog of no offers is `catalog`, and nothing is chosen."""
    var chosen = choose(List[Offer](), fixture_demand())
    assert_false(Bool(chosen.offer))
    assert_equal(chosen.missing, "catalog")


def test_offers_that_fit_but_have_no_capacity_are_available() raises:
    """(new) Offers that serve the demand but have no capacity are named
    `available`; when another offer misses the demand on a dimension, that
    dimension is named first (the first failing offer decides), as the page has
    always said."""
    var wanted = fixture_demand()
    var full = fixture_offer("full", 10)
    full.available = False
    assert_equal(_named(_offers(full), wanted), "available")
    var other_arch = fixture_offer("arm", 10)
    other_arch.arch = "arm64"
    assert_equal(_named(_offers(full, other_arch), wanted), "arch")
    assert_equal(_named(_offers(other_arch, full), wanted), "arch")


# What the stand-ins were asked.
struct _Asked(Movable):
    var contexts: List[String]
    var prepares: Int
    var rendered: List[BootPlan]

    def __init__(out self):
        self.contexts = List[String]()
        self.prepares = 0
        self.rendered = List[BootPlan]()


struct _Cloud(CapacityProvider, Copyable, Movable):
    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    def __init__(out self):
        pass

    def id(self) -> ProviderId:
        return ProviderId(_checked="planned")

    def can_launch(self) -> Bool:
        return True

    def capabilities(self) -> ProviderCaps:
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        return ReadyCatalog.offers(List[Offer]())

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def host_prep(self, offer: Offer) -> List[BootStep]:
        var steps = List[BootStep]()
        var args = List[String]()
        args.append("prepare-image")
        steps.append(BootStep.Run(args^))
        steps.append(BootStep.SecretFile(String("/etc/image.key"), SlotName("provider.key")))
        return steps^

    def payload_limit(self) -> Int:
        return 1 << 20

    def acquire(self, request: AcquireRequest) -> Acquired:
        return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        return Released.Unknown()

    def observe(self, id: HostRef) -> Observed:
        return Observed.Unknown()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return Optional[HostRef]()


struct _Mode(NetworkMode, Copyable, Movable):
    """A network mode that describes one secret file and counts every `prepare`
    (the plan shown must make none: nothing here may hold a secret)."""

    var asked: ArcPointer[_Asked]

    def __init__(out self):
        self.asked = ArcPointer[_Asked](_Asked())

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        self.asked[].prepares += 1
        return Contribution.empty()

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        self.asked[].contexts.append(
            launch.pool + "|" + launch.host.as_str() + "|" + String(launch.valid_for_ns)
        )
        var steps = List[BootStep]()
        steps.append(BootStep.SecretFile(String("/etc/net.key"), SlotName("network.key")))
        return steps^

    def check(self) raises NetworkError:
        pass

    def forget(self, host: HostName) raises NetworkError:
        pass


struct _Renderer(PlanRenderer, Copyable, Movable):
    """A masked renderer: one line per step, a secret file's content as `***`."""

    var asked: ArcPointer[_Asked]
    var fails: Bool

    def __init__(out self, asked: ArcPointer[_Asked], fails: Bool = False):
        self.asked = asked
        self.fails = fails

    def render_masked(self, plan: BootPlan) raises BootError -> String:
        self.asked[].rendered.append(plan.copy())
        if self.fails:
            raise BootError("the slot network.key is filled twice")
        var text = "agent " + plan.agent.url + " pool " + plan.pool + " host " + plan.host.as_str()
        for step in plan.host_prep:
            if step.is_secret_file():
                text += " secret ***"
        for step in plan.network:
            if step.is_secret_file():
                text += " secret ***"
        return text


def _sha() -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(32):
        out.append(7)
    return out^


def _agents() -> OrderedMap[String, Artifact]:
    var agents = OrderedMap[String, Artifact]()
    agents.insert(String("x86_64"), Artifact(url=String(_URL) + "/agent", sha256=_sha()))
    return agents^


def _pool(
    mode: _Mode,
    renderer: _Renderer,
    advertise: Optional[String],
    mode_built: Bool = True,
) raises -> Pool[_Cloud, _Mode, _Renderer]:
    var error = Optional[NetworkError]()
    if not mode_built:
        error = Optional[NetworkError](
            NetworkError.Misconfigured(String("tailscale: no static build is pinned in this release"))
        )
    return Pool[_Cloud, _Mode, _Renderer](
        name=String("burst"),
        kind=String("lambdalabs"),
        network_kind=String("default"),
        exec=Optional[ExecMode](ExecMode.Container),
        launch=String("live"),
        max_instances=4,
        max_spend_per_hour_cents=1000,
        health=SharedHealth(),
        provider=_Cloud(),
        mode=Optional[_Mode](mode.copy()) if mode_built else Optional[_Mode](),
        mode_error=error^,
        floor=Floor(gpus=0, gpu_class=Optional[Model]()),
        floor_demand=fixture_demand(),
        memory=MemoryHeadroom.full(64 * GIB),
        advertise=advertise.copy(),
        agents=_agents(),
        renderer=renderer.copy(),
    )


def _wanted() raises -> Wanted:
    return Wanted(request=String("req-1"), demand=fixture_demand())


def _wanted_any_arch() raises -> Wanted:
    """What a launch would be for, whatever the architecture of the offer (the
    plan of an offer of another architecture than the demand's is what is
    asked for)."""
    var demand = fixture_demand()
    demand.arch = Optional[String]()
    return Wanted(request=String("req-1"), demand=demand^)


def _planned(next: Next) raises -> NextLaunch:
    assert_true(Bool(next.planned))
    assert_false(Bool(next.no_offer))
    return next.planned.value().copy()


def test_a_masked_plan_names_its_secret_slots() raises:
    """(new) The next launch is the chosen offer with the plan of its launch
    rendered masked: the preview name, the offer's id and zone, the slots of the
    provider's secret files and then the mode's (the text holds `***` and no
    secret), the address of the scheduler without its trailing slash, the agent of
    the offer's architecture, the mode asked to describe a launch valid ten minutes
    for the pool and the preview host, and never asked to prepare one."""
    var mode = _Mode()
    var renderer = _Renderer(mode.asked)
    var pool = _pool(mode, renderer, Optional[String](String(_URL) + "/"))
    var offers = List[Offer]()
    var chosen = fixture_offer("a10", 129)
    chosen.zone = Optional[String]("z1")
    offers.append(chosen^)
    var next = _planned(pool.next_launch(_wanted(), offers))
    var host = preview_host().as_str()
    assert_equal(next.offer, "a10")
    assert_equal(next.zone.value(), "z1")
    assert_equal(next.name, host)
    assert_false(Bool(next.plan_error))
    assert_equal(
        next.plan.value(),
        "agent " + String(_URL) + "/agent pool burst host " + host + " secret *** secret ***",
    )
    assert_equal(len(next.secret_slots), 2)
    assert_equal(next.secret_slots[0], "provider.key")
    assert_equal(next.secret_slots[1], "network.key")
    ref asked = mode.asked[]
    assert_equal(asked.prepares, 0)
    assert_equal(len(asked.contexts), 1)
    assert_equal(asked.contexts[0], "burst|" + host + "|" + String(_TEN_MINUTES_NS))
    assert_equal(len(asked.rendered), 1)
    assert_equal(asked.rendered[0].scheduler_url, String(_URL))
    assert_equal(asked.rendered[0].pool, "burst")
    assert_equal(pool.provider_id().as_str(), "planned")


def test_a_pool_with_no_offer_says_the_request_and_the_dimension() raises:
    """(new) When no offer serves the request the next launch is the request's
    name and the dimension that fails (`catalog` for an empty catalog,
    `arch` for an offer of another architecture), and nothing is rendered."""
    var mode = _Mode()
    var pool = _pool(mode, _Renderer(mode.asked), Optional[String](String(_URL)))
    var none = pool.next_launch(_wanted(), List[Offer]())
    assert_false(Bool(none.planned))
    assert_equal(none.no_offer.value().request, "req-1")
    assert_equal(none.no_offer.value().dimension, "catalog")
    var other = fixture_offer("arm", 10)
    other.arch = "arm64"
    var offers = List[Offer]()
    offers.append(other^)
    var miss = pool.next_launch(_wanted(), offers)
    assert_equal(miss.no_offer.value().dimension, "arch")
    assert_equal(len(mode.asked[].rendered), 0)


def test_a_missing_advertise_url_or_agent_or_mode_is_the_plan_error() raises:
    """(new) A plan that cannot be made still names the offer, the zone and the
    preview name, has no text and no slots, and says why, in this order of
    checking: the address of the scheduler is not set; the agent for the offer's
    architecture is not available (named in the pins' spelling, so `aarch64` is
    `arm64`); the mode could not be built (its own words); the masked render
    refused (the renderer's words)."""
    var offers = List[Offer]()
    offers.append(fixture_offer("a10", 129))
    var arm = List[Offer]()
    var arm_offer = fixture_offer("arm", 129)
    arm_offer.arch = "aarch64"
    arm.append(arm_offer^)

    var mode = _Mode()
    var no_url = _planned(
        _pool(mode, _Renderer(mode.asked), Optional[String]()).next_launch(_wanted_any_arch(), offers)
    )
    assert_equal(no_url.plan_error.value(), "server.advertise_url is not set")
    assert_false(Bool(no_url.plan))
    assert_equal(len(no_url.secret_slots), 0)
    assert_equal(no_url.offer, "a10")
    assert_equal(no_url.name, preview_host().as_str())

    var neither = _planned(
        _pool(mode, _Renderer(mode.asked), Optional[String](), False).next_launch(_wanted_any_arch(), arm)
    )
    assert_equal(neither.plan_error.value(), "server.advertise_url is not set")

    var no_agent = _planned(
        _pool(mode, _Renderer(mode.asked), Optional[String](String(_URL))).next_launch(
            _wanted_any_arch(), arm
        )
    )
    assert_equal(no_agent.plan_error.value(), "the agent binary for arm64 is not available")
    assert_false(Bool(no_agent.plan))

    var unbuilt = _planned(
        _pool(mode, _Renderer(mode.asked), Optional[String](String(_URL)), False).next_launch(
            _wanted_any_arch(), offers
        )
    )
    assert_equal(
        unbuilt.plan_error.value(),
        "network: tailscale: no static build is pinned in this release",
    )
    assert_equal(len(unbuilt.secret_slots), 0)

    var refused = _planned(
        _pool(mode, _Renderer(mode.asked, True), Optional[String](String(_URL))).next_launch(
            _wanted_any_arch(), offers
        )
    )
    assert_equal(refused.plan_error.value(), "the slot network.key is filled twice")
    assert_false(Bool(refused.plan))
    assert_equal(len(refused.secret_slots), 0)
    assert_equal(mode.asked[].prepares, 0)


def test_an_offer_with_no_zone_is_chosen_before_one_with_a_zone_at_the_same_price_and_id() raises:
    """(new) At one price, one GPU count and one id the offer with no zone is
    chosen before the one with a zone, whatever the order of the catalog."""
    var wanted = _accelerator_demand("nvidia-a10", 1)
    var zoned = fixture_offer("same", 100)
    zoned.zone = Optional[String]("z1")
    var bare = fixture_offer("same", 100)
    bare.zone = Optional[String]()
    assert_false(Bool(choose(_offers(zoned, bare), wanted).offer.value().zone))
    assert_false(Bool(choose(_offers(bare, zoned), wanted).offer.value().zone))


def test_a_pool_with_neither_a_mode_nor_a_reason_says_the_mode_is_not_built() raises:
    """(new) A pool that holds no mode and no error for it cannot make a plan, and
    says so."""
    var asked = ArcPointer[_Asked](_Asked())
    var pool = Pool[_Cloud, _Mode, _Renderer](
        name=String("burst"),
        kind=String("lambdalabs"),
        network_kind=String("default"),
        exec=Optional[ExecMode](ExecMode.Container),
        launch=String("live"),
        max_instances=4,
        max_spend_per_hour_cents=1000,
        health=SharedHealth(),
        provider=_Cloud(),
        mode=Optional[_Mode](),
        mode_error=Optional[NetworkError](),
        floor=Floor(gpus=0, gpu_class=Optional[Model]()),
        floor_demand=fixture_demand(),
        memory=MemoryHeadroom.full(64 * GIB),
        advertise=Optional[String](String(_URL)),
        agents=_agents(),
        renderer=_Renderer(asked),
    )
    var offers = List[Offer]()
    offers.append(fixture_offer("a10", 129))
    var next = _planned(pool.next_launch(_wanted(), offers))
    assert_equal(next.plan_error.value(), "the network mode is not built")
    assert_false(Bool(next.plan))


def main() raises:
    test_the_preview_name_is_a_host_name()
    print("test_the_preview_name_is_a_host_name: PASS")
    test_an_offer_without_accelerators_is_named_by_its_count()
    print("test_an_offer_without_accelerators_is_named_by_its_count: PASS")
    test_a_request_that_misses_only_on_the_level_is_named_isa_level()
    print("test_a_request_that_misses_only_on_the_level_is_named_isa_level: PASS")
    test_every_dimension_has_its_status_page_name()
    print("test_every_dimension_has_its_status_page_name: PASS")
    test_the_cheapest_offer_with_capacity_wins_then_fewest_gpus_then_id_then_zone()
    print("test_the_cheapest_offer_with_capacity_wins_then_fewest_gpus_then_id_then_zone: PASS")
    test_no_offers_is_the_catalog_dimension()
    print("test_no_offers_is_the_catalog_dimension: PASS")
    test_offers_that_fit_but_have_no_capacity_are_available()
    print("test_offers_that_fit_but_have_no_capacity_are_available: PASS")
    test_a_masked_plan_names_its_secret_slots()
    print("test_a_masked_plan_names_its_secret_slots: PASS")
    test_a_pool_with_no_offer_says_the_request_and_the_dimension()
    print("test_a_pool_with_no_offer_says_the_request_and_the_dimension: PASS")
    test_a_missing_advertise_url_or_agent_or_mode_is_the_plan_error()
    print("test_a_missing_advertise_url_or_agent_or_mode_is_the_plan_error: PASS")
    test_an_offer_with_no_zone_is_chosen_before_one_with_a_zone_at_the_same_price_and_id()
    print("test_an_offer_with_no_zone_is_chosen_before_one_with_a_zone_at_the_same_price_and_id: PASS")
    test_a_pool_with_neither_a_mode_nor_a_reason_says_the_mode_is_not_built()
    print("test_a_pool_with_neither_a_mode_nor_a_reason_says_the_mode_is_not_built: PASS")
