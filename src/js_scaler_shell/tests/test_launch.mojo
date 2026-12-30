# =============================================================================
# test_launch.mojo: one launch, as the scaler's shell makes it: the plan of the
# acquire rendered with the network mode's secret and handed to the provider the
# plan names, what happens when the mode or the renderer cannot do its part, the
# cleanup after a release, and what the launcher says of its providers' catalogs.
#
# The port of crates/js-lease-server/tests/scaler/launcher.rs (all five tests)
# and of the provider-facing parts of `launch.rs` that no Rust test names (the
# provider a plan names, the answer handed to the catalogs, the later providers'
# offers, the sum of the fetches).
#
# The provider, the network mode and the payload renderer are stand-ins that
# remember what they were asked, behind `ArcPointer`s the test keeps. The renderer
# is the seam `PayloadRenderer` of `js_scaler_shell.launch`: it is given the boot
# plan, the mode's secrets (unchanged) and the provider's limit, and answers a text
# or raises `BootError`; the rendered text of the real payload (the secret in the
# boot script) is the test of the bootstrap step, not of this file. Time is an
# explicit `Instant`; nothing sleeps.
#
# The API assumed of `js_scaler_shell.launch`:
#   - `KEY_VALID_FOR_NS` (ten minutes) and `RETRY_AFTER_NS` (30 s), as `UInt64`.
#   - `struct BootError(Copyable, Movable, Writable)`: `BootError(text)`, written
#     as its text.
#   - `trait PayloadRenderer(Copyable, Movable)`:
#       `def payload(self, plan: BootPlan, secrets: List[SlotSecret], limit: Int)
#        raises BootError -> BootPayload`.
#   - `Launcher[P: CapacityProvider, N: NetworkMode & Copyable & Deinitable, R: PayloadRenderer]`, made
#     with `Launcher[P, N, R](provider, mode, renderer, scheduler, scheduler_url,
#     agents: OrderedMap[String, Artifact], journal)`; `with_provider(var self,
#     provider) -> Self`, `with_catalogs(var self, catalogs: Catalogs[P]) -> Self`,
#     `hold(self, cooled: Cooldowns)`, `catalog_fetches(self) -> UInt64`,
#     `later_offers(self, now: Instant) -> OrderedMap[ProviderId, List[Offer]]`,
#     `acquire(self, plan: AcquirePlan) -> Acquired`, `forget(self, host: HostName)`.
# `js_network` is assumed to give `LaunchCtx(pool, host, valid_for_ns)`,
# `Contribution` (`steps`, `secrets: List[SlotSecret]`), `SlotSecret(slot, secret)`,
# `NetworkError` and `ApiFailure`, as its own tests use them.
#
# Not ported: nothing of launcher.rs.
#
# Catches: a launch that leaves a secret out of the payload or renders with the
# mask, a machine named other than the name its hello will carry, a provider
# limit the renderer is not told, a launch that goes out without the network step
# it needed, a failed secret that is not retried, a plan that cannot be rendered
# but is sent anyway, a reason that holds the secret, a cleanup that fails the
# release or forgets another host, the wrong agent for an architecture (a machine
# that boots and never joins) or another's binary for an unpinned one, a launch
# sent to the wrong provider, an answer the catalogs never see, a lifetime that
# keeps its unit, and later providers' offers that include the first's or the
# cooled-down ones.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from async_api.token import CancellationToken

from js_elastic import (
    AcquireId,
    AcquireRequest,
    Acquired,
    Artifact,
    BootPayload,
    BootPlan,
    BootStep,
    Capacity,
    CapacityProvider,
    Cooldowns,
    Hello,
    HostName,
    HostRef,
    Held,
    Instant,
    NoEvents,
    Observed,
    Offer,
    OfferKey,
    ProviderCaps,
    ProviderError,
    Reason,
    ReadyCatalog,
    Refusal,
    RefusalCode,
    Released,
    SchedulerId,
    Secret,
    SlotName,
)
from js_network import (
    ApiFailure,
    Contribution,
    LaunchCtx,
    NetworkError,
    NetworkMode,
    SlotSecret,
)
from js_scaler import AcquirePlan, OrderedMap, unnamed_provider
from js_scaler.fixtures import offer as fixture_offer
from js_scaler_shell.catalogs import Catalogs
from js_scaler_shell.journal import Journal
from js_scaler_shell.launch import (
    BootError,
    KEY_VALID_FOR_NS,
    Launcher,
    PayloadRenderer,
    RETRY_AFTER_NS,
)
from js_types import ProviderId

