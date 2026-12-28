# =============================================================================
# acquire.mojo: pass 2 of the placement walk (design 5.6, step 5): which
# machine provider is asked to launch a machine for a job, and for which of
# its offers.
#
# The port of crates/js-sched/src/acquire.rs.
#
# `pick` answers that question and nothing else. Before asking it, the caller
# has established that nothing can serve the job now: no free capable host in
# any machine provider of the pool, and no machine already booting that can
# serve it. `needs_acquire` is that gate, kept apart from `pick`: `pick` does
# not check either.
#
# Everything comes in as values (`AcquireInput`, one `ProviderView` per
# machine provider, in the pool's order). It reads no clock, calls no provider
# and records nothing; failing over on a refusal, retrying and the queue wait
# are the caller's (`failover`).
#
# Differences from the Rust code:
# - Rust borrows the demand, the allowed types, the providers, their purchase
#   orders and their offers; here each view owns copies of them.
# - `pick` answers a `Picked` (the decision and the skips) where Rust answers
#   a tuple, and `Offer.fit` raises the `Dimension` Rust returns as an error.
# - `AcquireDecision.Acquire` holds its offer directly: Rust boxes it only to
#   keep the enum small.
# - The enum `Waiting` keeps the name of the Rust `js_sched::acquire::Waiting`;
#   import it as `from js_sched.acquire import Waiting as AcquireWaiting` where
#   another `Waiting` is in scope.
# - `needs_acquire` takes `UInt`s, as Rust takes `usize`s.
# =============================================================================

from js_elastic import Demand, Offer, Purchase
from js_types import ProviderId


def needs_acquire(free_capable_hosts: UInt, booting_machines_that_fit: UInt) -> Bool:
    """Whether pass 2 runs for a job (design 5.6, step 5, first sentence): only
    when no free capable host exists in any machine provider of the pool and no
    machine on its way can serve the job.

    `free_capable_hosts` counts the free hosts of every provider that fit the
    job, not those of one provider. `booting_machines_that_fit` counts the
    machines on their way whose offer, the one each was acquired for, fits the
    job (`Offer.fit`); a booting machine whose offer does not fit is not
    counted, and does not hold the job back. One of either is enough to serve
    the job without a new machine."""
    # A saturating sum is zero only when both are.
    return free_capable_hosts == 0 and booting_machines_that_fit == 0


struct ProviderView(Copyable, Movable):
    """One machine provider of the pool, as pass 2 sees it."""

    # The provider.
    var id: ProviderId
    # Whether it may launch for the pool. No configuration key sets this yet; a
    # caller gives True for every declared machine provider.
    var enabled: Bool
    # Whether its boot-failure cool-down for this pool is running.
    var cooling_down: Bool
    # Whether the pool's failure brake is tripped for it.
    var braked: Bool
    # Its share of the pool: the most machines it may hold for the pool. None:
    # no share of its own, only the pool's total.
    var max_machines: Optional[UInt32]
    # The machines it holds for the pool, counted as `AcquireInput.machines`
    # counts.
    var machines: UInt32
    # Its configured `purchase` order, first preferred.
    var purchase: List[Purchase]
    # Its catalog, without the offers in an offer cool-down.
    var offers: List[Offer]

    def __init__(
        out self,
        var id: ProviderId,
        var offers: List[Offer],
        *,
        enabled: Bool = True,
        cooling_down: Bool = False,
        braked: Bool = False,
        max_machines: Optional[UInt32] = None,
        machines: UInt32 = 0,
        var purchase: List[Purchase] = List[Purchase](),
    ):
        """A view of `id` with `offers`; by default enabled, not cooling down,
        not braked, holding no machine, with no share of its own and no
        purchase order."""
        self.id = id^
        self.enabled = enabled
        self.cooling_down = cooling_down
        self.braked = braked
        self.max_machines = max_machines
        self.machines = machines
        self.purchase = purchase^
        self.offers = offers^


