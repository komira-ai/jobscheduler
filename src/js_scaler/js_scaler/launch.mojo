# =============================================================================
# launch.mojo: the launches of a step: why a pool may not launch now, the
# retries of launches the provider told to wait, and the launches for the
# requests nothing covers.
#
# The port of crates/js-scaler/src/scale.rs from `gate` to `stage` (`gate`,
# `deferred`, `retry_planned`, `launch`, `stage`).
#
# Differences from Rust: free functions over a `Pass`, with the `Input` and the
# pool given as arguments; the waiting requests a function takes and returns
# are their positions in `Input.waiting`; Rust's `Result<Record, Blocked>` of
# `stage` is the struct `Staged`; the 128 random bits of an acquire id are the
# 16 bytes of the draw, written as 32 lower-case hexadecimal digits.
# =============================================================================

from js_elastic import AcquireId, HostName, Offer

from .budget_check import check as check_budget
from .caps import check as check_caps, holding
from .cover import launch_actions
from .go import begin_go, note_kind
from .input import Input, PoolInput
from .millis import Millis
from .passes import Pass
from .pick import walk
from .record import Phase, Record, StoredOffer
from .records import CooldownReason
from .settings import Blocked, Health, LaunchMode, ProviderSettings, Settings
from .state import PlanLine


struct Staged(Movable):
    """The record of a launch `stage` made, or the cap that stops it."""

    # The record, when the launch may be made.
    var record: Optional[Record]
    # What stopped it, otherwise.
    var blocked: Optional[Blocked]

    def __init__(out self, var record: Optional[Record], blocked: Optional[Blocked]):
        self.record = record^
        self.blocked = blocked


def _gate(p: Pass, pool: PoolInput) -> Optional[Blocked]:
    """Why the pool may not launch now, other than its caps and a deferred
    launch."""
    if pool.health == Health.Checking:
        return Optional[Blocked](Blocked.Checking)
    if pool.health == Health.Unavailable:
        return Optional[Blocked](Blocked.Unavailable)
    if not pool.held:
        return Optional[Blocked](Blocked.ListFailed)
    var cooling = p.records.cooldowns.get(pool.settings.pool)
    if cooling:
        if cooling.value().until > p.now:
            var reason = cooling.value().reason
            if reason == CooldownReason.BootFailed:
                return Optional[Blocked](Blocked.BootFailed)
            if reason == CooldownReason.Quota:
                return Optional[Blocked](Blocked.Quota)
            if reason == CooldownReason.Denied:
                return Optional[Blocked](Blocked.Denied)
            return Optional[Blocked](Blocked.Shape)
    return Optional[Blocked]()


def _deferred(p: Pass, pool: String) -> Bool:
    """Whether a launch of the pool is waiting for the time the provider named:
    the pool launches nothing else until the clock passes it."""
    for record in p.records.instances:
        if record.pool == pool and record.phase == Phase.Planned:
            if record.retry_at:
                if record.retry_at.value() > p.now:
                    return True
    return False


def _retry_planned(mut p: Pass, input: Input, settings: Settings) -> Int:
    """Retries the launches the provider told to wait, once their time has come.
    A retry is a launch: it is checked against every cap again, with the
    machines of the pool other than itself, and one that does not fit stays
    planned and shows the cap. Returns how many were sent.

    A retry begins no go: it stages nothing, and the go is begun by the launch
    step. A pool that returns to live holding a `Planned` record retries it
    before the launch step, so that launch is outside any go and is bounded by
    the day and month totals only."""
    var due = List[Int]()
    for i in p.indices(settings.pool):
        ref record = p.records.instances[i]
        if record.phase == Phase.Planned and record.retry_at:
            if record.retry_at.value() <= p.now and len(due) < settings.max_step:
                due.append(i)
    var sent = 0
    for i in due:
        var others = List[Record]()
        for each in range(len(p.records.instances)):
            if each != i:
                others.append(p.records.instances[each].copy())
        var price = p.records.instances[i].price_cents_per_hour
        var provider = settings.provider_of(p.records.instances[i].provider_id())
        var nothing = List[Record]()
        var within = check_caps(settings, p.now, others, nothing, List[String](), price)
        if not within:
            within = check_budget(
                input, p.records, settings, provider.kind, p.now, others, nothing, price
            )
        if not within:
            _ = p.go(i, Phase.Launching)
            p.records.instances[i].launched_at = p.now
            p.records.instances[i].retry_at = Optional[Millis]()
            p.records.instances[i].attempt += 1
            var acts = launch_actions(p.records.instances[i], settings)
            for action in acts:
                p.actions.append(action.copy())
            sent += 1
        else:
            p.blocked.insert(settings.pool.copy(), within.value())
    return sent


def _hex_digits(bytes: List[UInt8]) -> String:
    """The bytes as lower-case hexadecimal digits, two for each."""
    var digits = String("0123456789abcdef").as_bytes()
    var out = List[UInt8]()
    for b in bytes:
        out.append(digits[Int(b >> 4)])
        out.append(digits[Int(b & 15)])
    return String(unsafe_from_utf8=Span(out))