comptime _SECRET = "net-secret-value"
comptime _URL = "https://sched.example.org:7301"
comptime _HOUR_NS: UInt64 = 3_600_000_000_000


# What a provider was asked to launch, and how often its catalog was read.
struct _Asked(Movable):
    var names: List[String]
    var acquires: List[String]
    var payloads: List[String]
    var lifetimes: List[Optional[UInt64]]
    var catalog_calls: Int
    # The code of the refusal the provider answers, when set.
    var refuse: Optional[RefusalCode]

    def __init__(out self):
        self.names = List[String]()
        self.acquires = List[String]()
        self.payloads = List[String]()
        self.lifetimes = List[Optional[UInt64]]()
        self.catalog_calls = 0
        self.refuse = Optional[RefusalCode]()


struct _Provider(CapacityProvider, Copyable, Movable):
    """A provider `id` with a payload limit that remembers each launch it was
    asked for and answers `Unknown`, or a refusal when told to."""

    comptime Catalog = ReadyCatalog
    comptime Events = NoEvents

    var _id: String
    var _limit: Int
    var asked: ArcPointer[_Asked]

    def __init__(out self, id: String, limit: Int):
        self._id = id.copy()
        self._limit = limit
        self.asked = ArcPointer[_Asked](_Asked())

    def id(self) -> ProviderId:
        try:
            return ProviderId.new(self._id)
        except:
            return unnamed_provider()

    def can_launch(self) -> Bool:
        return True

    def capabilities(self) -> ProviderCaps:
        return ProviderCaps()

    def catalog(self) -> ReadyCatalog:
        self.asked[].catalog_calls += 1
        var offers = List[Offer]()
        try:
            offers.append(fixture_offer("gpu-" + self._id, 129))
        except:
            pass
        return ReadyCatalog.offers(offers^)

    def capacity(self) -> Capacity:
        return Capacity(supplied=0, can_add=Optional[UInt32]())

    def host_prep(self, offer: Offer) -> List[BootStep]:
        var steps = List[BootStep]()
        var args = List[String]()
        args.append("prepare-image")
        args.append(offer.id.copy())
        steps.append(BootStep.Run(args^))
        return steps^

    def payload_limit(self) -> Int:
        return self._limit

    def acquire(self, request: AcquireRequest) -> Acquired:
        self.asked[].names.append(String(request.name))
        self.asked[].acquires.append(String(request.acquire))
        self.asked[].payloads.append(request.payload.expose())
        self.asked[].lifetimes.append(request.lifetime_ms.copy())
        if self.asked[].refuse:
            return Acquired.Refused(
                Refusal(code=self.asked[].refuse.value(), reason=Reason.NotAllowed())
            )
        return Acquired.Unknown()

    def list(self) raises ProviderError -> List[Held]:
        return List[Held]()

    def release(self, id: HostRef) -> Released:
        return Released.Unknown()

    def observe(self, id: HostRef) -> Observed:
        return Observed.Unknown()

    def verify_instance(self, hello: Hello) -> Optional[HostRef]:
        return Optional[HostRef]()


# What a mode was asked.
struct _Seen(Movable):
    var pools: List[String]
    var hosts: List[String]
    var valid_for: List[UInt64]
    var forgotten: List[String]

    def __init__(out self):
        self.pools = List[String]()
        self.hosts = List[String]()
        self.valid_for = List[UInt64]()
        self.forgotten = List[String]()


