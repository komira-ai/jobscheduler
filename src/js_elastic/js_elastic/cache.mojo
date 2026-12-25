# =============================================================================
# cache.mojo: what a scheduler remembers of a provider's catalog, and which
# offers it has cooled down: plain state that time is handed to.
#
# The port of `js_elastic::cache` (crates/js-elastic/src/cache.rs).
#
# `CatalogCache` holds the last catalog a provider returned whole, with when it
# came. Admission (design 5.6, step 2) and the pick of an offer (pass 2) read
# it; a refresh, asked for once per tick of the caller, fills it when
# `CatalogCache.refresh_due` says so: before the first catalog, after an
# invalidation, and once the refresh interval has passed since the last catalog
# that came. A failed refresh keeps the last good catalog and leaves the
# refresh due, so it is asked again at the next tick and not after another
# interval. A catalog never fetched reads as `Catalog.Never()`, which is not an
# empty catalog: a catalog that was read and is empty is `Catalog.Offers` with
# no offers.
#
# `Cooldowns` holds the offers that are cooling down, by `OfferKey` (provider,
# instance type, zone), each until its end.
#
# Nothing here reads a clock, waits or calls a provider: the caller passes the
# time as an `Instant` and the result of the provider's call to
# `CatalogCache.record` or `CatalogCache.record_error`.
#
# What the port does differently from Rust:
#
#   - Durations are `UInt64` milliseconds (`_ms`).
#   - `Catalog.Offers` owns a copy of the offers, where Rust borrows them.
#   - `CatalogCache.record(now, Ok(offers))` is `record`, and
#     `record(now, Err(error))` is `record_error`.
#   - `Cooldowns` keeps its (key, end) pairs in a `List` sorted by key, where
#     Rust keeps a `BTreeMap`.
# =============================================================================

from js_types import ProviderId
from js_types._debug import debug_quoted
from js_types.accel_vocab import same_optional

from .ids import _bool_text
from .offer import Offer
from .provider import ProviderError


@fieldwise_init
struct Instant(
    ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable
):
    """A point in time, in milliseconds since an origin the caller chooses.
    Only differences and order mean anything, so the caller's clock (whatever
    its origin) converts to it."""

    var _ms: UInt64

    @staticmethod
    def from_millis(millis: UInt64) -> Self:
        """The instant `millis` milliseconds after the origin."""
        return Self(_ms=millis)

    def millis(self) -> UInt64:
        """The milliseconds since the origin."""
        return self._ms

    def saturating_add(self, after_ms: UInt64) -> Self:
        """The instant `after_ms` milliseconds later, or the last instant
        there is when that is past it."""
        var room = UInt64.MAX - self._ms
        if after_ms > room:
            return Self(_ms=UInt64.MAX)
        return Self(_ms=self._ms + after_ms)

    def _since_ms(self, earlier: Self) -> UInt64:
        """How long after `earlier` this instant is; nothing when it is not
        after it."""
        if self._ms > earlier._ms:
            return self._ms - earlier._ms
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._ms == other._ms

    def __ne__(self, other: Self) -> Bool:
        return self._ms != other._ms

    def __lt__(self, other: Self) -> Bool:
        return self._ms < other._ms

    def __le__(self, other: Self) -> Bool:
        return self._ms <= other._ms

    def __gt__(self, other: Self) -> Bool:
        return self._ms > other._ms

    def __ge__(self, other: Self) -> Bool:
        return self._ms >= other._ms

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Instant(<millis>)`."""
        writer.write("Instant(", self._ms, ")")


def _same_offers(a: List[Offer], b: List[Offer]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


struct Catalog(Copyable, Movable, Equatable, Writable):
    """What a read of the cache gives. Build one with the static method of its
    variant; `offers`, `age_ms` and `stale` are meaningful for `Offers`."""

    var _tag: UInt8
    # The offers of the last catalog that came, in the provider's order; empty
    # when the provider offered nothing.
    var offers: List[Offer]
    # How long ago it came, in milliseconds.
    var age_ms: UInt64
    # Whether a refresh is due for it: it was invalidated, or it is at least
    # one refresh interval old. A stale catalog is still the best one known.
    var stale: Bool

    def __init__(
        out self,
        *,
        _tag: UInt8,
        var offers: List[Offer],
        age_ms: UInt64,
        stale: Bool,
    ):
        self._tag = _tag
        self.offers = offers^
        self.age_ms = age_ms
        self.stale = stale

    @staticmethod
    def Never() -> Self:
        """No catalog has come yet: none was asked for, or every one asked for
        failed. It is not an empty catalog; nothing is known."""
        return Self(_tag=0, offers=List[Offer](), age_ms=0, stale=False)

    @staticmethod
    def Offers(var offers: List[Offer], age_ms: UInt64, stale: Bool) -> Self:
        """The last catalog that came whole."""
        return Self(_tag=1, offers=offers^, age_ms=age_ms, stale=stale)

    def is_never(self) -> Bool:
        """Whether this is `Never`."""
        return self._tag == 0

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 1:
            return (
                _same_offers(self.offers, other.offers)
                and self.age_ms == other.age_ms
                and self.stale == other.stale
            )
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Never`, or `Offers { offers: [...], age_ms: 5, stale:
        false }`."""
        if self._tag == 0:
            writer.write("Never")
            return
        writer.write("Offers { offers: [")
        for i in range(len(self.offers)):
            if i > 0:
                writer.write(", ")
            writer.write(self.offers[i])
        writer.write(
            "], age_ms: ", self.age_ms, ", stale: ", _bool_text(self.stale), " }"
        )


struct Recorded(Copyable, Movable, Equatable, Writable):
    """What `CatalogCache.record` made of a fetch. Build one with the static
    method of its variant."""

    var _tag: UInt8
    # Whether this failure starts an outage: the record before it was a
    # success, or there was none. A caller warns on the first failure and not
    # on each one after. Meaningful for `Failed`.
    var first: Bool

    def __init__(out self, *, _tag: UInt8, first: Bool):
        self._tag = _tag
        self.first = first

    @staticmethod
    def Fetched() -> Self:
        """The catalog came and replaced the one before."""
        return Self(_tag=0, first=False)

    @staticmethod
    def Failed(first: Bool) -> Self:
        """The fetch failed and the last good catalog, if any, stays."""
        return Self(_tag=1, first=first)

    def is_fetched(self) -> Bool:
        """Whether this is `Fetched`."""
        return self._tag == 0

    def is_failed(self) -> Bool:
        """Whether this is `Failed`."""
        return self._tag == 1

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 1:
            return self.first == other.first
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Fetched` or `Failed { first: true }`."""
        if self._tag == 0:
            writer.write("Fetched")
        else:
            writer.write("Failed { first: ", _bool_text(self.first), " }")


