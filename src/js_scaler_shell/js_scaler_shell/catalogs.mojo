# =============================================================================
# catalogs.mojo: the catalogs of the server's launching machine providers, as
# admission and the pick of an offer read them: from a cache that a refresh fills
# once per tick, never from a call to the provider for each question.
#
# The port of crates/js-lease-server/src/catalogs.rs. `Catalogs` holds, per
# provider id, the provider, its `CatalogCache` and how long a cool-down of one of
# its offers lasts, and one `Cooldowns` for every offer. Each cache is behind a
# lock taken only to read it or to record a fetch, never across a call to the
# provider, so a read (`view`, `offers_for_pass2`) answers at once while a fetch is
# in flight.
#
# - `refresh_due` fetches each catalog whose cache says a refresh is due, at the
#   server's tick: the tick spaces the fetches, so a cloud that keeps failing is
#   asked once per tick, and the first failure of an outage is logged once.
# - `acquired` invalidates a provider's cache when it refuses an acquire for
#   capacity or quota: its offers are out of date. They stay readable until the
#   fetch it makes due replaces them.
# - `fetches` counts the fetches that completed, so the scaler sees that a refresh
#   completed and asks again for a request every offer was refused for.
# - A catalog never fetched reads as unread, which admission counts as "may
#   offer"; a stale catalog is still the offers it holds. A restart starts with
#   every catalog never fetched, and with only the cool-downs the scaler's records
#   hold.
# - `cool_down` and `offers_for_pass2` are the cool-down and the view of the
#   catalog the pick of an offer reads. The records' cool-downs are handed to
#   `hold` when the scaler is built and after every write of them.
#
# Caches are keyed by `CapacityProvider.id`; a second provider with the same id
# takes the place of the first. The providers are fixed when the handle is built.
# A copy of `Catalogs` shares the caches and the cool-downs. A Mojo provider cannot
# panic, so a catalog call that raises is the only failed fetch.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from async_api.token import CancellationToken
from js_elastic import (
    Acquired,
    CapacityProvider,
    CatalogCache,
    Cooldowns,
    Fetched,
    Instant,
    Offer,
    OfferKey,
    ProviderError,
    Recorded,
    RefusalCode,
    block_on,
)
from js_types import ProviderId

from .journal import Journal

comptime _NS_PER_MS: UInt64 = 1_000_000


struct CatalogView(Copyable, Movable):
    """A provider's catalog as admission reads it: unread when none has been
    fetched (or the provider is not one of these), else the offers of the last one
    fetched."""

    # Whether no catalog has been fetched.
    var unread: Bool
    # The offers of the last catalog fetched, in its order; empty when unread.
    var offers: List[Offer]

    def __init__(out self, unread: Bool, var offers: List[Offer]):
        self.unread = unread
        self.offers = offers^


struct _Slot(Movable):
    """One provider's entry: its cache behind a lock, how long a cool-down of one
    of its offers lasts, and how many fetches of its catalog completed."""

    var id: ProviderId
    var mutex: SpinMutex
    var cache: CatalogCache
    var offer_cooldown_ms: UInt64
    var fetches: UInt64

    def __init__(out self, id: ProviderId, refresh_ms: UInt64, offer_cooldown_ms: UInt64):
        self.id = id.copy()
        self.mutex = SpinMutex()
        self.cache = CatalogCache(refresh_ms)
        self.offer_cooldown_ms = offer_cooldown_ms
        self.fetches = 0


struct _Shared(Movable):
    """What every handle on the catalogs shares: the entries, by provider id in
    ascending order, and the cool-downs of every offer."""

    var slots: List[_Slot]
    var cooldown_mutex: SpinMutex
    var cooldowns: Cooldowns

    def __init__(out self):
        self.slots = List[_Slot]()
        self.cooldown_mutex = SpinMutex()
        self.cooldowns = Cooldowns()

    def find(self, id: ProviderId) -> Int:
        """The index of the entry of `id`, or -1."""
        for i in range(len(self.slots)):
            if self.slots[i].id == id:
                return i
        return -1