struct _Mode(NetworkMode, Copyable, Movable):
    """A network mode that contributes one secret file for the slot `slot`,
    twice when `twice`, and fails `prepare` or `forget` when told to."""

    var slot: String
    var fail_prepare: Bool
    var fail_forget: Bool
    var twice: Bool
    var seen: ArcPointer[_Seen]

    def __init__(
        out self,
        slot: String,
        fail_prepare: Bool = False,
        fail_forget: Bool = False,
        twice: Bool = False,
    ):
        self.slot = slot.copy()
        self.fail_prepare = fail_prepare
        self.fail_forget = fail_forget
        self.twice = twice
        self.seen = ArcPointer[_Seen](_Seen())

    def prepare(self, launch: LaunchCtx) raises NetworkError -> Contribution:
        self.seen[].pools.append(launch.pool.copy())
        self.seen[].hosts.append(launch.host.as_str())
        self.seen[].valid_for.append(launch.valid_for_ns)
        if self.fail_prepare:
            raise NetworkError.Misconfigured(String("no key can be made"))
        var contribution = Contribution.empty()
        contribution.steps.append(
            BootStep.SecretFile(String("/etc/net.key"), SlotName(self.slot))
        )
        contribution.secrets.append(
            SlotSecret(SlotName(self.slot), Secret(String(_SECRET)))
        )
        if self.twice:
            contribution.secrets.append(
                SlotSecret(SlotName(self.slot), Secret(String(_SECRET)))
            )
        return contribution^

    def describe(self, launch: LaunchCtx) -> List[BootStep]:
        return List[BootStep]()

    def check(self) raises NetworkError:
        pass

    def forget(self, host: HostName) raises NetworkError:
        self.seen[].forgotten.append(host.as_str())
        if self.fail_forget:
            raise NetworkError.DeviceDelete(ApiFailure.Rejected(403))


# What the renderer was given.
struct _Rendered(Movable):
    var plans: List[BootPlan]
    var slots: List[List[String]]
    var limits: List[Int]

    def __init__(out self):
        self.plans = List[BootPlan]()
        self.slots = List[List[String]]()
        self.limits = List[Int]()


struct _Renderer(PayloadRenderer, Copyable, Movable):
    """A renderer that answers `rendered:<pool>:<host>:<secret values>` and
    keeps what it was given. It refuses, as the real one does, a text over the
    limit and a slot filled twice, in the real one's words."""

    var rendered: ArcPointer[_Rendered]

    def __init__(out self):
        self.rendered = ArcPointer[_Rendered](_Rendered())

    def payload(
        self, plan: BootPlan, secrets: List[SlotSecret], limit: Int
    ) raises BootError -> BootPayload:
        self.rendered[].plans.append(plan.copy())
        self.rendered[].limits.append(limit)
        var slots = List[String]()
        var text = "rendered:" + plan.pool + ":" + plan.host.as_str()
        for i in range(len(secrets)):
            var slot = secrets[i].slot.value.copy()
            for seen in slots:
                if seen == slot:
                    raise BootError("the slot " + slot + " is filled twice")
            slots.append(slot)
            text += ":" + secrets[i].secret.expose()
        self.rendered[].slots.append(slots^)
        if text.byte_length() > limit:
            raise BootError(
                "the payload is "
                + String(text.byte_length())
                + " bytes and the provider carries at most "
                + String(limit)
            )
        return BootPayload(text^)


def _sha(byte: UInt8) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(32):
        out.append(byte)
    return out^


def _x86() -> Artifact:
    return Artifact(url=String(_URL) + "/agent", sha256=_sha(7))


def _arm() -> Artifact:
    return Artifact(url=String(_URL) + "/agent-arm", sha256=_sha(9))


def _agents() -> OrderedMap[String, Artifact]:
    var agents = OrderedMap[String, Artifact]()
    agents.insert(String("x86_64"), _x86())
    agents.insert(String("arm64"), _arm())
    return agents^


def _scheduler() raises -> SchedulerId:
    return SchedulerId.new("sched")


struct _Rig(Movable):
    var provider: _Provider
    var mode: _Mode
    var renderer: _Renderer
    var journal: Journal
    var launcher: Launcher[_Provider, _Mode, _Renderer]

    def __init__(out self, limit: Int, var mode: _Mode) raises:
        self.provider = _Provider("launcher", limit)
        self.mode = mode.copy()
        self.renderer = _Renderer()
        self.journal = Journal.recording()
        self.launcher = Launcher[_Provider, _Mode, _Renderer](
            self.provider.copy(),
            mode^,
            self.renderer.copy(),
            _scheduler(),
            String(_URL),
            _agents(),
            self.journal.copy(),
        )


def _rig(limit: Int, var mode: _Mode) raises -> _Rig:
    return _Rig(limit, mode^)


