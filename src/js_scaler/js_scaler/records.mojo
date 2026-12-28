# =============================================================================
# records.mojo: the cooldowns of the pools, the go, the failure brake, the
# offer cool-downs and `Records`, everything the scaler remembers.
#
# The port of the second half of crates/js-scaler/src/record.rs, and of
# `Records::tripped` of `brake.rs`, which a Mojo struct must hold itself. The
# file's text is in `records_json`.
#
# Differences from Rust: the serde derives are the functions of
# `records_json` (`encode_records`, `decode_records`), since the records and
# their text name each other and a Mojo package may not; the enums are
# structs of one tag with a `comptime` member for each variant, written as the
# variant's name; `Records` and `Brake` are built with `Records()` and
# `Brake.default()`; a `BTreeMap` is a `js_scaler.ordered.OrderedMap`.
# =============================================================================

from js_elastic import Cooldowns, Instant, OfferKey
from js_types import ProviderId
from js_types.accel_vocab import same_optional

from .hello import HelloDimension
from .millis import Millis, later_of
from .ordered import OrderedMap, map_eq
from .record import Record


@fieldwise_init
struct CooldownReason(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a pool launches nothing for a while."""

    var _v: UInt8

    # A boot failed.
    comptime BootFailed = CooldownReason(_v=0)
    # The provider's quota was reached. Written by earlier releases, which
    # cooled a pool on a `quota` refusal; this release passes the instance type
    # over instead and writes it no more, and still reads it.
    comptime Quota = CooldownReason(_v=1)
    # The provider refused the request.
    comptime Denied = CooldownReason(_v=2)
    # The provider said the request fits nothing it has.
    comptime Shape = CooldownReason(_v=3)

    @staticmethod
    def all() -> List[CooldownReason]:
        """Every reason, in declaration order."""
        var out = List[CooldownReason]()
        for i in range(4):
            out.append(CooldownReason(_v=UInt8(i)))
        return out^

    def name(self) -> String:
        """The reason as the records file spells it (snake case)."""
        if self == Self.BootFailed:
            return String("boot_failed")
        if self == Self.Quota:
            return String("quota")
        if self == Self.Denied:
            return String("denied")
        return String("shape")

    @staticmethod
    def parse(text: String) -> Optional[CooldownReason]:
        """The reason `text` names, exactly as `name` writes it."""
        for each in Self.all():
            if each.name() == text:
                return Optional[CooldownReason](each)
        return Optional[CooldownReason]()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self == Self.BootFailed:
            writer.write("BootFailed")
        elif self == Self.Quota:
            writer.write("Quota")
        elif self == Self.Denied:
            writer.write("Denied")
        else:
            writer.write("Shape")


@fieldwise_init
struct Cooldown(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A pool that launches nothing until `until`."""

    # The first instant the pool may launch again.
    var until: Millis
    # Why.
    var reason: CooldownReason

    def __eq__(self, other: Self) -> Bool:
        return self.until == other.until and self.reason == other.reason

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Go(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """A pool's go: the instant of its first launch since it was last in `Plan`,
    and what its machines had cost by the time they left the records. Kept for
    as long as the pool stays live. The cost since the go is `settled` plus
    what the machines still in the records cost from `at` on."""

    # When the go began: the step that made the pool's first launch since the
    # pool was last in `Plan`. It is written with the record of that launch.
    var at: Millis
    # The cost since `at`, in cents, of the machines whose records were
    # forgotten when their billed time left the month window.
    var settled: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.at == other.at and self.settled == other.settled

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Brake(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """A pool's failure brake: how many boots have failed in a row, and whether
    the pool has been tripped to `Plan`. The count grows the cooldown; the trip
    is a latch that only an operator's reset ends. Kept only while it holds
    something.

    Read tolerantly, unlike the rest of the file: a field a newer release adds
    is ignored and one it stops writing reads as empty."""

    # The failures since the last success or reset: a refusal of the kinds
    # `Denied` and `Shape`, a boot that failed, and a spot preemption.
    var failures: UInt32
    # When the count reached the pool's limit and the pool was tripped to
    # `Plan`, if it was. The pool launches nothing while this is set, and a
    # success does not clear it; only a reset does.
    var tripped_at: Optional[Millis]

    @staticmethod
    def default() -> Self:
        """No failures and no trip (Rust's `Brake::default()`)."""
        return Self(failures=0, tripped_at=Optional[Millis]())

    def __eq__(self, other: Self) -> Bool:
        return self.failures == other.failures and same_optional(
            self.tripped_at, other.tripped_at
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `Brake { failures: 2, tripped_at: None }`, as the Rust
        `Debug` does."""
        var tripped = String("None")
        if self.tripped_at:
            tripped = String("Some(", self.tripped_at.value(), ")")
        writer.write("Brake { failures: ", self.failures, ", tripped_at: ", tripped, " }")


@fieldwise_init
struct OfferCooldown(Copyable, Movable, Equatable):
    """An offer cooling down because the hello of a machine acquired for it did
    not match it (design 5.6.1, step 6), keyed by (provider, instance type,
    zone). Written with the release of that machine, in the same records, so a
    restart keeps it; the step drops it once `until` has come.

    Read tolerantly, as `Brake` is: a field a newer release adds to an entry is
    ignored."""

    # The provider of the offer (`Settings.provider`).
    var provider: String
    # The provider's instance type: the offer's id.
    var offer: String
    # The zone of the offer.
    var zone: Optional[String]
    # The first instant the offer is no longer cooling down.
    var until: Millis
    # The pool whose machine's hello failed.
    var pool: String
    # The name of the host whose hello failed.
    var host: String
    # Every dimension the hello failed.
    var failed: List[HelloDimension]

    def key(self) -> Optional[OfferKey]:
        """The key of the offer as the catalog's cool-down store knows it; None
        when the provider is not a provider id (a records file edited by hand),
        which no catalog has."""
        try:
            var provider = ProviderId.new(self.provider)
            return Optional[OfferKey](
                OfferKey(provider^, self.offer.copy(), self.zone.copy())
            )
        except:
            return Optional[OfferKey]()

    def same_offer(self, other: Self) -> Bool:
        """Whether this cools the same offer as `other`: the same provider,
        instance type and zone."""
        return (
            self.provider == other.provider
            and self.offer == other.offer
            and same_optional(self.zone, other.zone)
        )

    def __eq__(self, other: Self) -> Bool:
        if len(self.failed) != len(other.failed):
            return False
        for i in range(len(self.failed)):
            if self.failed[i] != other.failed[i]:
                return False
        return (
            self.same_offer(other)
            and self.until == other.until
            and self.pool == other.pool
            and self.host == other.host
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# The version of the records file this writer writes. Version 2 added the
# silent and missing times and the time of the last write.
comptime VERSION: UInt32 = 2

# The first version that has the silent and missing times and the time of the
# last write. A file of an older version is read with them empty.
comptime TIMES_FROM: UInt32 = 2

# The oldest version a reader still reads. A file of an older version is read as
# if it had been written by this one with the fields it lacks empty, and the
# next save writes it as `VERSION`.
comptime OLDEST: UInt32 = 1


struct Records(Copyable, Movable, Equatable):
    """Everything the scaler remembers. The caller writes all of it, as one
    file, whenever a step returns `Action.Save`, before it runs any other
    action of the step: nothing the scaler needs after a restart lives outside
    it."""

    # The machines, oldest first.
    var instances: List[Record]
    # The pools that are waiting out a failure, by name.
    var cooldowns: OrderedMap[String, Cooldown]
    # Since when each registered machine whose host the registry shows but does
    # not hear from has been silent, as the scaler first saw it.
    var silent_since: OrderedMap[String, Millis]
    # Since when each registered machine the registry does not show has been
    # missing from complete views, unbroken, for the same reason.
    var missing_since: OrderedMap[String, Millis]
    # The time of the step that last wrote these records. A scaler that starts
    # from them was down from then until its first step, so that span says
    # nothing about the hosts. None in a file that has none.
    var last_step: Optional[Millis]
    # The go of each pool that has launched since it was last in `Plan`, by
    # name. Absent in files written before it existed, which read it empty.
    var go: OrderedMap[String, Go]
    # The provider kind each pool launched with, by pool name, noted at its
    # launches. A pool with no entry counts in every kind's total. Absent in
    # files written before it existed.
    var pool_kinds: OrderedMap[String, String]
    # The failure brake of each pool that has one, by name. A pool with no
    # failures and no trip has no entry. Absent in files written before it
    # existed, which read it empty.
    var brake: OrderedMap[String, Brake]
    # The offers cooling down after a hello that did not match them, one per
    # (provider, instance type, zone), in the order they were first cooled.
    # Written only while one is held.
    var cooled_offers: List[OfferCooldown]

    def __init__(out self):
        """No machines, no cooldowns and nothing else (Rust's
        `Records::default()`)."""
        self.instances = List[Record]()
        self.cooldowns = OrderedMap[String, Cooldown]()
        self.silent_since = OrderedMap[String, Millis]()
        self.missing_since = OrderedMap[String, Millis]()
        self.last_step = Optional[Millis]()
        self.go = OrderedMap[String, Go]()
        self.pool_kinds = OrderedMap[String, String]()
        self.brake = OrderedMap[String, Brake]()
        self.cooled_offers = List[OfferCooldown]()

    def tripped(self, pool: String) -> Bool:
        """Whether the pool's failure brake has tripped it to `Plan`."""
        var held = self.brake.get(pool)
        if not held:
            return False
        return Bool(held.value().tripped_at)

    def cool_offer(mut self, var entry: OfferCooldown):
        """Cools the offer of `entry` down: a new entry is added, and one
        already held for the same provider, instance type and zone takes
        `entry`'s host and dimensions and keeps the later of the two ends, so a
        cool-down is never shortened."""
        for i in range(len(self.cooled_offers)):
            if self.cooled_offers[i].same_offer(entry):
                entry.until = later_of(self.cooled_offers[i].until, entry.until)
                self.cooled_offers[i] = entry^
                return
        self.cooled_offers.append(entry^)

    def forget_cooled_offers(mut self, now: Millis):
        """Drops the offer cool-downs that have ended at `now`: an end at `now`
        has ended."""
        var kept = List[OfferCooldown]()
        for each in self.cooled_offers:
            if now < each.until:
                kept.append(each.copy())
        self.cooled_offers = kept^

    def offer_cooldowns(self) -> Cooldowns:
        """The offer cool-downs these records hold, as the catalog's cool-down
        store holds them: each until its end, on the clock the scaler's
        `Millis` read (the server's). An entry whose provider is not a provider
        id is left out."""
        var cooldowns = Cooldowns()
        for held in self.cooled_offers:
            var key = held.key()
            if key:
                cooldowns.hold_until(
                    key.value().copy(), Instant.from_millis(held.until.as_millis())
                )
        return cooldowns^

    def __eq__(self, other: Self) -> Bool:
        if len(self.instances) != len(other.instances):
            return False
        for i in range(len(self.instances)):
            if self.instances[i] != other.instances[i]:
                return False
        if len(self.cooled_offers) != len(other.cooled_offers):
            return False
        for i in range(len(self.cooled_offers)):
            if self.cooled_offers[i] != other.cooled_offers[i]:
                return False
        return (
            map_eq(self.cooldowns, other.cooldowns)
            and map_eq(self.silent_since, other.silent_since)
            and map_eq(self.missing_since, other.missing_since)
            and same_optional(self.last_step, other.last_step)
            and map_eq(self.go, other.go)
            and map_eq(self.pool_kinds, other.pool_kinds)
            and map_eq(self.brake, other.brake)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
