# =============================================================================
# settings.mojo: what the scaler is told about a pool: its settings, whether
# its checks pass, and why a launch is held back.
#
# The port of crates/js-scaler/src/settings.rs.
#
# Differences from Rust: every `Duration` is a `UInt64` of nanoseconds (see
# `millis`); a count of machines is an `Int` where Rust has a `usize`;
# `UNNAMED_PROVIDER` is the function `unnamed_provider()`, since a `comptime`
# value cannot hold an id; the enums are structs of one tag with a `comptime`
# member for each variant, written as the variant's name; `cap_name` and
# `shown_name` answer an `Optional[String]`; `provider_of` takes an
# `Optional[ProviderId]` and `providers` answers owned copies.
# =============================================================================

from js_types import ProviderId
from js_types.accel_vocab import same_optional

from .millis import (
    HOUR_NS,
    MINUTE_NS,
    Millis,
    SECOND_NS,
    saturating_add,
)

# The default of `Settings.quota_backoff`: one hour.
comptime QUOTA_BACKOFF: UInt64 = HOUR_NS

# The default of `Settings.acquire_retry`: 60 seconds.
comptime ACQUIRE_RETRY: UInt64 = 60 * SECOND_NS

# The default of `Settings.size_tolerance_percent`: 10 percent.
comptime SIZE_TOLERANCE_PERCENT: UInt8 = 10

# The default of `Settings.offer_cooldown`: one hour.
comptime OFFER_COOLDOWN: UInt64 = HOUR_NS

# The default of `Settings.lifetime_margin`: 10 minutes.
comptime _LIFETIME_MARGIN: UInt64 = 10 * MINUTE_NS

# The default of `Settings.prepare_timeout`: 10 minutes, the registry's default.
comptime _PREPARE_TIMEOUT: UInt64 = 10 * MINUTE_NS

# The default of `Settings.boot_timeout`: 15 minutes. It is also the lease
# server's default for a pool table without `boot_timeout`.
comptime BOOT_TIMEOUT: UInt64 = 15 * MINUTE_NS

# The default of `Settings.boot_fail_cooldown_max`: 2 hours.
comptime BOOT_FAIL_COOLDOWN_MAX: UInt64 = 2 * HOUR_NS

# The default of `Settings.boot_fail_reset_after`: 10 minutes.
comptime BOOT_FAIL_RESET_AFTER: UInt64 = 10 * MINUTE_NS

# The default of `Settings.boot_fail_trip_after`: 3 failures in a row.
comptime BOOT_FAIL_TRIP_AFTER: UInt32 = 3


def unnamed_provider() -> ProviderId:
    """The default of `Settings.provider`, for settings no server has named a
    provider in: `unnamed` (Rust's `UNNAMED_PROVIDER`)."""
    return ProviderId(_checked="unnamed")