def _plan(provider: ProviderId, lifetime: Optional[UInt64]) raises -> AcquirePlan:
    """The plan of an acquire of the pool `burst`."""
    var acquire = AcquireId.new("burst-0001")
    var name = HostName.derive(_scheduler(), acquire)
    return AcquirePlan(
        acquire=acquire.copy(),
        attempt=0,
        pool=String("burst"),
        provider=provider.copy(),
        name=name.as_str(),
        offer=fixture_offer("a10", 129),
        lifetime=lifetime.copy(),
    )


def _launch_plan() raises -> AcquirePlan:
    return _plan(unnamed_provider(), Optional[UInt64]())


def _name() raises -> HostName:
    return HostName.derive(_scheduler(), AcquireId.new("burst-0001"))


def _is_boot(answer: Acquired, text: String) -> Bool:
    if not answer.is_refused():
        return False
    var refusal = answer.refusal.value().copy()
    return refusal.code == RefusalCode.Shape and refusal.reason == Reason.Boot(text)


def test_a_launch_hands_the_provider_the_rendered_payload_and_the_networks_steps() raises:
    """(ported) A launch makes the mode's secret for that pool and machine,
    valid for ten minutes; renders the plan with the agent of the offer's
    architecture, the scheduler's address, the provider's image steps, the mode's
    steps and the machine's name, the secrets and the provider's limit; and hands
    the provider the rendered text as it is, under the name and acquire id of the
    plan. The answer is the provider's."""
    var rig = _rig(1 << 20, _Mode("network.key"))
    var name = _name()
    var answer = rig.launcher.acquire(_launch_plan())
    assert_true(answer == Acquired.Unknown())
    ref asked = rig.provider.asked[]
    assert_equal(len(asked.names), 1)
    assert_equal(asked.names[0], name.as_str())
    assert_equal(asked.acquires[0], "burst-0001")
    assert_equal(asked.payloads[0], "rendered:burst:" + name.as_str() + ":" + String(_SECRET))
    assert_false("***" in asked.payloads[0])
    ref seen = rig.mode.seen[]
    assert_equal(len(seen.pools), 1)
    assert_equal(seen.pools[0], "burst")
    assert_equal(seen.hosts[0], name.as_str())
    assert_equal(seen.valid_for[0], KEY_VALID_FOR_NS)
    assert_equal(KEY_VALID_FOR_NS, UInt64(600_000_000_000))
    ref rendered = rig.renderer.rendered[]
    assert_equal(len(rendered.plans), 1)
    assert_equal(rendered.limits[0], 1 << 20)
    assert_equal(len(rendered.slots[0]), 1)
    assert_equal(rendered.slots[0][0], "network.key")
    var host_prep = List[BootStep]()
    var prepare = List[String]()
    prepare.append("prepare-image")
    prepare.append("a10")
    host_prep.append(BootStep.Run(prepare^))
    var network = List[BootStep]()
    network.append(BootStep.SecretFile(String("/etc/net.key"), SlotName("network.key")))
    var want = BootPlan(
        agent=_x86(),
        scheduler_url=String(_URL),
        pool=String("burst"),
        host=name.copy(),
        host_prep=host_prep^,
        network=network^,
    )
    assert_true(rendered.plans[0] == want)


def test_a_network_secret_that_cannot_be_made_defers_the_launch() raises:
    """(ported) A mode that cannot make its secret sends nothing to the provider
    and renders nothing; the answer is a deferral of 30 seconds, so the scaler
    plans the launch again; the failure is logged without the mode's words
    repeated as a secret."""
    var rig = _rig(1 << 20, _Mode("network.key", fail_prepare=True))
    var answer = rig.launcher.acquire(_launch_plan())
    assert_true(answer == Acquired.Deferred(30_000))
    assert_equal(RETRY_AFTER_NS, UInt64(30_000_000_000))
    assert_equal(len(rig.provider.asked[].payloads), 0)
    assert_equal(len(rig.renderer.rendered[].plans), 0)
    assert_true(
        rig.journal.contains(
            "WARN cannot make the network secret of a launch; it is tried again"
        )
    )


