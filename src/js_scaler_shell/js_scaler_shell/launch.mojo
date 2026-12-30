# =============================================================================
# launch.mojo: one launch: the boot plan of a machine, rendered with its secrets
# and handed to the provider the scaler picked for it among the pool's.
#
# The port of crates/js-lease-server/src/scaler/launch.rs. This is the only place
# that holds both a network mode and a provider; neither knows the other. The
# provider receives the payload and nothing else. It is also the one place the
# server receives a provider's answer to an acquire, so it hands each answer to
# the cache of the provider's catalog (`Catalogs.acquired`): a refusal for
# capacity or quota says the cached offers are out of date.
#
# What differs from the Rust crate: the boot payload is rendered by a
# `PayloadRenderer` the launcher is given (the bootstrap step implements it);
# the launcher is generic over one provider type, which is `AnyProvider` in the
# server; the log is a `Journal`.
# =============================================================================

from js_elastic import (
    AcquireRequest,
    Acquired,
    Artifact,
    BootPayload,
    BootPlan,
    CapacityProvider,
    Cooldowns,
    HostName,
    Instant,
    Offer,
    Reason,
    Refusal,
    RefusalCode,
    SchedulerId,
)
from js_network import LaunchCtx, NetworkMode, SlotSecret
from js_scaler import AcquirePlan, OrderedMap
from js_types import ProviderId, normalise_arch

from .catalogs import Catalogs
from .journal import Journal, debug_text

# How long the network mode's secret for one launch (a Tailscale key) stays valid.
comptime KEY_VALID_FOR_NS: UInt64 = 600_000_000_000

# How long a launch whose secret could not be made waits before the scaler tries
# again.
comptime RETRY_AFTER_NS: UInt64 = 30_000_000_000

comptime _NS_PER_MS: UInt64 = 1_000_000


