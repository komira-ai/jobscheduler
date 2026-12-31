# =============================================================================
# pick.mojo: pass 2 of placement for one pool (design 5.6, step 5).
#
# The port of crates/js-scaler/src/pick.rs. The scaler does not choose the
# provider or the offer a launch takes: it gives `js_sched.acquire.pick` the
# pool's machine providers in their order and stages the offer of the provider
# the answer names, or shows why there is none.
#
# The input holds one `ProviderView` per provider of the pool, first to last
# (`Settings.providers`): its offers (the first provider's are
# `PoolInput.offers`, each later one's are in `PoolInput.later_offers`; `walk`
# leaves out what the request's refusals rule out), less those outside its
# `provider_limits` (`allowed_instance_types`, `max_price_cents_per_hour`, which
# each provider has its own of), its share, and the machines the pool holds of
# it. A record that names no provider is the first's. Each view is enabled and
# neither cooling down nor braked. The scaler keeps the pool's cooldown and its
# brake and applies them itself: a cooling pool launches nothing before the
# answer is read, and a tripped pool still shows what it would launch. Passing
# them in too would hide those lines, and turn the `launchable` answer for a
# cooling pool from yes to no. The pool's total is `max_instances`, which the
# caps hold, so the input sets none. No configuration key gives a provider a
# `purchase` order yet, so a view has none and that tie of the pick does not
# separate two offers.
#
# Differences from Rust: Rust's `Result<(ProviderSettings, Offer),
# Option<Blocked>>` is the struct `Decided`; a `Duration` is `UInt64`
# nanoseconds, which `walk` turns into the milliseconds `AcquireMemory.next`
# takes.
# =============================================================================

from js_elastic import Demand, Instant, Offer
from js_sched.acquire import (
    AcquireInput,
    ProviderView,
    Skip,
    SkipReason,
    Waiting as AcquireWaiting,
    pick,
)
from js_sched.failover import AcquireMemory
from js_types import ProviderId, RequestId

from .input import PoolInput
from .millis import Millis, NS_PER_MS
from .record import Record
from .settings import Blocked, ProviderSettings


struct Decided(Copyable, Movable):
    """What pass 2 answered for a pool: the provider and offer it picked, or
    what the pool shows for there being none."""

    # The provider's settings, when pass 2 picked an offer.
    var provider: Optional[ProviderSettings]
    # The offer picked.
    var offer: Optional[Offer]
    # What the pool shows when nothing was picked: `Unpriced` when an offer
    # would serve but has no price, `MaxInstances` when a provider holds its
    # share, and nothing when no offer serves at all or the request waits for
    # its next attempt.
    var shown: Optional[Blocked]

    def __init__(
        out self,
        var provider: Optional[ProviderSettings],
        var offer: Optional[Offer],
        shown: Optional[Blocked],
    ):
        self.provider = provider^
        self.offer = offer^
        self.shown = shown

    def is_ok(self) -> Bool:
        """Whether pass 2 picked an offer."""
        return Bool(self.offer)


struct _Built(Movable):
    """The input of pass 2 for one launch, with the providers' settings in the
    order of its views."""

    var input: AcquireInput
    var providers: List[ProviderSettings]

    def __init__(out self, var input: AcquireInput, var providers: List[ProviderSettings]):
        self.input = input^
        self.providers = providers^


def _allowed(pool: PoolInput, provider: ProviderSettings) -> List[Offer]:
    """The offers of `provider` in `pool` that its `provider_limits` allow: an
    offer of a type it may not launch is left out, and so is one priced above
    its most. An offer with no price stays, so that the pick still tells a pool
    whose only serving offer is unpriced."""
    var out = List[Offer]()
    for offer in pool.offers_of(Optional[ProviderId](provider.provider.copy())):
        var typed = True
        if provider.allowed_instance_types:
            typed = False
            for each in provider.allowed_instance_types.value():
                if each == offer.id:
                    typed = True
        var priced = True
        if offer.price_cents_per_hour and provider.max_price_cents_per_hour:
            var cents = offer.price_cents_per_hour.value()
            if cents > 0:
                priced = cents <= provider.max_price_cents_per_hour.value()
        if typed and priced:
            out.append(offer.copy())
    return out^