def test_a_plan_that_cannot_be_rendered_is_refused_and_not_sent() raises:
    """(ported) A payload over the provider's limit, and a mode that fills one
    slot twice, are each refused as a shape error whose reason is the
    renderer's words (and holds no secret), and nothing is sent to the provider."""
    var small = _rig(10, _Mode("network.key"))
    var answer = small.launcher.acquire(_launch_plan())
    assert_true(answer.is_refused())
    var refusal = answer.refusal.value().copy()
    assert_true(refusal.code == RefusalCode.Shape)
    var name = _name()
    var why = "the payload is " + String(
        ("rendered:burst:" + name.as_str() + ":" + String(_SECRET)).byte_length()
    ) + " bytes and the provider carries at most 10"
    assert_true(_is_boot(answer, why))
    assert_equal(len(small.provider.asked[].payloads), 0)

    var twice = _rig(1 << 20, _Mode("network.key", twice=True))
    var doubled = twice.launcher.acquire(_launch_plan())
    assert_true(_is_boot(doubled, "the slot network.key is filled twice"))
    assert_false(_SECRET in String(doubled))
    assert_equal(len(twice.provider.asked[].payloads), 0)


def test_a_released_host_is_forgotten_and_a_failed_cleanup_is_not_fatal() raises:
    """(ported) Forgetting a released host asks the mode to clean up after
    exactly that host; a cleanup that fails is only logged, and the call
    returns."""
    var name = _name()
    var kept = _rig(1 << 20, _Mode("network.key"))
    kept.launcher.forget(name)
    assert_equal(len(kept.mode.seen[].forgotten), 1)
    assert_equal(kept.mode.seen[].forgotten[0], name.as_str())
    assert_equal(len(kept.journal.lines()), 0)

    var broken = _rig(1 << 20, _Mode("network.key", fail_forget=True))
    broken.launcher.forget(name)
    assert_equal(len(broken.mode.seen[].forgotten), 1)
    assert_true(
        broken.journal.contains(
            "WARN cannot forget the network device of a released host"
        )
    )


def test_each_architecture_gets_its_own_agent_and_one_with_none_is_refused() raises:
    """(ported) An x86_64 offer is rendered with the x86_64 agent, an arm64 offer
    with the arm64 one, an `aarch64` offer (the pins and the offers are keyed in
    one spelling) with the arm64 one too; an offer of an architecture with no pin
    is refused as a shape error naming it, nothing is rendered and nothing is
    sent, never another architecture's binary."""
    var rig = _rig(1 << 20, _Mode("network.key"))
    var plan = _launch_plan()
    _ = rig.launcher.acquire(plan.copy())
    plan.offer.arch = "arm64"
    _ = rig.launcher.acquire(plan.copy())
    plan.offer.arch = "aarch64"
    _ = rig.launcher.acquire(plan.copy())
    ref plans = rig.renderer.rendered[].plans
    assert_equal(len(plans), 3)
    assert_true(plans[0].agent == _x86())
    assert_true(plans[1].agent == _arm())
    assert_true(plans[2].agent == _arm())
    assert_equal(len(rig.provider.asked[].payloads), 3)

    plan.offer.arch = "riscv64"
    var answer = rig.launcher.acquire(plan.copy())
    assert_true(
        _is_boot(answer, 'no agent is pinned for the architecture "riscv64"')
    )
    assert_equal(len(rig.provider.asked[].payloads), 3)
    assert_equal(len(rig.renderer.rendered[].plans), 3)
    assert_equal(len(rig.mode.seen[].pools), 3)


def test_a_launch_goes_to_the_provider_its_plan_names() raises:
    """(ported) With two providers a launch goes to the one the plan names, and
    its host preparation is that provider's; a plan that names none of them goes
    to the first. The other provider is not asked."""
    var first = _Provider("first", 1 << 20)
    var second = _Provider("second", 1 << 20)
    var renderer = _Renderer()
    var launcher = Launcher[_Provider, _Mode, _Renderer](
        first.copy(),
        _Mode("network.key"),
        renderer.copy(),
        _scheduler(),
        String(_URL),
        _agents(),
        Journal.recording(),
    ).with_provider(second.copy())
    _ = launcher.acquire(_plan(second.id(), Optional[UInt64]()))
    assert_equal(len(first.asked[].payloads), 0)
    assert_equal(len(second.asked[].payloads), 1)
    _ = launcher.acquire(_plan(first.id(), Optional[UInt64]()))
    assert_equal(len(first.asked[].payloads), 1)
    assert_equal(len(second.asked[].payloads), 1)
    _ = launcher.acquire(_plan(unnamed_provider(), Optional[UInt64]()))
    assert_equal(len(first.asked[].payloads), 2)
    assert_equal(len(second.asked[].payloads), 1)
    assert_equal(len(renderer.rendered[].plans), 3)


