# =============================================================================
# budget_check.mojo: whether one more machine may be launched under the
# server-wide totals.
#
# The port of `check` of crates/js-scaler/src/budget.rs.
#
# Differences from Rust: it answers `Optional[Blocked]`, `Blocked.MaxSpendTotal`
# or None for Ok; `settings` and `kind` are two arguments where Rust takes a
# pair, and `records` and `staged` likewise.
# =============================================================================

from .budget import Totals
from .caps import DAY, MONTH, least_cost, spent_since
from .input import Input
from .millis import Millis, saturating_add
from .record import Record
from .records import Records
from .settings import Blocked, Settings


def _member(input: Input, meta: Records, only: Optional[String], pool: String) -> Bool:
    """Whether `pool` is in the scope: always, for the server's; for a kind's, a
    pool is of the kind of each of its providers, so the machines of a pool of
    several kinds count in each of their totals, which is the cautious side. A
    pool the input no longer has is of the kind the records remember for it; one
    they know no kind for is of every kind, cautious too."""
    if not only:
        return True
    var kinds = input.kinds_of(pool)
    if kinds:
        for each in kinds.value():
            if each == only.value():
                return True
        return False
    var remembered = meta.pool_kinds.get(pool)
    if not remembered:
        return True
    return remembered.value() == only.value()


def _window(
    input: Input,
    meta: Records,
    only: Optional[String],
    now: Millis,
    from_: Millis,
    records: List[Record],
    staged: List[Record],
) -> UInt64:
    """What the machines of the scope have cost from `from_` on."""
    var sum = UInt64(0)
    for record in records:
        if _member(input, meta, only, record.pool):
            var timeout = input.boot_timeout(record.pool)
            sum = saturating_add(sum, spent_since(record, timeout, now, from_))
    for record in staged:
        if _member(input, meta, only, record.pool):
            var timeout = input.boot_timeout(record.pool)
            sum = saturating_add(sum, spent_since(record, timeout, now, from_))
    return sum


def _since_go(
    input: Input,
    meta: Records,
    only: Optional[String],
    now: Millis,
    records: List[Record],
    staged: List[Record],
) -> UInt64:
    """What the machines of the scope have cost since their pool's go: what the
    goes of the member pools settled, and what the records cost from the go of
    their pool on (nothing for a pool with no go)."""
    var sum = UInt64(0)
    for i in range(len(meta.go)):
        if _member(input, meta, only, meta.go.key_at(i)):
            sum = saturating_add(sum, meta.go.value_at(i).settled)
    for record in records:
        if _member(input, meta, only, record.pool):
            var go = meta.go.get(record.pool)
            if go:
                var timeout = input.boot_timeout(record.pool)
                sum = saturating_add(sum, spent_since(record, timeout, now, go.value().at))
    for record in staged:
        if _member(input, meta, only, record.pool):
            var go = meta.go.get(record.pool)
            if go:
                var timeout = input.boot_timeout(record.pool)
                sum = saturating_add(sum, spent_since(record, timeout, now, go.value().at))
    return sum


def check(
    input: Input,
    meta: Records,
    settings: Settings,
    kind: String,
    now: Millis,
    records: List[Record],
    staged: List[Record],
    price: UInt64,
) -> Optional[Blocked]:
    """Whether one more machine of `price` may be launched into the pool
    `settings` by a provider of `kind`, once `records` and the `staged` launches
    of the step are counted, against the server's totals and those of `kind`.
    Both must hold. Answers `Blocked.MaxSpendTotal` when a total of either scope
    would be passed, in the day, the month or since the go; None otherwise."""
    var least = least_cost(settings, price)
    var kind_totals = input.budgets.kinds.get(kind)
    for scope in range(2):
        var only = Optional[String]()
        var totals = input.budgets.server
        if scope == 1:
            only = Optional[String](kind.copy())
            totals = Totals.default()
            if kind_totals:
                totals = kind_totals.value()
        if totals.per_day:
            var spent = _window(input, meta, only, now, now.back(DAY), records, staged)
            if saturating_add(spent, least) > totals.per_day.value():
                return Optional[Blocked](Blocked.MaxSpendTotal)
        if totals.per_month:
            var spent = _window(input, meta, only, now, now.back(MONTH), records, staged)
            if saturating_add(spent, least) > totals.per_month.value():
                return Optional[Blocked](Blocked.MaxSpendTotal)
        if totals.since_go:
            var spent = _since_go(input, meta, only, now, records, staged)
            if saturating_add(spent, least) > totals.since_go.value():
                return Optional[Blocked](Blocked.MaxSpendTotal)
    return Optional[Blocked]()