struct AcquireInput(Copyable, Movable):
    """What pass 2 is asked about one job."""

    # What the job needs of a host, as `Offer.fit` takes it.
    var demand: Demand
    # The instance types (offer ids) the pool may launch. None: any.
    var allowed_instance_types: Optional[List[String]]
    # The highest price per hour, in cents, the pool may launch at; an offer at
    # exactly this price is inside. None: any price.
    var max_price_cents_per_hour: Optional[UInt64]
    # The most machines the pool may hold, over every provider. None: no pool
    # total.
    var max_machines: Optional[UInt32]
    # The machines the pool holds, in every state and of every provider,
    # in-flight acquires and tainted hosts included.
    var machines: UInt32
    # The pool's machine providers, first to last.
    var providers: List[ProviderView]

    def __init__(
        out self,
        var demand: Demand,
        var providers: List[ProviderView],
        *,
        var allowed_instance_types: Optional[List[String]] = None,
        max_price_cents_per_hour: Optional[UInt64] = None,
        max_machines: Optional[UInt32] = None,
        machines: UInt32 = 0,
    ):
        """The input for `demand` over `providers`; by default with no allowed
        types, no price limit, no pool limit and no machine held."""
        self.demand = demand^
        self.allowed_instance_types = allowed_instance_types^
        self.max_price_cents_per_hour = max_price_cents_per_hour
        self.max_machines = max_machines
        self.machines = machines
        self.providers = providers^