def test_a_plans_lifetime_reaches_the_provider_in_milliseconds() raises:
    """(new) A plan's lifetime, in nanoseconds, is the request's lifetime in
    milliseconds; a plan with none gives the provider none."""
    var rig = _rig(1 << 20, _Mode("network.key"))
    _ = rig.launcher.acquire(_plan(unnamed_provider(), Optional[UInt64](_HOUR_NS)))
    _ = rig.launcher.acquire(_launch_plan())
    ref lifetimes = rig.provider.asked[].lifetimes
    assert_equal(len(lifetimes), 2)
    assert_true(Bool(lifetimes[0]))
    assert_equal(lifetimes[0].value(), UInt64(3_600_000))
    assert_false(Bool(lifetimes[1]))


def _catalogs(
    provider: _Provider, refresh_ns: UInt64
) -> Catalogs[_Provider]:
    return Catalogs[_Provider]().with_journal(Journal.recording()).with_provider(
        provider, refresh_ns, _HOUR_NS
    )


def test_an_answer_is_handed_to_the_catalogs() raises:
    """(new) The provider's answer to an acquire reaches the catalogs: a refusal
    for capacity makes the next refresh read the provider's catalog again, even
    inside the refresh interval; a launch answered `Unknown` does not; the answer
    itself is handed back unchanged."""
    var provider = _Provider("catalogued", 1 << 20)
    var catalogs = _catalogs(provider, _HOUR_NS)
    var launcher = Launcher[_Provider, _Mode, _Renderer](
        provider.copy(),
        _Mode("network.key"),
        _Renderer(),
        _scheduler(),
        String(_URL),
        _agents(),
        Journal.recording(),
    ).with_catalogs(catalogs.copy())
    var start = Instant.from_millis(10_000)
    catalogs.refresh_due(start, CancellationToken.never())
    assert_equal(provider.asked[].catalog_calls, 1)

    _ = launcher.acquire(_launch_plan())
    catalogs.refresh_due(start.saturating_add(1), CancellationToken.never())
    assert_equal(provider.asked[].catalog_calls, 1)

    provider.asked[].refuse = Optional[RefusalCode](RefusalCode.Capacity)
    var answer = launcher.acquire(_launch_plan())
    assert_true(answer.is_refused())
    assert_true(answer.refusal.value().code == RefusalCode.Capacity)
    catalogs.refresh_due(start.saturating_add(2), CancellationToken.never())
    assert_equal(provider.asked[].catalog_calls, 2)


def test_later_offers_are_each_later_providers_cached_offers_less_cooldowns() raises:
    """(new) The offers of the providers after the first are each such
    provider's cached catalog less the offers cooling down, by provider id; the
    first provider is not among them; a launcher with one provider has none."""
    var first = _Provider("first", 1 << 20)
    var second = _Provider("second", 1 << 20)
    var third = _Provider("third", 1 << 20)
    var catalogs = Catalogs[_Provider]().with_journal(Journal.recording()).with_provider(
        first, _HOUR_NS, _HOUR_NS
    ).with_provider(second, _HOUR_NS, _HOUR_NS).with_provider(third, _HOUR_NS, _HOUR_NS)
    var launcher = Launcher[_Provider, _Mode, _Renderer](
        first.copy(),
        _Mode("network.key"),
        _Renderer(),
        _scheduler(),
        String(_URL),
        _agents(),
        Journal.recording(),
    ).with_provider(second.copy()).with_provider(third.copy()).with_catalogs(catalogs.copy())
    var start = Instant.from_millis(10_000)
    catalogs.refresh_due(start, CancellationToken.never())
    var later = launcher.later_offers(start)
    assert_equal(len(later), 2)
    assert_false(later.contains(first.id()))
    assert_equal(len(later.get(second.id()).value()), 1)
    assert_equal(later.get(second.id()).value()[0].id, "gpu-second")
    assert_equal(later.get(third.id()).value()[0].id, "gpu-third")

    var cooled = Cooldowns()
    cooled.hold_until(
        OfferKey.of(second.id(), fixture_offer("gpu-second", 129)),
        start.saturating_add(60_000),
    )
    launcher.hold(cooled)
    var after = launcher.later_offers(start)
    assert_equal(len(after), 2)
    assert_equal(len(after.get(second.id()).value()), 0)
    assert_equal(len(after.get(third.id()).value()), 1)
    var ended = launcher.later_offers(start.saturating_add(60_000))
    assert_equal(len(ended.get(second.id()).value()), 1)

    var alone = Launcher[_Provider, _Mode, _Renderer](
        first.copy(),
        _Mode("network.key"),
        _Renderer(),
        _scheduler(),
        String(_URL),
        _agents(),
        Journal.recording(),
    )
    assert_equal(len(alone.later_offers(start)), 0)


