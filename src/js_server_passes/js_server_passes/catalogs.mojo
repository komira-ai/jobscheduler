# =============================================================================
# catalogs.mojo: the catalogs of the server's launching machine providers, as
# admission reads them: from a cache that a refresh fills once per tick, never
# from a call to the provider for each question (design 5.6.1, "Catalog
# freshness").
#
# The port of the part of crates/js-lease-server/src/catalogs.rs that
# admission uses: `Catalogs` (`with`, `view`, `fetches`, `refresh_due`) and
# `Cached` (`new`, `catalogs`, `now`, `refresh`).
#
# `Catalogs` holds, per provider id, the provider, its `CatalogCache` and how
# many fetches of it completed. `Catalogs.view` answers at once from the cache
# and calls no provider; a catalog never fetched reads as `CatalogView.Unread`,
# which admission counts as "may offer", and a stale catalog is still the
# offers it holds. `refresh_due` fetches each catalog whose cache says a
# refresh is due, and the first failure of an outage is logged once.
#
# Differences from the Rust code:
# - Not ported (nothing in this package calls them; the scaler's records own the
#   cool-downs): `offer_cooldown` of `with`, `fetched`, `offers_for_pass2`,
#   `cool_down`, `hold` and `acquired`.
# - `with` is `with_provider` (`with` is a keyword). It answers the catalogs
#   with the provider added, and a second provider with the same id takes the
#   place of the first.
# - `refresh_due` is synchronous: it polls the provider's catalog future with
#   `block_on`. Rust runs the call on a task of its own so that a panic in it
#   is a failed fetch; Mojo has no panic to catch.
# - A duration is `UInt64` milliseconds in `with_provider`'s `catalog_refresh_ms`.
# - The warning goes to a `LogSink` the caller gives, and a copy of `Catalogs`
#   or `Cached` is the same catalogs.
# =============================================================================

from std.memory import ArcPointer

from async_api.token import CancellationToken
from clock import Clock
from js_elastic import CapacityProvider, CatalogCache, Instant, block_on
from js_jobs._log import LogField, LogLevel, LogSink
from js_sched.admission_ever import CatalogView
from js_types import ProviderId
from sync import SpinMutex

comptime _CANNOT_READ = "cannot read the provider's catalog; the last one read stays in use and the read is tried again at each tick"


struct _Entry[P: CapacityProvider](Movable):
    """One provider's entry."""

    var provider: Self.P
    var cache: CatalogCache
    var mutex: SpinMutex
    # How many fetches of its catalog have completed.
    var fetches: Int

    def __init__(out self, var provider: Self.P, var cache: CatalogCache):
        self.provider = provider^
        self.cache = cache^
        self.mutex = SpinMutex()
        self.fetches = 0


struct Catalogs[P: CapacityProvider](Copyable, Movable):
    """The cached catalogs of the server's launching machine providers. A copy
    is the same catalogs."""

    var _entries: List[ArcPointer[_Entry[Self.P]]]
    var _log: LogSink

    def __init__(out self, log: LogSink = LogSink()):
        """No provider; the warnings of `refresh_due` go to `log`."""
        self._entries = List[ArcPointer[_Entry[Self.P]]]()
        self._log = log.copy()

    def with_provider(var self, provider: Self.P, catalog_refresh_ms: UInt64) -> Self:
        """These catalogs and that of `provider`, under its id, fetched again
        `catalog_refresh_ms` after each fetch that worked. Nothing is fetched
        until the first `refresh_due`. A second provider with the same id takes
        the place of the first."""
        var id = provider.id()
        var entry = ArcPointer[_Entry[Self.P]](_Entry[Self.P](provider.copy(), CatalogCache(catalog_refresh_ms)))
        for i in range(len(self._entries)):
            if self._entries[i][].provider.id() == id:
                self._entries[i] = entry^
                return self^
        self._entries.append(entry^)
        return self^

    def view(self, provider: ProviderId, now: Instant) -> CatalogView:
        """The catalog of `provider` as admission reads it at `now`:
        `CatalogView.Unread` when none has been fetched (or the provider is not
        one of these), else the offers of the last one fetched, stale or not.
        Calls no provider."""
        for i in range(len(self._entries)):
            ref entry = self._entries[i][]
            if entry.provider.id() != provider:
                continue
            entry.mutex.lock()
            var read = entry.cache.read(now)
            entry.mutex.unlock()
            if read.is_never():
                return CatalogView.Unread()
            return CatalogView.Offers(read.offers.copy())
        return CatalogView.Unread()

    def fetches(self, provider: ProviderId) -> Int:
        """How many fetches of `provider`'s catalog have completed (a failed one
        is not counted); zero for a provider that is not one of these."""
        for i in range(len(self._entries)):
            ref entry = self._entries[i][]
            if entry.provider.id() == provider:
                return entry.fetches
        return 0

    def refresh_due(self, now: Instant):
        """Fetches, one after another, the catalog of each provider whose cache
        says a refresh is due at `now`, and records what came. A failure keeps
        the last good catalog and is fetched again at the next call; the first
        failure of an outage is logged as a warning, the ones after it are not."""
        for i in range(len(self._entries)):
            ref entry = self._entries[i][]
            entry.mutex.lock()
            var due = entry.cache.refresh_due(now)
            entry.mutex.unlock()
            if not due:
                continue
            try:
                var offers = block_on(entry.provider.catalog(), CancellationToken.never())
                entry.mutex.lock()
                _ = entry.cache.record(now, offers^)
                entry.fetches += 1
                entry.mutex.unlock()
            except error:
                entry.mutex.lock()
                var recorded = entry.cache.record_error(now, error^)
                entry.mutex.unlock()
                if recorded.first:
                    var fields = List[LogField]()
                    fields.append(LogField(String("provider"), String(entry.provider.id())))
                    fields.append(LogField(String("error"), entry.cache.last_error().or_else(String())))
                    self._log.say_fields(LogLevel.Warn, String(_CANNOT_READ), fields)


struct Cached[P: CapacityProvider, C: Clock](Copyable, Movable):
    """The server's catalogs with its clock, for the parts of the server that
    read them at the time of the clock: admission and the tick."""

    var _catalogs: Catalogs[Self.P]
    var _clock: ArcPointer[Self.C]

    def __init__(out self, var catalogs: Catalogs[Self.P], var clock: Self.C):
        """`catalogs`, read at the time of `clock`."""
        self._catalogs = catalogs^
        self._clock = ArcPointer[Self.C](clock^)

    def catalogs(self) -> Catalogs[Self.P]:
        """The catalogs (the same ones)."""
        return self._catalogs.copy()

    def now(self) -> Instant:
        """The clock's time as the catalogs take it, in milliseconds."""
        return Instant.from_millis(self._clock[].now_ns() // 1_000_000)

    def refresh(self):
        """`Catalogs.refresh_due` at the clock's time: the tick's call."""
        self._catalogs.refresh_due(self.now())