struct BootError(Copyable, Movable, Writable):
    """Why a boot plan could not be rendered: a payload over the provider's
    limit, a slot filled twice. Written as its text, which holds no secret."""

    # The reason, in words.
    var text: String

    def __init__(out self, text: String):
        self.text = text.copy()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the text."""
        writer.write(self.text)


trait PayloadRenderer(Copyable, Movable, Deinitable):
    """Renders a boot plan and the secrets of its slots into the payload a
    machine boots with."""

    def payload(
        self, plan: BootPlan, secrets: List[SlotSecret], limit: Int
    ) raises BootError -> BootPayload:
        """The payload of `plan` with `secrets` in their slots, at most `limit`
        bytes. Raises when a slot is filled twice or the text is over the
        limit."""
        ...


struct Launcher[P: CapacityProvider, N: NetworkMode & Copyable & Deinitable, R: PayloadRenderer](
    Copyable, Movable
):
    """What a launch needs besides the scaler's decision: the pool's providers,
    its network mode and what the machine is told to dial and run. A copy shares
    the catalogs it was given."""

    # The pool's providers, first to last; never empty.
    var _providers: List[Self.P]
    var _mode: Self.N
    var _renderer: Self.R
    var _scheduler: SchedulerId
    var _scheduler_url: String
    var _agents: OrderedMap[String, Artifact]
    var _catalogs: Catalogs[Self.P]
    var _journal: Journal

    def __init__(
        out self,
        provider: Self.P,
        mode: Self.N,
        renderer: Self.R,
        scheduler: SchedulerId,
        scheduler_url: String,
        agents: OrderedMap[String, Artifact],
        journal: Journal,
    ):
        """A launcher for the machines of `scheduler`: each is told to download
        the entry of `agents` for its offer's architecture, to dial
        `scheduler_url`, and to join the network as `mode` says. Its provider's
        answers go to no catalog cache until `with_catalogs` gives it one."""
        self._providers = List[Self.P]()
        self._providers.append(provider.copy())
        self._mode = mode.copy()
        self._renderer = renderer.copy()
        self._scheduler = scheduler.copy()
        self._scheduler_url = scheduler_url.copy()
        self._agents = agents.copy()
        self._catalogs = Catalogs[Self.P]()
        self._journal = journal.copy()

    def with_provider(var self, provider: Self.P) -> Self:
        """This launcher, also launching with `provider`, after the providers it
        has: a launch goes to the provider its plan names."""
        self._providers.append(provider.copy())
        return self^

    def with_catalogs(var self, catalogs: Catalogs[Self.P]) -> Self:
        """This launcher, handing each answer its provider gives to an acquire
        to `catalogs`, which invalidates the provider's cached catalog on a
        refusal for capacity or quota."""
        self._catalogs = catalogs.copy()
        return self^

    def hold(self, cooled: Cooldowns):
        """Takes the offer cool-downs `cooled` into its catalogs."""
        self._catalogs.hold(cooled)

    def catalog_fetches(self) -> UInt64:
        """How many fetches of its providers' catalogs completed, every
        provider's together."""
        var sum: UInt64 = 0
        for ref each in self._providers:
            var count = self._catalogs.fetches(each.id())
            var room = UInt64.MAX - sum
            sum = UInt64.MAX if count > room else sum + count
        return sum

    def later_offers(self, now: Instant) -> OrderedMap[ProviderId, List[Offer]]:
        """The offers each of its providers after the first may launch at `now`,
        by provider: its cached catalog less the offers cooling down."""
        var later = OrderedMap[ProviderId, List[Offer]]()
        for i in range(1, len(self._providers)):
            var id = self._providers[i].id()
            later.insert(id.copy(), self._catalogs.offers_for_pass2(id, now))
        return later^

    def _provider_at(self, plan: AcquirePlan) -> Int:
        """The index of the provider `plan` names, or 0 when it names none of
        them: a scaler names only providers of its pool."""
        for i in range(len(self._providers)):
            if self._providers[i].id() == plan.provider:
                return i
        return 0

    def acquire(self, plan: AcquirePlan) -> Acquired:
        """Launches the machine `plan` describes.

        The network mode's secret is made now, the boot plan is rendered and the
        payload is handed to the provider as it is. If the mode cannot make its
        secret nothing is sent, and the answer is `Acquired.Deferred`: the scaler
        tries again later. A plan that cannot be rendered (a payload over the
        provider's limit, a slot twice) is a `RefusalCode.Shape` refusal, which
        nothing retries."""
        ref provider = self._providers[self._provider_at(plan)]
        var host = HostName.derive(self._scheduler, plan.acquire)
        # The pins are keyed by the architecture in the one spelling, an offer's own.
        var arch = normalise_arch(plan.offer.arch)
        var agent = self._agents.get(arch)
        if not agent:
            return Self._unpinned(arch)
        var launch = LaunchCtx(plan.pool.copy(), host.copy(), KEY_VALID_FOR_NS)
        try:
            var contribution = self._mode.prepare(launch)
            var boot = BootPlan(
                agent=agent.value().copy(),
                scheduler_url=self._scheduler_url.copy(),
                pool=plan.pool.copy(),
                host=host.copy(),
                host_prep=provider.host_prep(plan.offer),
                network=contribution.steps.copy(),
            )
            var limit = provider.payload_limit()
            try:
                var payload = self._renderer.payload(boot, contribution.secrets, limit)
                var answer = provider.acquire(
                    AcquireRequest(
                        acquire=plan.acquire.copy(),
                        pool=plan.pool.copy(),
                        name=host.copy(),
                        offer=plan.offer.copy(),
                        lifetime_ms=Self._millis(plan.lifetime),
                        labels=List[Tuple[String, String]](),
                        payload=payload^,
                    )
                )
                self._catalogs.acquired(provider.id(), answer)
                return answer^
            except rendering:
                return Acquired.Refused(
                    Refusal(code=RefusalCode.Shape, reason=Reason.Boot(String(rendering)))
                )
        except failed:
            self._journal.warn(
                "cannot make the network secret of a launch; it is tried again pool="
                + plan.pool
                + " err="
                + String(failed)
            )
            return Acquired.Deferred(RETRY_AFTER_NS // _NS_PER_MS)

    def forget(self, host: HostName):
        """Cleans up the network side of a released machine, if the mode has
        any. Best effort: a failure is logged and the release goes on."""
        try:
            self._mode.forget(host)
        except failed:
            self._journal.warn(
                "cannot forget the network device of a released host host="
                + host.as_str()
                + " err="
                + String(failed)
            )

    @staticmethod
    def _millis(lifetime_ns: Optional[UInt64]) -> Optional[UInt64]:
        """A lifetime in nanoseconds as milliseconds."""
        if not lifetime_ns:
            return Optional[UInt64]()
        return Optional[UInt64](lifetime_ns.value() // _NS_PER_MS)

    @staticmethod
    def _unpinned(arch: String) -> Acquired:
        """The refusal of a launch of an architecture the pool has no agent for:
        never another architecture's binary. Nothing retries it."""
        return Acquired.Refused(
            Refusal(
                code=RefusalCode.Shape,
                reason=Reason.Boot(
                    "no agent is pinned for the architecture " + debug_text(arch)
                ),
            )
        )