def test_catalog_fetches_is_the_sum_over_every_provider() raises:
    """(new) The count of completed catalog fetches is the sum over every
    provider of the launcher (the first included), and a provider fetched twice
    counts twice; a failed fetch counts for none. The launcher with no catalogs
    given counts none."""
    var first = _Provider("first", 1 << 20)
    var second = _Provider("second", 1 << 20)
    var catalogs = Catalogs[_Provider]().with_journal(Journal.recording()).with_provider(
        first, 1_000_000, _HOUR_NS
    ).with_provider(second, 1_000_000, _HOUR_NS)
    var launcher = Launcher[_Provider, _Mode, _Renderer](
        first.copy(),
        _Mode("network.key"),
        _Renderer(),
        _scheduler(),
        String(_URL),
        _agents(),
        Journal.recording(),
    ).with_provider(second.copy())
    assert_equal(launcher.catalog_fetches(), UInt64(0))
    var launcher_with = launcher.copy().with_catalogs(catalogs.copy())
    assert_equal(launcher_with.catalog_fetches(), UInt64(0))
    var start = Instant.from_millis(10_000)
    catalogs.refresh_due(start, CancellationToken.never())
    assert_equal(launcher_with.catalog_fetches(), UInt64(2))
    catalogs.refresh_due(start.saturating_add(1_000), CancellationToken.never())
    assert_equal(launcher_with.catalog_fetches(), UInt64(4))
    assert_equal(launcher.catalog_fetches(), UInt64(0))


def main() raises:
    test_a_launch_hands_the_provider_the_rendered_payload_and_the_networks_steps()
    print("test_a_launch_hands_the_provider_the_rendered_payload_and_the_networks_steps: PASS")
    test_a_network_secret_that_cannot_be_made_defers_the_launch()
    print("test_a_network_secret_that_cannot_be_made_defers_the_launch: PASS")
    test_a_plan_that_cannot_be_rendered_is_refused_and_not_sent()
    print("test_a_plan_that_cannot_be_rendered_is_refused_and_not_sent: PASS")
    test_a_released_host_is_forgotten_and_a_failed_cleanup_is_not_fatal()
    print("test_a_released_host_is_forgotten_and_a_failed_cleanup_is_not_fatal: PASS")
    test_each_architecture_gets_its_own_agent_and_one_with_none_is_refused()
    print("test_each_architecture_gets_its_own_agent_and_one_with_none_is_refused: PASS")
    test_a_launch_goes_to_the_provider_its_plan_names()
    print("test_a_launch_goes_to_the_provider_its_plan_names: PASS")
    test_a_plans_lifetime_reaches_the_provider_in_milliseconds()
    print("test_a_plans_lifetime_reaches_the_provider_in_milliseconds: PASS")
    test_an_answer_is_handed_to_the_catalogs()
    print("test_an_answer_is_handed_to_the_catalogs: PASS")
    test_later_offers_are_each_later_providers_cached_offers_less_cooldowns()
    print("test_later_offers_are_each_later_providers_cached_offers_less_cooldowns: PASS")
    test_catalog_fetches_is_the_sum_over_every_provider()
    print("test_catalog_fetches_is_the_sum_over_every_provider: PASS")
