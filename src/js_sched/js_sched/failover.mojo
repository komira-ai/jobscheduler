# =============================================================================
# failover.mojo: failover of pass 2 (design 5.6, step 5): what the walk does
# when a provider refuses an acquire, and when it asks again.
#
# The port of crates/js-sched/src/failover.rs.
#
# `AcquireMemory` is pure state: it reads no clock, and every method that
# needs the time takes `now`. It holds what pass 2 consults besides the
# catalogs:
#
# - per request, the attempt in progress: the offers (provider, offer id, zone)
#   that answered `capacity` since the attempt began, the offer id whose other
#   zones are asked next, and the time the next attempt may begin once every
#   offer was refused or passed over. An attempt is not remembered past its
#   end: capacity changes, so the next one asks again;
# - the instance types passed over after a `quota` answer, each keyed by
#   (provider, instance type, region) and kept until `now + quota_backoff`. An
#   expired entry is dropped on read;
# - which request each acquire was made for, so an answer is charged to its
#   attempt.
#
# `AcquireMemory.next` is the walk: `pick` over the offers the memory has not
# ruled out, so the order is the pick's (provider order, then price and the
# rest), with one rule of its own: after a `capacity` answer the other zones of
# the same offer of the same provider are asked before any other offer. When
# every offer the pick would take was refused or passed over, the attempt ends
# and the request waits `acquire_retry`, or less when a catalog refresh
# completes. An answer that is no answer (`unknown`, `deferred`) records
# nothing here: the acquire may have landed, so nothing fails over, and it is
# settled under its own acquire id. `shape` and `denied` answers are not failed
# over here either; the caller handles them as before.
#
# Differences from the Rust code:
# - Durations are `UInt64` milliseconds (`quota_backoff_ms`, `retry_ms`), the
#   unit of `Instant.saturating_add`.
# - The provider and offer of `answered` are two arguments, not a tuple; `next`
#   takes `retry_ms` and `refreshed` as two arguments.
# - `next` answers a `NextStep` (the `Next` and the skips), `answered` an
#   `Optional[Refused]`.
# - `retain` takes the requests still waiting and the acquires still pending as
#   lists, where Rust takes two predicates.
# - `passed_over(now)` and `declined()` answer lists, where Rust answers
#   iterators; a pass-over with its end is a `PassUntil`, a decline a `Declined`.
# - `AcquireMemory` does not implement `==`; Rust derives it, nothing compares
#   two memories.
# =============================================================================

from js_elastic import (
    AcquireId,
    Acquired,
    Instant,
    Offer,
    OfferKey,
    RefusalCode,
)
from js_types import ProviderId, RequestId

from .acquire import (
    AcquireDecision,
    AcquireInput,
    ProviderView,
    Skip,
    Waiting,
    _cmp_zone,
    pick,
)
from .ordered import OrderedMap