def stage(
    p: Pass,
    input: Input,
    settings: Settings,
    provider: ProviderSettings,
    offer: Offer,
    staged: List[Record],
) -> Staged:
    """The record of a launch of `offer`, if the caps allow one more machine
    after the `staged` ones and the step has a fresh random value for its
    acquire id: the pool's name and the 128 bits in hex. A value that an
    existing record or a staged launch already used is a repeat, and is
    refused."""
    var price = UInt64(0)
    if offer.price_cents_per_hour:
        price = offer.price_cents_per_hour.value()
    var capped = check_caps(
        settings, p.now, p.records.instances, staged, List[String](), price
    )
    if capped:
        return Staged(Optional[Record](), capped)
    var budget = check_budget(
        input, p.records, settings, provider.kind, p.now, p.records.instances, staged, price
    )
    if budget:
        return Staged(Optional[Record](), budget)
    var draw = p.drawn + len(staged)
    if draw >= len(input.entropy):
        return Staged(Optional[Record](), Optional[Blocked](Blocked.Entropy))
    var acquire = AcquireId(_checked=String())
    try:
        acquire = AcquireId.new(
            String(settings.pool, "-", _hex_digits(input.entropy[draw]))
        )
    except:
        return Staged(Optional[Record](), Optional[Blocked](Blocked.PoolName))
    var repeat = False
    for record in p.records.instances:
        if record.acquire:
            if record.acquire.value() == acquire:
                repeat = True
    for record in staged:
        if record.acquire:
            if record.acquire.value() == acquire:
                repeat = True
    if repeat:
        return Staged(Optional[Record](), Optional[Blocked](Blocked.Entropy))
    var name = HostName.derive(input.scheduler, acquire).as_str()
    # A pool of one provider names none, so its records are those of before.
    var named = Optional[String]()
    if settings.several():
        named = Optional[String](provider.provider.as_str())
    return Staged(
        Optional[Record](
            Record(
                pool=settings.pool.copy(),
                acquire=Optional[AcquireId](acquire^),
                name=name^,
                offer=StoredOffer.from_offer(offer),
                price_cents_per_hour=price,
                phase=Phase.Launching,
                since=p.now,
                launched_at=p.now,
                token_expires=Optional[Millis](),
                cloud_id=Optional[String](),
                retry_at=Optional[Millis](),
                attempt=0,
                gone_at=Optional[Millis](),
                registered=False,
                condemned=False,
                clean_lists=0,
                last_clean=Optional[Millis](),
                seen_live=False,
                ends_at=Optional[Millis](),
                provider=named^,
            )
        ),
        Optional[Blocked](),
    )


def launch(
    mut p: Pass, input: Input, pool: PoolInput, uncovered: List[Int]
) -> List[Int]:
    """Launches, up to `max_step`, for the requests nothing covers. A pool in
    `Plan` mode records what it would launch and launches nothing, and retries
    nothing."""
    ref settings = pool.settings
    var asked = settings.mode(p.now) == LaunchMode.Live
    # A pool the brake tripped is in `Plan` until an operator resets it.
    var tripped = asked and p.records.tripped(settings.pool)
    var live = asked and not tripped
    var gated = _gate(p, pool)
    if gated:
        var shown = gated.value()
        if tripped:
            shown = Blocked.Tripped
        p.blocked.insert(settings.pool.copy(), shown)
        return uncovered.copy()
    var retried = 0
    if live:
        retried = _retry_planned(p, input, settings)
    if _deferred(p, settings.pool):
        p.blocked.insert(settings.pool.copy(), Blocked.Deferred)
        return uncovered.copy()
    var staged = List[Record]()
    var served = List[Int]()
    var left = List[Int]()
    var stopped = Optional[Blocked]()
    var held_back = Optional[Blocked]()
    # The go begins before anything is staged, so that the budget since the go
    # counts the launches staged in this step (with `max_step` above one, the
    # second is checked against the first); it is taken back if nothing is
    # staged.
    var fresh = live and not p.records.go.contains(settings.pool)
    if fresh:
        begin_go(p, settings.pool)
    var now = p.now
    for k in uncovered:
        var room = not stopped and retried + len(staged) < settings.max_step
        var machines = holding(settings, p.records.instances, staged, List[String]())
        var decided = walk(
            pool,
            input.waiting[k].id,
            input.waiting[k].demand,
            machines,
            p.memory,
            now,
        )
        if not held_back and decided.shown:
            held_back = decided.shown
        if decided.is_ok() and room:
            var made = stage(
                p, input, settings, decided.provider.value(), decided.offer.value(), staged
            )
            if made.record:
                staged.append(made.record.take())
                served.append(k)
            else:
                stopped = made.blocked
                left.append(k)
        else:
            left.append(k)
    if not stopped:
        stopped = held_back
    if fresh and len(staged) == 0:
        _ = p.records.go.remove(settings.pool)
    if live:
        if stopped:
            p.blocked.insert(settings.pool.copy(), stopped.value())
        p.drawn += len(staged)
        if len(staged) > 0:
            note_kind(p, settings)
        # Each staged launch carries the acquire id `stage` minted for it.
        for at in range(len(staged)):
            if staged[at].acquire:
                p.memory.launched(input.waiting[served[at]].id, staged[at].acquire.value())
        for at in range(len(staged)):
            p.launched.insert(staged[at].name.copy(), input.waiting[served[at]].id.copy())
        for record in staged:
            var acts = launch_actions(record, settings)
            for action in acts:
                p.actions.append(action.copy())
            p.records.instances.append(record.copy())
    else:
        var shown = Blocked.Plan
        if tripped:
            shown = Blocked.Tripped
        p.blocked.insert(settings.pool.copy(), shown)
        for at in range(len(staged)):
            p.plan.append(
                PlanLine(
                    pool=settings.pool.copy(),
                    request=input.waiting[served[at]].id.copy(),
                    offer=staged[at].offer.id.copy(),
                    zone=staged[at].offer.zone.copy(),
                    price_cents_per_hour=staged[at].price_cents_per_hour,
                )
            )
    return left^
