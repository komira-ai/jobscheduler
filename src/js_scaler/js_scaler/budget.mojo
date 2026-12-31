# =============================================================================
# budget.mojo: the server-wide spend budgets: totals over all the pools of the
# server, or over all the pools of one provider kind, that a launch must hold
# beside the pool's own caps.
#
# The port of the types and `overrun` of crates/js-scaler/src/budget.rs; its
# `check` is in `budget_check`, which reads the step's `Input`, which holds
# `Budgets`.
#
# The pool's caps (`Settings`) count one pool's machines over the last 24
# hours. A day cap D allows 30 times D in a month left alone, and the exposure
# of a server is the sum of its pools' caps. A total counts the machines of
# every pool in its scope, over a longer or a different window, so one figure
# bounds what the operator can lose however many pools there are.
#
# Money is in cents, as the pool's caps are. A total only keeps a launch from
# being made (`Blocked.MaxSpendTotal`): it never drains or releases a machine,
# so a machine admitted under it runs to its own end and its cost can take the
# window past the figure; see `overrun`.
#
# Differences from Rust: `Totals` and `Budgets` are built with
# `Totals.default()` and `Budgets.default()`; a duration is `UInt64`
# nanoseconds.
# =============================================================================

from js_types.accel_vocab import same_optional

from .millis import NS_PER_MS, saturating_add
from .ordered import OrderedMap, map_eq


@fieldwise_init
struct Totals(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The totals of one scope. A key left None is not checked."""

    # The most the machines of the scope may cost over the last 24 hours, and
    # one more.
    var per_day: Optional[UInt64]
    # The most they may cost over the last 30 days (a rolling window, not a
    # calendar month), and one more.
    var per_month: Optional[UInt64]
    # The most they may cost since their pool's go, and one more: a budget that
    # a pool begins with its first launch after being switched to live and loses
    # when it is switched back or its `live_until` comes.
    var since_go: Optional[UInt64]

    @staticmethod
    def default() -> Self:
        """No total at all (Rust's `Totals::default()`)."""
        return Self(
            per_day=Optional[UInt64](),
            per_month=Optional[UInt64](),
            since_go=Optional[UInt64](),
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            same_optional(self.per_day, other.per_day)
            and same_optional(self.per_month, other.per_month)
            and same_optional(self.since_go, other.since_go)
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct Budgets(Copyable, Movable, Equatable):
    """The totals the server holds: one for the whole server and one for each
    provider kind that has any. A launch must hold the server's and those of the
    kind of the provider it is made by."""

    # Over every pool, and every record, including one of a pool this server no
    # longer has.
    var server: Totals
    # Over the pools that have a provider of a kind (`Settings.kind`,
    # `ProviderSettings.kind`), by kind.
    var kinds: OrderedMap[String, Totals]

    @staticmethod
    def default() -> Self:
        """No total at all (Rust's `Budgets::default()`)."""
        return Self(server=Totals.default(), kinds=OrderedMap[String, Totals]())

    def __eq__(self, other: Self) -> Bool:
        return self.server == other.server and map_eq(self.kinds, other.kinds)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def overrun(hourly: UInt64, lifetime_ns: UInt64, machines: UInt64) -> UInt64:
    """The most a window can pass its total by, in cents, when the admitted
    machines run to their ends: `hourly` (the pool's `max_spend_per_hour`, which
    bounds the price of what is held at any one time) for `lifetime_ns` (how
    long a machine runs after it is admitted).

    The bound holds only while two things do. `lifetime_ns` is
    `Settings.lifetime`, which is None unless the pool has both a `max_age` and
    a `max_lease_wall`; a pool without them has no bound at all, since a busy
    host is never retired. And the releases succeed: a machine the provider will
    not release, or one the cloud itself does not end, runs on and accrues past
    it.

    A launch is admitted when the window's cost plus the least the new machine
    costs (`boot_timeout` of it) is within the total, so after the last
    admission the machines held are all the window can still gain from. The
    rounding of each record up to a whole cent adds up to a cent for each
    machine counted in the window; `machines` is how many that can be."""
    var hour_ms = UInt64(3_600_000)
    var millis = lifetime_ns // NS_PER_MS
    var hours = (millis + hour_ms - 1) // hour_ms
    var cost = UInt128(hourly) * UInt128(hours)
    var capped = UInt64.MAX
    if cost <= UInt128(UInt64.MAX):
        capped = UInt64(cost)
    return saturating_add(capped, machines)