@fieldwise_init
struct LaunchMode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether a pool may spend money (`launch` in the pool's table)."""

    var _v: UInt8

    # The pool checks and shows what it would launch, and launches nothing.
    comptime Plan = LaunchMode(_v=0)
    # The pool launches.
    comptime Live = LaunchMode(_v=1)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Plan")
        else:
            writer.write("Live")


@fieldwise_init
struct Health(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What the pool's background checks say. Only `Available` lets a launch
    through; a pool in any state still scales down."""

    var _v: UInt8

    # The first full check pass has not finished.
    comptime Checking = Health(_v=0)
    # The checks pass.
    comptime Available = Health(_v=1)
    # A check fails.
    comptime Unavailable = Health(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Checking")
        elif self._v == 1:
            writer.write("Available")
        else:
            writer.write("Unavailable")


def _same_strings(a: Optional[List[String]], b: Optional[List[String]]) -> Bool:
    """Whether both are absent, or both hold the same texts in the same
    order."""
    if not a and not b:
        return True
    if not a or not b:
        return False
    var left = a.value().copy()
    var right = b.value().copy()
    if len(left) != len(right):
        return False
    for i in range(len(left)):
        if left[i] != right[i]:
            return False
    return True


@fieldwise_init
struct ProviderSettings(Copyable, Movable, Equatable):
    """One machine provider of a pool after its first (`Settings.later`), with
    the `provider_limits` the pool gives it. Each field means what the field
    of the same name means for the first provider in `Settings`."""

    # The provider, as pass 2 names it.
    var provider: ProviderId
    # Its provider kind, such as `lambdalabs`: the key of the totals of its kind.
    var kind: String
    # Its share of the pool. None: no share of its own.
    var share: Optional[UInt32]
    # The instance types it may launch for the pool. None: any.
    var allowed_instance_types: Optional[List[String]]
    # The highest price per hour, in cents, it may launch at for the pool.
    # None: any.
    var max_price_cents_per_hour: Optional[UInt64]
    # How long one of its instance types is passed over after a `quota`
    # refusal, in nanoseconds.
    var quota_backoff: UInt64
    # How far below its offer a hello may be, in percent.
    var size_tolerance_percent: UInt8
    # How long one of its offers cools down after a hello that did not match
    # it, in nanoseconds.
    var offer_cooldown: UInt64

    @staticmethod
    def new(var provider: ProviderId, kind: String) -> Self:
        """The provider `provider` of kind `kind` with no share, no limits and
        the defaults of `Settings.new` for its timings and tolerance."""
        return Self(
            provider=provider^,
            kind=kind.copy(),
            share=Optional[UInt32](),
            allowed_instance_types=Optional[List[String]](),
            max_price_cents_per_hour=Optional[UInt64](),
            quota_backoff=QUOTA_BACKOFF,
            size_tolerance_percent=SIZE_TOLERANCE_PERCENT,
            offer_cooldown=OFFER_COOLDOWN,
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.provider == other.provider
            and self.kind == other.kind
            and same_optional(self.share, other.share)
            and _same_strings(self.allowed_instance_types, other.allowed_instance_types)
            and same_optional(self.max_price_cents_per_hour, other.max_price_cents_per_hour)
            and self.quota_backoff == other.quota_backoff
            and self.size_tolerance_percent == other.size_tolerance_percent
            and self.offer_cooldown == other.offer_cooldown
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Settings(Copyable, Movable, Equatable):
    """The settings of one elastic pool. Money is in the smallest part of the
    pool's price unit (US cents), as offers carry it. Every duration is in
    nanoseconds."""

    # The pool's name. It becomes part of each acquire id, so it must be a
    # valid id (1 to 64 letters, digits, `.`, `_` or `-`); a pool whose name is
    # not launches nothing and shows `Blocked.PoolName`.
    var pool: String
    # Whether the pool launches.
    var launch: LaunchMode
    # The most machines the pool may hold at once: records that count, orphans
    # included.
    var max_instances: Int
    # The most the held machines and one more may cost per hour.
    var max_spend_per_hour: UInt64
    # The most the machines launched in the last 24 hours and one more may
    # cost, over their billed time.
    var max_spend_per_day: UInt64
    # How long a registered host holds no lease and no run before it is drained.
    var idle: UInt64
    # How long a launched machine may take to say hello, counted from the
    # launch. A machine is given up on at this time only if the registry has
    # also not shown its host on complete views for a third of it (`boot_hold`).
    var boot_timeout: UInt64
    # How long the pool launches nothing after a boot failure or a `denied` or
    # `shape` refusal.
    var boot_fail_cooldown: UInt64
    # The longest that cooldown grows to: it doubles with each failure in a
    # row, from `boot_fail_cooldown`, and stops here (never below
    # `boot_fail_cooldown` itself).
    var boot_fail_cooldown_max: UInt64
    # How long a machine's host must be heard from, unbroken, before the
    # machine ends the count of failures in a row.
    var boot_fail_reset_after: UInt64
    # How many failures in a row trip the pool to `Plan` until an operator
    # resets it; at least 1 (a smaller figure is read as 1).
    var boot_fail_trip_after: UInt32
    # How long an unanswered or unseen acquire is waited for before it is given
    # up on, and the least gap between the two clean lists that settle it.
    var unknown_hold: UInt64
    # The most launches one step makes.
    var max_step: Int
    # The longest a machine lives, counted from its launch. None for a pool
    # whose machines are bounded by idleness alone.
    var max_age: Optional[UInt64]
    # The least a machine lives before `idle` may drain it, counted from its
    # launch.
    var min_host_lifetime: UInt64
    # When the pool's go expires, if it does. At and after this instant the
    # pool is in `Plan` mode whatever `launch` says (`mode`).
    var live_until: Optional[Millis]
    # The provider kind of the pool, such as `lambdalabs`: the key of the totals
    # that apply to every pool of the kind. Empty for a pool in no kind.
    var kind: String
    # The server's ceiling on a lease's `max_wall`, if it has one. With
    # `max_age` it gives `lifetime`.
    var max_lease_wall: Optional[UInt64]
    # How long a whole-node lease may wait, pending, before its wall time
    # starts (the registry's prepare timeout). Part of `lifetime`.
    var prepare_timeout: UInt64
    # What `lifetime` adds beyond `max_age`, the ceiling, `prepare_timeout` and
    # `unknown_hold`.
    var lifetime_margin: UInt64
    # The pool's first machine provider, as pass 2 of placement names it;
    # `unnamed_provider()` until the server gives one.
    var provider: ProviderId
    # The provider's share of the pool: the most machines it may hold for the
    # pool at once. None: no share of its own.
    var provider_share: Optional[UInt32]
    # The instance types (offer ids) the pool may launch. None: any.
    var allowed_instance_types: Optional[List[String]]
    # The highest price per hour, in cents, the pool may launch at; an offer at
    # exactly this price is inside. None: any price.
    var max_price_cents_per_hour: Optional[UInt64]
    # How long, after the provider refused an acquire for `quota`, pass 2
    # passes over that instance type in that region.
    var quota_backoff: UInt64
    # How long a request waits before pass 2 asks again once every offer was
    # refused or passed over for it.
    var acquire_retry: UInt64
    # How far below the offer's CPU, memory and disk, in percent of each, the
    # shape a machine's hello announces may be and still match the offer.
    var size_tolerance_percent: UInt8
    # How long an offer is cooled down, keyed by (provider, instance type,
    # zone), after the hello of a machine acquired for it did not match it.
    var offer_cooldown: UInt64
    # The pool's machine providers after the first, in the order pass 2 walks
    # them. Empty by default: the pool has one provider.
    var later: List[ProviderSettings]

    @staticmethod
    def new(
        pool: String,
        max_instances: Int,
        max_spend_per_hour: UInt64,
        max_spend_per_day: UInt64,
    ) -> Self:
        """A pool in `Plan` mode with the design's defaults: `idle` 10
        minutes, `boot_timeout` 15 minutes, `boot_fail_cooldown` 10 minutes,
        `unknown_hold` 30 minutes, `max_step` 1, `quota_backoff` one hour,
        `acquire_retry` 60 seconds, `size_tolerance_percent` 10 and
        `offer_cooldown` one hour; `unnamed_provider()`, with no share and no
        `provider_limits` on its offers."""
        return Self(
            pool=pool.copy(),
            launch=LaunchMode.Plan,
            max_instances=max_instances,
            max_spend_per_hour=max_spend_per_hour,
            max_spend_per_day=max_spend_per_day,
            idle=10 * MINUTE_NS,
            boot_timeout=BOOT_TIMEOUT,
            boot_fail_cooldown=10 * MINUTE_NS,
            boot_fail_cooldown_max=BOOT_FAIL_COOLDOWN_MAX,
            boot_fail_reset_after=BOOT_FAIL_RESET_AFTER,
            boot_fail_trip_after=BOOT_FAIL_TRIP_AFTER,
            unknown_hold=30 * MINUTE_NS,
            max_step=1,
            max_age=Optional[UInt64](),
            min_host_lifetime=0,
            live_until=Optional[Millis](),
            kind=String(""),
            max_lease_wall=Optional[UInt64](),
            prepare_timeout=_PREPARE_TIMEOUT,
            lifetime_margin=_LIFETIME_MARGIN,
            provider=unnamed_provider(),
            provider_share=Optional[UInt32](),
            allowed_instance_types=Optional[List[String]](),
            max_price_cents_per_hour=Optional[UInt64](),
            quota_backoff=QUOTA_BACKOFF,
            acquire_retry=ACQUIRE_RETRY,
            size_tolerance_percent=SIZE_TOLERANCE_PERCENT,
            offer_cooldown=OFFER_COOLDOWN,
            later=List[ProviderSettings](),
        )

    def providers(self) -> List[ProviderSettings]:
        """The pool's machine providers, first to last: the first from the
        fields of these settings, then `later`."""
        var out = List[ProviderSettings]()
        out.append(
            ProviderSettings(
                provider=self.provider.copy(),
                kind=self.kind.copy(),
                share=self.provider_share,
                allowed_instance_types=self.allowed_instance_types.copy(),
                max_price_cents_per_hour=self.max_price_cents_per_hour,
                quota_backoff=self.quota_backoff,
                size_tolerance_percent=self.size_tolerance_percent,
                offer_cooldown=self.offer_cooldown,
            )
        )
        for each in self.later:
            out.append(each.copy())
        return out^

    def provider_of(self, provider: Optional[ProviderId]) -> ProviderSettings:
        """The pool's machine provider `provider`, or its first when it has
        none of that id: a record written before the pool had several
        providers names none, and is the first's."""
        var all = self.providers()
        var at = 0
        if provider:
            for i in range(len(all)):
                if all[i].provider == provider.value():
                    at = i
                    break
        return all[at].copy()

    def several(self) -> Bool:
        """Whether the pool has more than one machine provider, so that its
        records name theirs."""
        return len(self.later) > 0

    def lifetime(self) -> Optional[UInt64]:
        """The lifetime the cloud itself enforces on every machine of the pool,
        so that billing stops even if this scaler is dead: `max_age` +
        `max_lease_wall` + `prepare_timeout` + `unknown_hold` +
        `lifetime_margin`, in nanoseconds, each addition saturating. None
        unless both `max_age` and the ceiling are set."""
        if not self.max_age or not self.max_lease_wall:
            return Optional[UInt64]()
        var waits = saturating_add(self.prepare_timeout, self.unknown_hold)
        var after = saturating_add(
            saturating_add(self.max_lease_wall.value(), waits),
            self.lifetime_margin,
        )
        return Optional[UInt64](saturating_add(self.max_age.value(), after))

    def mode(self, now: Millis) -> LaunchMode:
        """The mode the pool is in at `now`: `launch`, except that a pool whose
        `live_until` has come is in `Plan`. The step and `launchable` ask this
        and never read `launch` alone."""
        if self.live_until:
            if now >= self.live_until.value():
                return LaunchMode.Plan
        return self.launch

    def aged(self, launched: Millis, now: Millis) -> Bool:
        """Whether a machine launched at `launched` has reached `max_age` at
        `now`."""
        if not self.max_age:
            return False
        return now.since(launched) >= self.max_age.value()

    def boot_hold(self) -> UInt64:
        """How long a booting machine past `boot_timeout` must have been
        missing from complete registry views before it is given up on: a third
        of `boot_timeout` (5 minutes by default), and never more than
        `unknown_hold`."""
        var third = self.boot_timeout // 3
        if third < self.unknown_hold:
            return third
        return self.unknown_hold

    def __eq__(self, other: Self) -> Bool:
        if len(self.later) != len(other.later):
            return False
        for i in range(len(self.later)):
            if self.later[i] != other.later[i]:
                return False
        return (
            self.pool == other.pool
            and self.launch == other.launch
            and self.max_instances == other.max_instances
            and self.max_spend_per_hour == other.max_spend_per_hour
            and self.max_spend_per_day == other.max_spend_per_day
            and self.idle == other.idle
            and self.boot_timeout == other.boot_timeout
            and self.boot_fail_cooldown == other.boot_fail_cooldown
            and self.boot_fail_cooldown_max == other.boot_fail_cooldown_max
            and self.boot_fail_reset_after == other.boot_fail_reset_after
            and self.boot_fail_trip_after == other.boot_fail_trip_after
            and self.unknown_hold == other.unknown_hold
            and self.max_step == other.max_step
            and same_optional(self.max_age, other.max_age)
            and self.min_host_lifetime == other.min_host_lifetime
            and same_optional(self.live_until, other.live_until)
            and self.kind == other.kind
            and same_optional(self.max_lease_wall, other.max_lease_wall)
            and self.prepare_timeout == other.prepare_timeout
            and self.lifetime_margin == other.lifetime_margin
            and self.provider == other.provider
            and same_optional(self.provider_share, other.provider_share)
            and _same_strings(self.allowed_instance_types, other.allowed_instance_types)
            and same_optional(self.max_price_cents_per_hour, other.max_price_cents_per_hour)
            and self.quota_backoff == other.quota_backoff
            and self.acquire_retry == other.acquire_retry
            and self.size_tolerance_percent == other.size_tolerance_percent
            and self.offer_cooldown == other.offer_cooldown
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Blocked(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a pool launches nothing now, as the pool's status shows it."""

    var _v: UInt8

    # The pool's first check pass has not finished.
    comptime Checking = Blocked(_v=0)
    # A check fails.
    comptime Unavailable = Blocked(_v=1)
    # The pool is in `Plan` mode.
    comptime Plan = Blocked(_v=2)
    # The failure brake tripped the pool to `Plan` after too many failures in a
    # row, and an operator has not reset it.
    comptime Tripped = Blocked(_v=3)
    # The pool's name is not a valid id, so no acquire id can carry it.
    comptime PoolName = Blocked(_v=4)
    # The list of held machines failed, so what exists is not known.
    comptime ListFailed = Blocked(_v=5)
    # A boot failed lately.
    comptime BootFailed = Blocked(_v=6)
    # A provider answered that the account's limit was reached: shown for a
    # cooldown an earlier release wrote.
    comptime Quota = Blocked(_v=7)
    # A provider answered that the request was not made.
    comptime Denied = Blocked(_v=8)
    # A provider answered that the request does not fit anything it has.
    comptime Shape = Blocked(_v=9)
    # A launch the provider told to wait is waiting, so nothing new is launched
    # until its time.
    comptime Deferred = Blocked(_v=10)
    # The caller gave fewer random values than launches, or repeated one.
    comptime Entropy = Blocked(_v=11)
    # An offer of the catalog would serve a waiting request but has no price,
    # or a price of zero, so it is never launched.
    comptime Unpriced = Blocked(_v=12)
    # The pool holds `max_instances`, or every provider that could take the
    # launch holds its share.
    comptime MaxInstances = Blocked(_v=13)
    # One more machine would take the hourly spend over `max_spend_per_hour`.
    comptime MaxSpend = Blocked(_v=14)
    # One more machine would take the day's spend over `max_spend_per_day`.
    comptime MaxSpendDay = Blocked(_v=15)
    # One more machine would take the spend of all the pools, or of all the
    # pools of the provider kind, over a total.
    comptime MaxSpendTotal = Blocked(_v=16)

    def cap_name(self) -> Optional[String]:
        """The name `/v1/pools` shows for a cap: `Some` for the caps, None for
        the other reasons."""
        if self == Self.MaxInstances:
            return Optional[String]("max_instances")
        if self == Self.MaxSpend:
            return Optional[String]("max_spend")
        if self == Self.MaxSpendDay:
            return Optional[String]("max_spend_day")
        if self == Self.MaxSpendTotal:
            return Optional[String]("max_spend_total")
        return Optional[String]()

    def shown_name(self) -> Optional[String]:
        """The name `/v1/pools` shows for a reason it reports: a cap's name, or
        `brake` for a pool the failure brake tripped; None for the others."""
        if self == Self.Tripped:
            return Optional[String]("brake")
        return self.cap_name()

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        var names = List[String]()
        names.append("Checking")
        names.append("Unavailable")
        names.append("Plan")
        names.append("Tripped")
        names.append("PoolName")
        names.append("ListFailed")
        names.append("BootFailed")
        names.append("Quota")
        names.append("Denied")
        names.append("Shape")
        names.append("Deferred")
        names.append("Entropy")
        names.append("Unpriced")
        names.append("MaxInstances")
        names.append("MaxSpend")
        names.append("MaxSpendDay")
        names.append("MaxSpendTotal")
        writer.write(names[Int(self._v)])