struct CacheProbe(Copyable, Movable):
    """A way to ask whether the lock of one provider's cache is free, for a test
    of a provider that checks the lock is not held across its catalog call."""

    var _shared: ArcPointer[_Shared]

    def __init__(out self, shared: ArcPointer[_Shared]):
        self._shared = shared

    def is_free(self, provider: ProviderId) -> Bool:
        """Whether the cache of `provider` is not locked now; true for a provider
        that is not one of the catalogs'."""
        ref shared = self._shared[]
        var at = shared.find(provider)
        if at < 0:
            return True
        if shared.slots[at].mutex.try_lock():
            shared.slots[at].mutex.unlock()
            return True
        return False


struct Catalogs[P: CapacityProvider](Copyable, Movable):
    """The cached catalogs and the offer cool-downs of the server's launching
    machine providers. A copy shares the caches."""

    var _shared: ArcPointer[_Shared]
    var _providers: List[Self.P]
    var _journal: Journal

    def __init__(out self):
        """No provider."""
        self._shared = ArcPointer[_Shared](_Shared())
        self._providers = List[Self.P]()
        self._journal = Journal()

    def __init__(out self, *, copy: Self):
        """A handle on the same caches."""
        self._shared = copy._shared
        self._providers = copy._providers.copy()
        self._journal = copy._journal.copy()

    def with_journal(var self, journal: Journal) -> Self:
        """These catalogs, saying the first failure of an outage through
        `journal`."""
        self._journal = journal.copy()
        return self^

    def with_provider(
        var self, provider: Self.P, catalog_refresh_ns: UInt64, offer_cooldown_ns: UInt64
    ) -> Self:
        """These catalogs and that of `provider`, under its id, fetched again
        `catalog_refresh_ns` after each fetch that worked, whose offers cool down
        for `offer_cooldown_ns`. Nothing is fetched until the first `refresh_due`.
        A second provider with the same id takes the place of the first."""
        var id = provider.id()
        var slot = _Slot(id, catalog_refresh_ns // _NS_PER_MS, offer_cooldown_ns // _NS_PER_MS)
        ref shared = self._shared[]
        var at = shared.find(id)
        if at >= 0:
            shared.slots[at] = slot^
            self._providers[at] = provider.copy()
            return self^
        var place = len(shared.slots)
        for i in range(len(shared.slots)):
            if id < shared.slots[i].id:
                place = i
                break
        shared.slots.insert(place, slot^)
        self._providers.insert(place, provider.copy())
        return self^

    def probe(self) -> CacheProbe:
        """A probe of the locks of the caches."""
        return CacheProbe(self._shared)

    def cache_is_free(self, provider: ProviderId) -> Bool:
        """Whether the lock of `provider`'s cache is free now."""
        return self.probe().is_free(provider)

    def view(self, provider: ProviderId, now: Instant) -> CatalogView:
        """The catalog of `provider` as admission reads it at `now`: unread when
        none has been fetched (or the provider is not one of these), else the
        offers of the last one fetched, stale or not, cooling down or not (a
        cooled-down offer will cool off, so it still says the provider could
        serve). Calls no provider."""
        ref shared = self._shared[]
        var at = shared.find(provider)
        if at < 0:
            return CatalogView(True, List[Offer]())
        shared.slots[at].mutex.lock()
        var read = shared.slots[at].cache.read(now)
        shared.slots[at].mutex.unlock()
        if read.is_never():
            return CatalogView(True, List[Offer]())
        return CatalogView(False, read.offers.copy())

    def fetched(self, provider: ProviderId) -> Optional[Fetched]:
        """When the catalog of `provider` that is read now was fetched, and how
        many offers it holds; none when none has been fetched (or the provider is
        not one of these). A failed fetch moves neither. Calls no provider."""
        ref shared = self._shared[]
        var at = shared.find(provider)
        if at < 0:
            return Optional[Fetched]()
        shared.slots[at].mutex.lock()
        var out = shared.slots[at].cache.fetched()
        shared.slots[at].mutex.unlock()
        return out^

    def offers_for_pass2(self, provider: ProviderId, now: Instant) -> List[Offer]:
        """The offers of `provider` that pass 2 may pick from at `now`: those of
        the last catalog fetched, in its order, less each one cooling down. None
        when no catalog has been fetched. Calls no provider."""
        var shown = self.view(provider, now)
        var out = List[Offer]()
        if shown.unread:
            return out^
        ref shared = self._shared[]
        shared.cooldown_mutex.lock()
        for ref offer in shown.offers:
            if not shared.cooldowns.is_cooled_down(OfferKey.of(provider, offer), now):
                out.append(offer.copy())
        shared.cooldown_mutex.unlock()
        return out^

    def cool_down(self, key: OfferKey, now: Instant):
        """Cools the offer `key` down from `now` for its provider's
        `offer_cooldown`, and forgets the cool-downs that have ended. A key of a
        provider that is not one of these is not kept: none of its offers is ever
        read here."""
        ref shared = self._shared[]
        var at = shared.find(key.provider)
        if at < 0:
            return
        var length = shared.slots[at].offer_cooldown_ms
        shared.cooldown_mutex.lock()
        shared.cooldowns.forget_expired(now)
        shared.cooldowns.cool_down(key, now, length)
        shared.cooldown_mutex.unlock()

    def hold(self, cooled: Cooldowns):
        """Takes in the cool-downs `cooled`, each until its end (decided earlier
        and kept in the scaler's records); a key already cooling down keeps the
        later end. A key of a provider that is not one of these is kept and never
        read."""
        ref shared = self._shared[]
        shared.cooldown_mutex.lock()
        shared.cooldowns.merge(cooled)
        shared.cooldown_mutex.unlock()

    def fetches(self, provider: ProviderId) -> UInt64:
        """How many fetches of `provider`'s catalog have completed (a failed one
        is not counted); zero for a provider that is not one of these. Pass 2
        reads a change of the count as a completed catalog refresh."""
        ref shared = self._shared[]
        var at = shared.find(provider)
        if at < 0:
            return 0
        shared.slots[at].mutex.lock()
        var count = shared.slots[at].fetches
        shared.slots[at].mutex.unlock()
        return count

    def acquired(self, provider: ProviderId, answer: Acquired):
        """Takes in `provider`'s answer to an acquire: a refusal for capacity or
        quota invalidates its cache, so the next `refresh_due` fetches it, and the
        offers stay readable until then. Any other answer changes nothing."""
        if not answer.is_refused():
            return
        var code = answer.refusal.value().code
        if code != RefusalCode.Capacity and code != RefusalCode.Quota:
            return
        ref shared = self._shared[]
        var at = shared.find(provider)
        if at < 0:
            return
        shared.slots[at].mutex.lock()
        shared.slots[at].cache.invalidate()
        shared.slots[at].mutex.unlock()

    def refresh_due(self, now: Instant, cancel: CancellationToken):
        """Fetches, one after another, the catalog of each provider whose cache
        says a refresh is due at `now`, and records what came. The cache's lock is
        not held while the provider is called. A failure keeps the last good
        catalog and is fetched again at the next call; the first failure of an
        outage is logged as a warning, the ones after it are not. Called once per
        tick of the server before the scaler's own tick, so an acquire (and its
        invalidation) never runs while a fetch is in flight."""
        ref shared = self._shared[]
        for i in range(len(self._providers)):
            shared.slots[i].mutex.lock()
            var due = shared.slots[i].cache.refresh_due(now)
            shared.slots[i].mutex.unlock()
            if not due:
                continue
            var id = shared.slots[i].id.copy()
            try:
                var offers = block_on(self._providers[i].catalog(), cancel)
                shared.slots[i].mutex.lock()
                _ = shared.slots[i].cache.record(now, offers^)
                shared.slots[i].fetches += 1
                shared.slots[i].mutex.unlock()
            except failed:
                shared.slots[i].mutex.lock()
                var recorded = shared.slots[i].cache.record_error(now, failed)
                var error = shared.slots[i].cache.last_error()
                shared.slots[i].mutex.unlock()
                if recorded == Recorded.Failed(True):
                    self._journal.warn(
                        "cannot read the provider's catalog; the last one read stays in use"
                        " and the read is tried again at each tick provider="
                        + id.as_str()
                        + " error="
                        + error.value()
                    )