def _count(n: Int) -> UInt32:
    # Compared as a number: `Int(UInt32.MAX)` reads as -1 here.
    if n > 4294967295:
        return UInt32.MAX
    return UInt32(n)


def _build(pool: PoolInput, demand: Demand, machines: List[Record]) -> _Built:
    """The pool's providers as pass 2 sees them, holding `machines` (the records
    and launches that count against the caps), and the input for a launch for
    `demand`."""
    var providers = pool.settings.providers()
    var views = List[ProviderView]()
    for at in range(len(providers)):
        var mine = 0
        for record in machines:
            var id = record.provider_id()
            if id:
                if id.value() == providers[at].provider:
                    mine += 1
            elif at == 0:
                mine += 1
        views.append(
            ProviderView(
                providers[at].provider.copy(),
                _allowed(pool, providers[at]),
                max_machines=providers[at].share,
                machines=_count(mine),
            )
        )
    return _Built(
        AcquireInput(demand.copy(), views^, machines=_count(len(machines))),
        providers^,
    )


def _chosen(providers: List[ProviderSettings], id: ProviderId) -> ProviderSettings:
    """The settings of `id`, which pass 2 picked among `providers`; the first's
    for an id that is none of them, which pass 2 never answers."""
    for each in providers:
        if each.provider == id:
            return each.copy()
    return providers[0].copy()


def _shown(waiting: AcquireWaiting, skips: List[Skip]) -> Optional[Blocked]:
    """What the pool shows when pass 2 acquires nothing. The input sets no pool
    total, so pass 2 never answers `Waiting.PoolFull`: a provider's share is the
    one count it holds the pool to."""
    if waiting == AcquireWaiting.Unpriced:
        return Optional[Blocked](Blocked.Unpriced)
    for skip in skips:
        if skip.why == SkipReason.OverShare:
            return Optional[Blocked](Blocked.MaxInstances)
    return Optional[Blocked]()


def decide(pool: PoolInput, demand: Demand, machines: List[Record]) -> Decided:
    """The provider and offer pass 2 picks for a launch for `demand` in `pool`,
    which holds `machines`, with nothing refused: the `launchable` answer. Not
    ok when it picks none, with what the pool shows for it: `Unpriced` when an
    offer would serve but has no price, `MaxInstances` when a provider holds its
    share, and nothing when no offer serves at all."""
    var built = _build(pool, demand, machines)
    var picked = pick(built.input)
    if picked.decision.is_acquire():
        return Decided(
            Optional[ProviderSettings](
                _chosen(built.providers, picked.decision.provider.value())
            ),
            picked.decision.offer.copy(),
            Optional[Blocked](),
        )
    return Decided(
        Optional[ProviderSettings](),
        Optional[Offer](),
        _shown(picked.decision.waiting, picked.skips),
    )


def walk(
    pool: PoolInput,
    request: RequestId,
    demand: Demand,
    machines: List[Record],
    mut memory: AcquireMemory,
    now: Millis,
) -> Decided:
    """The provider and offer pass 2 picks for `request`, for `demand`, at
    `now`, with the refusals `memory` holds (`AcquireMemory.next`): the offers
    declined for capacity in the request's attempt and the instance types passed
    over for quota are left out, the other zones of an offer refused for
    capacity come first, then the provider's other offers, then the next
    provider's; and a request whose every offer of every provider was refused
    waits the pool's `acquire_retry`, or until a catalog of the pool was fetched
    since the last step (`PoolInput.catalog_refreshed`). Not ok as `decide`; a
    request that waits for its next attempt shows nothing."""
    var instant = Instant.from_millis(now.as_millis())
    var built = _build(pool, demand, machines)
    var step = memory.next(
        request,
        built.input,
        instant,
        pool.settings.acquire_retry // NS_PER_MS,
        pool.catalog_refreshed,
    )
    if step.next.is_acquire():
        return Decided(
            Optional[ProviderSettings](
                _chosen(built.providers, step.next.provider.value())
            ),
            step.next.offer.copy(),
            Optional[Blocked](),
        )
    if step.next.is_wait():
        return Decided(
            Optional[ProviderSettings](),
            Optional[Offer](),
            _shown(step.next.waiting, step.skips),
        )
    return Decided(
        Optional[ProviderSettings](), Optional[Offer](), Optional[Blocked]()
    )