@fieldwise_init
struct Fetched(Copyable, Movable, Equatable, Writable):
    """When the catalog that is read now came, and how many offers it holds:
    what `CatalogCache.fetched` answers."""

    # When the catalog came.
    var at: Instant
    # How many offers it holds.
    var offers: Int

    def __eq__(self, other: Self) -> Bool:
        return self.at == other.at and self.offers == other.offers

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Fetched { at: Instant(5), offers: 2 }`."""
        writer.write("Fetched { at: ", self.at, ", offers: ", self.offers, " }")


struct CatalogCache(Copyable, Movable):
    """The cached catalog of one provider."""

    var _refresh_ms: UInt64
    # Whether a catalog has come.
    var _has_good: Bool
    # The offers of the last catalog that came.
    var _offers: List[Offer]
    # When it came.
    var _at: Instant
    # Whether `invalidate` was called since the last catalog came.
    var _invalidated: Bool
    # The error of the last fetch, while it failed.
    var _error: Optional[String]

    def __init__(out self, refresh_ms: UInt64):
        """An empty cache, whose catalog is fetched again `refresh_ms` after
        each one that came."""
        self._refresh_ms = refresh_ms
        self._has_good = False
        self._offers = List[Offer]()
        self._at = Instant.from_millis(0)
        self._invalidated = False
        self._error = Optional[String]()

    def read(self, now: Instant) -> Catalog:
        """The catalog as it stands at `now`."""
        if not self._has_good:
            return Catalog.Never()
        return Catalog.Offers(
            self._offers.copy(), now._since_ms(self._at), self.refresh_due(now)
        )

    def refresh_due(self, now: Instant) -> Bool:
        """Whether the catalog should be fetched at `now`: no catalog has come
        yet, it was invalidated, or `now` is at least the refresh interval
        after the last one that came. A failed fetch moves nothing, so after
        one the fetch stays due."""
        if not self._has_good:
            return True
        return self._invalidated or now >= self._at.saturating_add(
            self._refresh_ms
        )

    def record(mut self, now: Instant, var offers: List[Offer]) -> Recorded:
        """Takes in a catalog fetched at `now`: it replaces the one before and
        clears the invalidation and the error. An invalidation made while the
        fetch was in flight is cleared too, so a caller does not invalidate
        while a fetch is in flight."""
        self._offers = offers^
        self._at = now
        self._has_good = True
        self._invalidated = False
        self._error = Optional[String]()
        return Recorded.Fetched()

    def record_error(mut self, now: Instant, error: ProviderError) -> Recorded:
        """Takes in the error of a fetch made at `now`: the last good catalog
        stays as it was and the error is kept as text."""
        var first = not self._error
        self._error = Optional[String](String(error))
        return Recorded.Failed(first)

    def invalidate(mut self):
        """Marks the catalog out of date: the next `refresh_due` is true. The
        catalog stays readable until a fetch replaces it: a refusal to launch
        says the offers are out of date, not that the provider could never
        offer them."""
        self._invalidated = True

    def last_error(self) -> Optional[String]:
        """The error of the last fetch, while the fetches fail; None once one
        succeeds."""
        return self._error.copy()

    def fetched(self) -> Optional[Fetched]:
        """When the catalog that is read now came, and how many offers it
        holds: None while no catalog has come. A failed fetch moves neither,
        since the last good catalog stays."""
        if not self._has_good:
            return Optional[Fetched]()
        return Optional[Fetched](Fetched(self._at, len(self._offers)))


@fieldwise_init
struct OfferKey(Copyable, Movable, Equatable, Comparable, Writable):
    """An offer as a cool-down knows it: the provider, the instance type and
    the zone. Ordered by provider, offer, then zone with None first."""

    # The provider of the offer.
    var provider: ProviderId
    # The provider's instance type: `Offer.id`.
    var offer: String
    # The zone of the offer: `Offer.zone`.
    var zone: Optional[String]

    @staticmethod
    def of(provider: ProviderId, offer: Offer) -> Self:
        """The key of `offer` of `provider`."""
        return Self(provider.copy(), offer.id.copy(), offer.zone.copy())

    def _compare(self, other: Self) -> Int:
        """-1, 0 or 1 as this key is before, equal to or after `other`."""
        if self.provider < other.provider:
            return -1
        if self.provider > other.provider:
            return 1
        if self.offer < other.offer:
            return -1
        if self.offer > other.offer:
            return 1
        if not self.zone and not other.zone:
            return 0
        if not self.zone:
            return -1
        if not other.zone:
            return 1
        if self.zone.value() < other.zone.value():
            return -1
        if self.zone.value() > other.zone.value():
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self.provider == other.provider and self.offer == other.offer and same_optional(
            self.zone, other.zone
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        return self._compare(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._compare(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._compare(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._compare(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes `OfferKey { provider: "p", offer: "x", zone: None }`."""
        var zone = String("None")
        if self.zone:
            zone = String("Some(", debug_quoted(self.zone.value()), ")")
        writer.write(
            "OfferKey { provider: ",
            debug_quoted(self.provider.as_str()),
            ", offer: ",
            debug_quoted(self.offer),
            ", zone: ",
            zone,
            " }",
        )


@fieldwise_init
struct _Cooling(Copyable, Movable):
    """One cool-down: the offer and the instant it ends."""

    var key: OfferKey
    var end: Instant


struct Cooldowns(Copyable, Movable, Sized):
    """The offers that are cooling down, each until its end."""

    # The (key, end) pairs, sorted by key, each key once.
    var _entries: List[_Cooling]

    def __init__(out self):
        """No offer cooling down."""
        self._entries = List[_Cooling]()

    def _lower_bound(self, key: OfferKey) -> Int:
        """The index of the first entry whose key is not before `key`."""
        var at = 0
        while at < len(self._entries) and self._entries[at].key < key:
            at += 1
        return at

    def cool_down(mut self, key: OfferKey, now: Instant, length_ms: UInt64):
        """Cools `key` down from `now` for `length_ms`. A key already cooling
        down keeps the later of its end and the new one: a cool-down is never
        shortened."""
        self.hold_until(key, now.saturating_add(length_ms))

    def hold_until(mut self, key: OfferKey, end: Instant):
        """Cools `key` down until `end`, an end decided and written down
        earlier (a cool-down read back after a restart). A key already cooling
        down keeps the later of its end and `end`, as `cool_down` does."""
        var at = self._lower_bound(key)
        if at < len(self._entries) and self._entries[at].key == key:
            if end > self._entries[at].end:
                self._entries[at].end = end
            return
        self._entries.insert(at, _Cooling(key.copy(), end))

    def merge(mut self, other: Self):
        """Takes in every cool-down of `other`, each to its end (`hold_until`):
        a key held by both keeps the later end."""
        for i in range(len(other._entries)):
            self.hold_until(other._entries[i].key, other._entries[i].end)

    def is_cooled_down(self, key: OfferKey, now: Instant) -> Bool:
        """Whether `key` is cooling down at `now`: `now` is before its end. At
        the end instant it no longer is."""
        var at = self._lower_bound(key)
        if at < len(self._entries) and self._entries[at].key == key:
            return now < self._entries[at].end
        return False

    def forget_expired(mut self, now: Instant):
        """Drops the cool-downs that have ended at `now`, and keeps the
        others."""
        var kept = List[_Cooling]()
        for i in range(len(self._entries)):
            if now < self._entries[i].end:
                kept.append(self._entries[i].copy())
        self._entries = kept^

    def __len__(self) -> Int:
        """How many cool-downs are held, ended ones not yet forgotten
        included."""
        return len(self._entries)

    def is_empty(self) -> Bool:
        """Whether no cool-down is held."""
        return len(self._entries) == 0