struct Waiting(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why pass 2 acquires nothing now. Written as its variant name."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # Every provider was passed over or had no usable offer.
    comptime NoOffer = Waiting(_v=0)
    # The pool holds its `max_machines`.
    comptime PoolFull = Waiting(_v=1)
    # Some offer would serve the job but has no price, or a price of zero, and
    # so is never taken.
    comptime Unpriced = Waiting(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("NoOffer")
        elif self._v == 1:
            writer.write("PoolFull")
        else:
            writer.write("Unpriced")


struct SkipReason(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why pass 2 passed a provider over. Written as its variant name."""

    var _v: UInt8

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    # It is not enabled.
    comptime Disabled = SkipReason(_v=0)
    # Its boot-failure cool-down is running.
    comptime CoolingDown = SkipReason(_v=1)
    # The pool's failure brake is tripped for it.
    comptime Braked = SkipReason(_v=2)
    # It holds as many machines as its share allows.
    comptime OverShare = SkipReason(_v=3)
    # None of its offers is available, fits the job, is inside the pool's
    # limits and has a price.
    comptime NoUsableOffer = SkipReason(_v=4)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Disabled")
        elif self._v == 1:
            writer.write("CoolingDown")
        elif self._v == 2:
            writer.write("Braked")
        elif self._v == 3:
            writer.write("OverShare")
        else:
            writer.write("NoUsableOffer")


@fieldwise_init
struct Skip(Copyable, Movable, Equatable, Writable):
    """A provider that pass 2 passed over, and why."""

    # The provider.
    var provider: ProviderId
    # Why it was passed over.
    var why: SkipReason

    def __eq__(self, other: Self) -> Bool:
        return self.provider == other.provider and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Skip { provider: x, why: Braked }`."""
        writer.write(
            "Skip { provider: ", self.provider, ", why: ", self.why, " }"
        )


struct AcquireDecision(Copyable, Movable, Equatable, Writable):
    """What pass 2 decided for the job: `Acquire(provider, offer)`, or
    `Wait(waiting)`. Build one with the static method of its variant; `provider`
    and `offer` are meaningful for `Acquire`, `waiting` for `Wait`."""

    var _tag: UInt8
    # The provider to ask, for `Acquire`.
    var provider: Optional[ProviderId]
    # The offer to acquire, as its catalog gave it, for `Acquire`.
    var offer: Optional[Offer]
    # Why nothing is acquired, for `Wait`.
    var waiting: Waiting

    def __init__(
        out self,
        *,
        _tag: UInt8,
        var provider: Optional[ProviderId],
        var offer: Optional[Offer],
        waiting: Waiting,
    ):
        self._tag = _tag
        self.provider = provider^
        self.offer = offer^
        self.waiting = waiting

    @staticmethod
    def Acquire(var provider: ProviderId, var offer: Offer) -> Self:
        """Ask `provider` for one machine of `offer`."""
        return Self(
            _tag=0,
            provider=Optional[ProviderId](provider^),
            offer=Optional[Offer](offer^),
            waiting=Waiting.NoOffer,
        )

    @staticmethod
    def Wait(waiting: Waiting) -> Self:
        """Acquire nothing now; the job stays queued."""
        return Self(
            _tag=1,
            provider=Optional[ProviderId](),
            offer=Optional[Offer](),
            waiting=waiting,
        )

    def is_acquire(self) -> Bool:
        """Whether this is `Acquire`."""
        return self._tag == 0

    def is_wait(self) -> Bool:
        """Whether this is `Wait`."""
        return self._tag == 1

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 1:
            return self.waiting == other.waiting
        return (
            self.provider.value() == other.provider.value()
            and self.offer.value() == other.offer.value()
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Acquire { provider: p, offer: Offer { .. } }` or
        `Wait(NoOffer)`."""
        if self._tag == 0:
            writer.write(
                "Acquire { provider: ",
                self.provider.value(),
                ", offer: ",
                self.offer.value(),
                " }",
            )
        else:
            writer.write("Wait(", self.waiting, ")")


@fieldwise_init
struct Picked(Copyable, Movable):
    """What `pick` answers: the decision, with the providers it passed over on
    the way, in provider order."""

    # What pass 2 decided.
    var decision: AcquireDecision
    # The providers it passed over, and why.
    var skips: List[Skip]


@fieldwise_init
struct _Rank(Copyable, Movable):
    """How an offer ranks against the others of its provider: the smallest is
    picked. The fields are compared in their order."""

    # The price per hour.
    var price: UInt64
    # The number of accelerators.
    var accelerators: UInt32
    # The CPU beyond the demand's.
    var spare_cpu_millis: UInt64
    # The memory beyond the demand's.
    var spare_memory_bytes: UInt64
    # The position of its purchase option in the provider's `purchase` order;
    # the length of the order when it has none or one not listed.
    var purchase: Int
    # The offer id.
    var id: String
    # The zone.
    var zone: Optional[String]


def _cmp[T: Comparable & Copyable & Movable & Deinitable](a: T, b: T) -> Int:
    """-1, 0 or 1 as `a` is before, equal to or after `b`."""
    if a < b:
        return -1
    if b < a:
        return 1
    return 0


def _cmp_zone(a: Optional[String], b: Optional[String]) -> Int:
    """Zones in order, None first."""
    if not a and not b:
        return 0
    if not a:
        return -1
    if not b:
        return 1
    return _cmp(a.value(), b.value())


def _compare(a: _Rank, b: _Rank) -> Int:
    """-1, 0 or 1 as `a` ranks before, with or after `b`."""
    var order = _cmp(a.price, b.price)
    if order != 0:
        return order
    order = _cmp(a.accelerators, b.accelerators)
    if order != 0:
        return order
    order = _cmp(a.spare_cpu_millis, b.spare_cpu_millis)
    if order != 0:
        return order
    order = _cmp(a.spare_memory_bytes, b.spare_memory_bytes)
    if order != 0:
        return order
    order = _cmp(a.purchase, b.purchase)
    if order != 0:
        return order
    order = _cmp(a.id, b.id)
    if order != 0:
        return order
    return _cmp_zone(a.zone, b.zone)


def _saturating_sub(a: UInt64, b: UInt64) -> UInt64:
    if a > b:
        return a - b
    return 0


def _barred(provider: ProviderView) -> Optional[SkipReason]:
    """Why `provider` may not launch at all now, in the order of the walk, or
    None."""
    if not provider.enabled:
        return Optional[SkipReason](SkipReason.Disabled)
    if provider.cooling_down:
        return Optional[SkipReason](SkipReason.CoolingDown)
    if provider.braked:
        return Optional[SkipReason](SkipReason.Braked)
    return Optional[SkipReason]()


def _serves(input: AcquireInput, offer: Offer) -> Bool:
    """Whether `offer` would serve the job but for its price: available,
    fitting the demand, and of an allowed instance type."""
    if input.allowed_instance_types:
        var found = False
        for allowed in input.allowed_instance_types.value():
            if allowed == offer.id:
                found = True
        if not found:
            return False
    if not offer.available:
        return False
    try:
        offer.fit(input.demand)
    except miss:
        return False
    return True


def _price(offer: Offer) -> Optional[UInt64]:
    """The price of `offer` per hour, or None when it has none or a price of
    zero: a price of zero is no price."""
    if offer.price_cents_per_hour:
        if offer.price_cents_per_hour.value() > 0:
            return offer.price_cents_per_hour
    return Optional[UInt64]()


def _rank(
    demand: Demand, purchase: List[Purchase], price: UInt64, offer: Offer
) -> _Rank:
    """How `offer`, at `price`, ranks for `demand` under the provider's
    `purchase` order."""
    var accelerators = UInt32(0)
    if offer.accelerator:
        accelerators = offer.accelerator.value().count
    var position = len(purchase)
    if offer.purchase:
        for i in range(len(purchase)):
            if purchase[i] == offer.purchase.value():
                position = i
                break
    return _Rank(
        price,
        accelerators,
        _saturating_sub(offer.cpu_millis, demand.resources.cpu_millis()),
        _saturating_sub(offer.memory_bytes, demand.resources.memory_bytes()),
        position,
        offer.id.copy(),
        offer.zone.copy(),
    )


def pick(input: AcquireInput) -> Picked:
    """The provider and offer pass 2 acquires from for the job, or why it
    acquires nothing, with the providers it passed over on the way, in provider
    order.

    The policy is the design's (5.6, step 5): walk the machine providers in
    order. For each, take the offers from its catalog that satisfy the job, are
    inside the pool's limits and are available. The first provider that has
    any, is enabled, not cooling down, not braked, and fits under its share of
    `max_machines` and the pool's, gets one acquire for the demand, for the
    offer picked by policy: provider order first, then price per hour, then
    the fewest accelerators, then the least spare CPU and memory, then the
    purchase order of the provider (`purchase`), then the offer id, then the
    zone. An offer with no price is dropped. A provider with no usable offer is
    passed over and a later one is asked only then.

    For each provider in order: it is passed over when it is not enabled, then
    when it is cooling down, then when it is braked (`SkipReason.Disabled`,
    `CoolingDown`, `Braked`). When the pool holds its `max_machines`, the walk
    stops with `Waiting.PoolFull`; otherwise the provider is passed over when it
    holds its own share (`OverShare`). Its usable offers are those available,
    fitting the demand (`Offer.fit`, which compares canonical accelerator
    models, never their spelling), whose id is in `allowed_instance_types` when
    that is set, priced above zero, and priced at most
    `max_price_cents_per_hour` when that is set. The smallest usable offer is
    acquired; with none the provider is passed over (`NoUsableOffer`).

    When no provider gets the acquire, the answer is `Waiting.Unpriced` if an
    offer of a provider that reached the offers was available, fitting and of
    an allowed type but had no price or a price of zero, and `Waiting.NoOffer`
    otherwise."""
    var skips = List[Skip]()
    var unpriced = False
    for index in range(len(input.providers)):
        ref provider = input.providers[index]
        var barred = _barred(provider)
        if barred:
            skips.append(Skip(provider.id.copy(), barred.value()))
            continue
        if input.max_machines:
            if input.machines >= input.max_machines.value():
                return Picked(AcquireDecision.Wait(Waiting.PoolFull), skips^)
        if provider.max_machines:
            if provider.machines >= provider.max_machines.value():
                skips.append(Skip(provider.id.copy(), SkipReason.OverShare))
                continue
        var best = Optional[_Rank]()
        var best_at = -1
        for at in range(len(provider.offers)):
            ref offer = provider.offers[at]
            if not _serves(input, offer):
                continue
            var price = _price(offer)
            if not price:
                unpriced = True
                continue
            if input.max_price_cents_per_hour:
                if price.value() > input.max_price_cents_per_hour.value():
                    continue
            var rank = _rank(
                input.demand, provider.purchase, price.value(), offer
            )
            if not best or _compare(rank, best.value()) < 0:
                best = Optional[_Rank](rank^)
                best_at = at
        if best_at >= 0:
            return Picked(
                AcquireDecision.Acquire(
                    provider.id.copy(), provider.offers[best_at].copy()
                ),
                skips^,
            )
        skips.append(Skip(provider.id.copy(), SkipReason.NoUsableOffer))
    if unpriced:
        return Picked(AcquireDecision.Wait(Waiting.Unpriced), skips^)
    return Picked(AcquireDecision.Wait(Waiting.NoOffer), skips^)
