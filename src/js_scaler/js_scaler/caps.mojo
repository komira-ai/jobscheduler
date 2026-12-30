# =============================================================================
# caps.mojo: the caps (section 6.2, "Caps"), the nearest miss of the offers,
# and the billed time.
#
# The port of crates/js-scaler/src/caps.rs. The offer a launch takes is pass
# 2's (`pick`), not chosen here.
#
# Differences from Rust: durations are `UInt64` nanoseconds; `check` answers
# `Optional[Blocked]`, the cap it breaks, where Rust has `Result<(), Blocked>`
# (None is Ok); `holding` answers copies of the records where Rust borrows
# them; the 128-bit arithmetic of `cents` is `UInt128`; `nearest_miss` takes the
# offers as a list.
# =============================================================================

from js_elastic import Demand, Dimension, Offer

from .millis import DAY_NS, MINUTE_NS, Millis, NS_PER_MS, later_of, saturating_add
from .ordered import set_contains
from .record import Phase, Record
from .settings import Blocked, Settings

# The window of the day cap.
comptime DAY: UInt64 = DAY_NS

# The window of the monthly totals: 30 days, rolling. A calendar month would
# let a total be spent twice in a few days across the turn of the month, and
# would make the figure depend on a calendar and a time zone the scaler does not
# have; a rolling window holds at every instant.
comptime MONTH: UInt64 = 30 * DAY_NS


def _dimensions() -> List[Dimension]:
    """The order in which `Offer.fit` checks, which is how near a miss is."""
    var out = List[Dimension]()
    out.append(Dimension.Os)
    out.append(Dimension.Arch)
    out.append(Dimension.IsaLevel)
    out.append(Dimension.Exec)
    out.append(Dimension.CpuMillis)
    out.append(Dimension.MemoryBytes)
    out.append(Dimension.DiskBytes)
    out.append(Dimension.AcceleratorVendor)
    out.append(Dimension.AcceleratorModel)
    out.append(Dimension.AcceleratorCount)
    out.append(Dimension.AcceleratorMemory)
    out.append(Dimension.AcceleratorInterconnect)
    out.append(Dimension.AcceleratorFormFactor)
    return out^


def _depth(dimension: Dimension) -> Int:
    """How far down `Offer.fit`'s checks `dimension` is."""
    var all = _dimensions()
    for i in range(len(all)):
        if all[i] == dimension:
            return i
    return 0


def nearest_miss(offers: List[Offer], demand: Demand) -> Optional[Dimension]:
    """The dimension the offers miss by least, or None when one of them fits or
    there are none."""
    var best = Optional[Dimension]()
    for offer in offers:
        try:
            offer.fit(demand)
            return Optional[Dimension]()
        except miss:
            if not best or _depth(miss) >= _depth(best.value()):
                best = Optional[Dimension](miss)
    return best


def cents(price: UInt64, time_ns: UInt64) -> UInt64:
    """What `price` per hour costs for `time_ns`, rounded up to whole minutes
    and then to a whole cent."""
    var millis = time_ns // NS_PER_MS
    var minute_ms = MINUTE_NS // NS_PER_MS
    var minutes = (millis + minute_ms - 1) // minute_ms
    var cost = (UInt128(price) * UInt128(minutes) + 59) // 60
    if cost > UInt128(UInt64.MAX):
        return UInt64.MAX
    return UInt64(cost)


def least_cost(settings: Settings, price: UInt64) -> UInt64:
    """The least a machine of `price` costs: a boot that fails runs to
    `boot_timeout`."""
    var time = settings.boot_timeout
    if time < MINUTE_NS:
        time = MINUTE_NS
    return cents(price, time)


def billed_until(record: Record, boot_timeout: UInt64, now: Millis) -> Millis:
    """The last instant a record is billed to: when it was confirmed gone, or
    now while it counts and runs; never before the least it is billed for. A
    launch still waiting for its time, and a record that no longer counts and
    has no end, are billed the least and nothing more. A refused acquire is
    billed nothing.

    The least is a minute, and for a boot that never said hello (a failed boot,
    an acquire never seen, a launch waiting) `boot_timeout`. `boot_timeout` is
    that of the record's pool."""
    var least = boot_timeout
    if record.phase == Phase.Refused:
        least = 0
    elif record.phase == Phase.Orphan or record.registered:
        least = MINUTE_NS
    elif least < MINUTE_NS:
        least = MINUTE_NS
    var end = now
    if record.phase == Phase.Planned or not record.counts():
        end = record.launched_at
    if record.gone_at:
        end = record.gone_at.value()
    return later_of(end, record.launched_at.plus(least))


def spent_since(record: Record, boot_timeout: UInt64, now: Millis, from_: Millis) -> UInt64:
    """What a record has cost from `from_` on: its stored price over the part of
    its billed time (see `billed_until`) that lies after `from_` and after its
    launch, rounded up to whole minutes and then a whole cent. A machine that
    still runs keeps accruing, and one that ended before `from_` costs
    nothing."""
    var until = billed_until(record, boot_timeout, now)
    var start = later_of(record.launched_at, from_)
    return cents(record.price_cents_per_hour, until.since(start))


def _spent(record: Record, settings: Settings, now: Millis) -> UInt64:
    """What a record has cost inside the last 24 hours. A machine that still
    runs keeps accruing, so a long-lived or stuck one goes on eating the day
    cap, and one that ended more than a day ago costs nothing."""
    return spent_since(record, settings.boot_timeout, now, now.back(DAY))


def holding(
    settings: Settings,
    records: List[Record],
    staged: List[Record],
    freed: List[String],
) -> List[Record]:
    """The machines the pool holds against its caps: its records and the
    launches this step staged that count, less those named in `freed` (a sorted
    set). Pass 2 counts the provider's machines by the same rule."""
    var out = List[Record]()
    for record in records:
        if _held(record, settings, freed):
            out.append(record.copy())
    for record in staged:
        if _held(record, settings, freed):
            out.append(record.copy())
    return out^


def _held(record: Record, settings: Settings, freed: List[String]) -> Bool:
    return (
        record.pool == settings.pool
        and record.counts()
        and not set_contains(freed, record.name)
    )


def check(
    settings: Settings,
    now: Millis,
    records: List[Record],
    staged: List[Record],
    freed: List[String],
    price: UInt64,
) -> Optional[Blocked]:
    """Whether one more machine of `price` may be launched into the pool.

    `records` are the pool's machines, `staged` the launches this step has
    already made, and `freed` (a sorted set) the names of machines that count as
    free because they are idle and would be released. Answers the first cap it
    breaks: instances, then spend per hour, then spend per day; None when all
    hold."""
    var held = holding(settings, records, staged, freed)
    var hourly = UInt64(0)
    for record in held:
        hourly = saturating_add(hourly, record.price_cents_per_hour)
    var day = UInt64(0)
    for record in records:
        if record.pool == settings.pool:
            day = saturating_add(day, _spent(record, settings, now))
    for record in staged:
        if record.pool == settings.pool:
            day = saturating_add(day, _spent(record, settings, now))
    if not (len(held) < settings.max_instances):
        return Optional[Blocked](Blocked.MaxInstances)
    if not (saturating_add(hourly, price) <= settings.max_spend_per_hour):
        return Optional[Blocked](Blocked.MaxSpend)
    if not (saturating_add(day, least_cost(settings, price)) <= settings.max_spend_per_day):
        return Optional[Blocked](Blocked.MaxSpendDay)
    return Optional[Blocked]()