struct PassedOver(Copyable, Movable, Equatable, Comparable, Writable):
    """An instance type in a region of a provider, as a `quota` answer passes
    it over. Ordered by provider, instance type, then region with None
    first."""

    # The provider.
    var provider: ProviderId
    # The instance type: `Offer.id`.
    var instance_type: String
    # The region, as `AcquireMemory.region` reads it from the offer's zone. None
    # for an offer with no zone: the provider's whole catalog is then one
    # region.
    var region: Optional[String]

    def __init__(
        out self,
        var provider: ProviderId,
        var instance_type: String,
        var region: Optional[String],
    ):
        self.provider = provider^
        self.instance_type = instance_type^
        self.region = region^

    def _compare(self, other: Self) -> Int:
        """-1, 0 or 1 as this key is before, equal to or after `other`."""
        if self.provider < other.provider:
            return -1
        if other.provider < self.provider:
            return 1
        if self.instance_type < other.instance_type:
            return -1
        if other.instance_type < self.instance_type:
            return 1
        return _cmp_zone(self.region, other.region)

    def __eq__(self, other: Self) -> Bool:
        return self._compare(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._compare(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._compare(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._compare(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._compare(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._compare(other) >= 0

    def write_to(self, mut writer: Some[Writer]):
        """Writes `PassedOver { provider: p, instance_type: t, region: r }`."""
        writer.write(
            "PassedOver { provider: ",
            self.provider,
            ", instance_type: ",
            self.instance_type,
            ", region: ",
            _opt_text(self.region),
            " }",
        )


def _opt_text(value: Optional[String]) -> String:
    if value:
        return String("Some(", value.value(), ")")
    return String("None")


@fieldwise_init
struct PassUntil(Copyable, Movable, Equatable, Writable):
    """A pass-over and the instant it ends."""

    # What is passed over.
    var key: PassedOver
    # When the pass-over ends.
    var until: Instant

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.until == other.until

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `(<key>, <until>)`."""
        writer.write("(", self.key, ", ", self.until, ")")


@fieldwise_init
struct Declined(Copyable, Movable, Equatable, Writable):
    """An offer that answered `capacity` in a request's attempt in progress,
    with the request and the time of the answer."""

    # The request.
    var request: RequestId
    # The offer, by provider, id and zone.
    var key: OfferKey
    # The time of its latest `capacity` answer.
    var at: Instant

    def __eq__(self, other: Self) -> Bool:
        return (
            self.request == other.request
            and self.key == other.key
            and self.at == other.at
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `(<request>, <key>, <at>)`."""
        writer.write("(", self.request, ", ", self.key, ", ", self.at, ")")


struct Next(Copyable, Movable, Equatable, Writable):
    """What `AcquireMemory.next` decided for a request. Build one with the
    static method of its variant; `provider` and `offer` are meaningful for
    `Acquire`, `waiting` for `Wait`, `at` for `Exhausted` and `Retrying`."""

    var _tag: UInt8
    # The provider to ask, for `Acquire`.
    var provider: Optional[ProviderId]
    # The offer, as its catalog gave it, for `Acquire`.
    var offer: Optional[Offer]
    # The pick's reason for waiting, for `Wait`.
    var waiting: Waiting
    # When the next attempt may begin, for `Exhausted` and `Retrying`.
    var at: Instant

    def __init__(
        out self,
        *,
        _tag: UInt8,
        var provider: Optional[ProviderId],
        var offer: Optional[Offer],
        waiting: Waiting,
        at: Instant,
    ):
        self._tag = _tag
        self.provider = provider^
        self.offer = offer^
        self.waiting = waiting
        self.at = at

    @staticmethod
    def Acquire(var provider: ProviderId, var offer: Offer) -> Self:
        """Ask `provider` for one machine of `offer`."""
        return Self(
            _tag=0,
            provider=Optional[ProviderId](provider^),
            offer=Optional[Offer](offer^),
            waiting=Waiting.NoOffer,
            at=Instant.from_millis(0),
        )

    @staticmethod
    def Wait(waiting: Waiting) -> Self:
        """Acquire nothing now, for the pick's reason; no offer was ruled out by
        a refusal."""
        return Self(
            _tag=1,
            provider=Optional[ProviderId](),
            offer=Optional[Offer](),
            waiting=waiting,
            at=Instant.from_millis(0),
        )

    @staticmethod
    def Exhausted(at: Instant) -> Self:
        """Every offer the pick would take was refused or passed over: the
        attempt ended, and the next one is not before `at` unless a catalog
        refresh completes first."""
        return Self(
            _tag=2,
            provider=Optional[ProviderId](),
            offer=Optional[Offer](),
            waiting=Waiting.NoOffer,
            at=at,
        )

    @staticmethod
    def Retrying(at: Instant) -> Self:
        """The request waits for its next attempt, which may begin at `at`."""
        return Self(
            _tag=3,
            provider=Optional[ProviderId](),
            offer=Optional[Offer](),
            waiting=Waiting.NoOffer,
            at=at,
        )

    def is_acquire(self) -> Bool:
        """Whether this is `Acquire`."""
        return self._tag == 0

    def is_wait(self) -> Bool:
        """Whether this is `Wait`."""
        return self._tag == 1

    def is_exhausted(self) -> Bool:
        """Whether this is `Exhausted`."""
        return self._tag == 2

    def is_retrying(self) -> Bool:
        """Whether this is `Retrying`."""
        return self._tag == 3

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            return (
                self.provider.value() == other.provider.value()
                and self.offer.value() == other.offer.value()
            )
        if self._tag == 1:
            return self.waiting == other.waiting
        return self.at == other.at

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant with its fields."""
        if self._tag == 0:
            writer.write(
                "Acquire { provider: ",
                self.provider.value(),
                ", offer: ",
                self.offer.value(),
                " }",
            )
        elif self._tag == 1:
            writer.write("Wait(", self.waiting, ")")
        elif self._tag == 2:
            writer.write("Exhausted { at: ", self.at, " }")
        else:
            writer.write("Retrying { at: ", self.at, " }")


@fieldwise_init
struct NextStep(Copyable, Movable):
    """What `AcquireMemory.next` answers: the decision, with the skips of the
    last pick made."""

    # What to do for the request.
    var next: Next
    # The providers the last pick passed over.
    var skips: List[Skip]


struct Refused(Copyable, Movable, Equatable, Writable):
    """A refused acquire as `AcquireMemory.answered` recorded it, for the
    caller's log line."""

    # The provider that refused.
    var provider: ProviderId
    # The offer id.
    var offer: String
    # The zone.
    var zone: Optional[String]
    # The refusal's code.
    var code: RefusalCode
    # For a `quota` answer: what is passed over, and until when.
    var passed_over: Optional[PassUntil]
    # The request the acquire was made for, when this memory was told
    # (`AcquireMemory.launched`).
    var request: Optional[RequestId]

    def __init__(
        out self,
        var provider: ProviderId,
        var offer: String,
        var zone: Optional[String],
        code: RefusalCode,
        var passed_over: Optional[PassUntil],
        var request: Optional[RequestId],
    ):
        self.provider = provider^
        self.offer = offer^
        self.zone = zone^
        self.code = code
        self.passed_over = passed_over^
        self.request = request^

    def __eq__(self, other: Self) -> Bool:
        if self.provider != other.provider or self.offer != other.offer:
            return False
        if self.code != other.code:
            return False
        if _opt_text(self.zone) != _opt_text(other.zone):
            return False
        if Bool(self.passed_over) != Bool(other.passed_over):
            return False
        if self.passed_over:
            if self.passed_over.value() != other.passed_over.value():
                return False
        if Bool(self.request) != Bool(other.request):
            return False
        if self.request:
            return self.request.value() == other.request.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Refused { provider: p, offer: o, zone: z, code: c, passed_over: Some|None,
        request: Some|None }`. The last two fields print only whether they are set, not
        their values."""
        writer.write(
            "Refused { provider: ",
            self.provider,
            ", offer: ",
            self.offer,
            ", zone: ",
            _opt_text(self.zone),
            ", code: ",
            self.code,
            ", passed_over: ",
            "Some" if self.passed_over else "None",
            ", request: ",
            "Some" if self.request else "None",
            " }",
        )


struct _ZoneKey(Copyable, Movable, Equatable, Comparable):
    """A zone of a provider: the key of the regions map."""

    var provider: ProviderId
    var zone: String

    def __init__(out self, var provider: ProviderId, var zone: String):
        self.provider = provider^
        self.zone = zone^

    def _compare(self, other: Self) -> Int:
        if self.provider < other.provider:
            return -1
        if other.provider < self.provider:
            return 1
        if self.zone < other.zone:
            return -1
        if other.zone < self.zone:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._compare(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._compare(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._compare(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._compare(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._compare(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._compare(other) >= 0


struct _Attempt(Copyable, Movable):
    """One request's attempt in progress."""

    # The offers that answered `capacity` in this attempt, each with the time of
    # its latest such answer.
    var declined: OrderedMap[OfferKey, Instant]
    # The provider whose offer's other zones are asked next, and the offer id
    # (`following_offer`, meaningful only with a provider).
    var following_provider: Optional[ProviderId]
    var following_offer: String
    # When the next attempt may begin, after one that ended with nothing to ask.
    var next_at: Optional[Instant]

    def __init__(out self):
        self.declined = OrderedMap[OfferKey, Instant]()
        self.following_provider = Optional[ProviderId]()
        self.following_offer = String()
        self.next_at = Optional[Instant]()


struct AcquireMemory(Copyable, Movable):
    """What pass 2 remembers of refused acquires: see the module header."""

    # The region of a zone of a provider, where it is not the zone itself.
    var _regions: OrderedMap[_ZoneKey, String]
    # The instance types passed over, each until its end.
    var _passed: OrderedMap[PassedOver, Instant]
    # The attempt of each request that has one.
    var _attempts: OrderedMap[RequestId, _Attempt]
    # The request each acquire still unanswered was made for.
    var _launches: OrderedMap[AcquireId, RequestId]

    def __init__(out self):
        """A memory that holds nothing, where each zone is its own region."""
        self._regions = OrderedMap[_ZoneKey, String]()
        self._passed = OrderedMap[PassedOver, Instant]()
        self._attempts = OrderedMap[RequestId, _Attempt]()
        self._launches = OrderedMap[AcquireId, RequestId]()

    @staticmethod
    def new() -> Self:
        """A memory that holds nothing, where each zone is its own region."""
        return Self()

    def with_region(
        var self, provider: ProviderId, zone: String, region: String
    ) -> Self:
        """This memory, where `zone` of `provider` lies in `region`. A zone not
        named so is its own region, which is how every provider built today
        names them: a zone is a region."""
        self._regions.insert(_ZoneKey(provider.copy(), zone.copy()), region.copy())
        return self^

    def region(self, provider: ProviderId, zone: Optional[String]) -> Optional[String]:
        """The region `zone` of `provider` lies in: the one `with_region`
        named, else the zone itself. None for no zone."""
        if not zone:
            return Optional[String]()
        var named = self._regions.get(_ZoneKey(provider.copy(), zone.value()))
        if named:
            return named
        return zone

    def passed_over_key(self, provider: ProviderId, offer: Offer) -> PassedOver:
        """What a `quota` answer for `offer` of `provider` passes over."""
        return PassedOver(
            provider.copy(),
            offer.id.copy(),
            self.region(provider, offer.zone),
        )

    def is_passed_over(
        self, provider: ProviderId, offer: Offer, now: Instant
    ) -> Bool:
        """Whether `offer` of `provider` is passed over at `now`: a `quota`
        answer for its instance type in its region ends after `now`."""
        var until = self._passed.get(self.passed_over_key(provider, offer))
        if until:
            return until.value() > now
        return False

    def forget_expired(mut self, now: Instant):
        """Forgets the pass-overs that have ended at `now`."""
        var kept = OrderedMap[PassedOver, Instant]()
        for i in range(len(self._passed)):
            if self._passed.value_at(i) > now:
                kept.insert(self._passed.key_at(i), self._passed.value_at(i))
        self._passed = kept^

    def passed_over_len(self) -> Int:
        """How many instance types are passed over, ended ones not yet
        forgotten included."""
        return len(self._passed)

    def passed_over(self, now: Instant) -> List[PassUntil]:
        """The instance types passed over at `now`, each with the end of its
        pass-over, in key order (provider, instance type, region). An ended one
        not yet forgotten is left out, as `is_passed_over` reads it. Changes
        nothing."""
        var out = List[PassUntil]()
        for i in range(len(self._passed)):
            if self._passed.value_at(i) > now:
                out.append(
                    PassUntil(self._passed.key_at(i), self._passed.value_at(i))
                )
        return out^

    def declined(self) -> List[Declined]:
        """The offers that answered `capacity` in the attempt in progress of
        each request, each with the request and the time of the answer, by
        request and then by offer. An attempt that ended (every offer refused or
        passed over) holds none: its next one asks every offer again. Changes
        nothing."""
        var out = List[Declined]()
        for i in range(len(self._attempts)):
            var request = self._attempts.key_at(i)
            var attempt = self._attempts.value_at(i)
            for j in range(len(attempt.declined)):
                out.append(
                    Declined(
                        request.copy(),
                        attempt.declined.key_at(j),
                        attempt.declined.value_at(j),
                    )
                )
        return out^

    def attempts_len(self) -> Int:
        """How many requests have an attempt or a wait for their next one."""
        return len(self._attempts)

    def launched(mut self, request: RequestId, acquire: AcquireId):
        """Notes that `acquire` was made for `request`, so its answer is
        charged to the request's attempt."""
        self._launches.insert(acquire.copy(), request.copy())

    def answered(
        mut self,
        acquire: AcquireId,
        provider: ProviderId,
        offer: Offer,
        answer: Acquired,
        now: Instant,
        quota_backoff_ms: UInt64,
    ) -> Optional[Refused]:
        """Takes in `provider`'s `answer` to `acquire`, made for `offer`, at
        `now`:

        - `capacity`: the offer in its zone is declined for the rest of the
          attempt of the request it was made for, and that offer's other zones
          are asked next;
        - `quota`: its instance type in its region is passed over until `now +
          quota_backoff_ms`, for every request, whichever it was made for;
        - accepted: the request's attempt is over;
        - `shape`, `denied`: the acquire is forgotten and nothing else changes;
        - `unknown`, `deferred`: nothing changes; the acquire is settled under
          its own id.

        Answers what a refusal recorded, for the caller's log line."""
        if answer.is_accepted():
            var launched = self._launches.remove(acquire)
            if launched:
                _ = self._attempts.remove(launched.value())
            return Optional[Refused]()
        if not answer.is_refused():
            return Optional[Refused]()
        var code = answer.refusal.value().code
        var request = self._launches.remove(acquire)
        var passed_over = Optional[PassUntil]()
        if code == RefusalCode.Capacity:
            if request:
                var attempt = _Attempt()
                var held = self._attempts.get(request.value())
                if held:
                    attempt = held.take()
                attempt.declined.insert(OfferKey.of(provider, offer), now)
                attempt.following_provider = Optional[ProviderId](provider.copy())
                attempt.following_offer = offer.id.copy()
                self._attempts.insert(request.value().copy(), attempt^)
        elif code == RefusalCode.Quota:
            var key = self.passed_over_key(provider, offer)
            var until = now.saturating_add(quota_backoff_ms)
            var kept = until
            var held_until = self._passed.get(key)
            if held_until:
                if held_until.value() > until:
                    kept = held_until.value()
            self._passed.insert(key.copy(), kept)
            passed_over = Optional[PassUntil](PassUntil(key^, until))
        else:
            return Optional[Refused]()
        return Optional[Refused](
            Refused(
                provider.copy(),
                offer.id.copy(),
                offer.zone.copy(),
                code,
                passed_over^,
                request^,
            )
        )

    def retain(
        mut self, waiting: List[RequestId], pending: List[AcquireId]
    ):
        """Forgets the attempts of the requests `waiting` no longer holds, and
        the acquires `pending` no longer holds, so the memory is bounded by
        what waits and what is out."""
        var attempts = OrderedMap[RequestId, _Attempt]()
        for i in range(len(self._attempts)):
            var request = self._attempts.key_at(i)
            var held = False
            for each in waiting:
                if each == request:
                    held = True
            if held:
                attempts.insert(request^, self._attempts.value_at(i))
        self._attempts = attempts^
        var launches = OrderedMap[AcquireId, RequestId]()
        for i in range(len(self._launches)):
            var acquire = self._launches.key_at(i)
            var held = False
            for each in pending:
                if each == acquire:
                    held = True
            if held:
                launches.insert(acquire^, self._launches.value_at(i))
        self._launches = launches^

    def next(
        mut self,
        request: RequestId,
        input: AcquireInput,
        now: Instant,
        retry_ms: UInt64,
        refreshed: Bool,
    ) -> NextStep:
        """Pass 2 for `request` at `now`: what to acquire, or why nothing.

        A request waiting for its next attempt gets `Next.Retrying` until `at`,
        unless `refreshed` (a catalog of the pool's providers was fetched since
        the last time it was asked), which ends the wait at once. Otherwise the
        offers declined in the attempt and the instance types passed over are
        left out of each provider's catalog, and:

        1. after a `capacity` answer, the other zones of the same offer of the
           same provider come first, picked among themselves by the pick's
           order;
        2. else `pick` decides over what is left;
        3. when it acquires nothing but would have acquired with nothing left
           out, every offer it would take was refused or passed over: the
           attempt ends, and the next one may begin at `now + retry_ms`
           (`Next.Exhausted`);
        4. else it is the pick's `Next.Wait`.

        Expired pass-overs are forgotten first. The skips are those of the last
        pick made."""
        self.forget_expired(now)
        var attempt = _Attempt()
        var held = self._attempts.get(request)
        if held:
            attempt = held.take()
        if attempt.next_at:
            var at = attempt.next_at.value()
            if at > now and not refreshed:
                self._attempts.insert(request.copy(), attempt^)
                return NextStep(Next.Retrying(at), List[Skip]())
            attempt.next_at = Optional[Instant]()
        self._attempts.insert(request.copy(), attempt.copy())
        if attempt.following_provider:
            var followed = self._narrowed(input, attempt, now, True)
            var first = pick(_with_offers(input, followed^))
            if first.decision.is_acquire():
                return NextStep(
                    Next.Acquire(
                        first.decision.provider.value().copy(),
                        first.decision.offer.value().copy(),
                    ),
                    first.skips.copy(),
                )
        var narrowed = self._narrowed(input, attempt, now, False)
        var picked = pick(_with_offers(input, narrowed^))
        if picked.decision.is_acquire():
            return NextStep(
                Next.Acquire(
                    picked.decision.provider.value().copy(),
                    picked.decision.offer.value().copy(),
                ),
                picked.skips.copy(),
            )
        var waiting = picked.decision.waiting
        if pick(input).decision.is_acquire():
            var at = now.saturating_add(retry_ms)
            var ended = _Attempt()
            ended.next_at = Optional[Instant](at)
            self._attempts.insert(request.copy(), ended^)
            return NextStep(Next.Exhausted(at), picked.skips.copy())
        return NextStep(Next.Wait(waiting), picked.skips.copy())

    def _narrowed(
        self,
        input: AcquireInput,
        attempt: _Attempt,
        now: Instant,
        only: Bool,
    ) -> List[List[Offer]]:
        """Each provider's offers less those declined in `attempt` and those
        passed over at `now`; with `only`, only the offers of the provider and
        with the id the attempt follows, and no offer of any other provider."""
        var out = List[List[Offer]]()
        for index in range(len(input.providers)):
            ref view = input.providers[index]
            var offers = List[Offer]()
            for at in range(len(view.offers)):
                ref offer = view.offers[at]
                if only:
                    if view.id != attempt.following_provider.value():
                        continue
                    if offer.id != attempt.following_offer:
                        continue
                if attempt.declined.contains(OfferKey.of(view.id, offer)):
                    continue
                if self.is_passed_over(view.id, offer, now):
                    continue
                offers.append(offer.copy())
            out.append(offers^)
        return out^


def _with_offers(input: AcquireInput, var narrowed: List[List[Offer]]) -> AcquireInput:
    """`input` with each provider's offers replaced by those of `narrowed` at
    its position."""
    var views = List[ProviderView]()
    for index in range(len(input.providers)):
        ref view = input.providers[index]
        views.append(
            ProviderView(
                view.id.copy(),
                narrowed[index].copy(),
                enabled=view.enabled,
                cooling_down=view.cooling_down,
                braked=view.braked,
                max_machines=view.max_machines,
                machines=view.machines,
                purchase=view.purchase.copy(),
            )
        )
    return AcquireInput(
        input.demand.copy(),
        views^,
        allowed_instance_types=input.allowed_instance_types.copy(),
        max_price_cents_per_hour=input.max_price_cents_per_hour,
        max_machines=input.max_machines,
        machines=input.machines,
    )
