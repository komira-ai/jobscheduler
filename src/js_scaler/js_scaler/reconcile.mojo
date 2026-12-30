# =============================================================================
# reconcile.mojo: the first half of a step for a pool: apply the provider's
# answers, the list of held machines and the notices to the pool's records.
#
# The port of the part of crates/js-scaler/src/pass.rs up to the hosts
# (`reconcile`, `apply_acquired`, `on_acquired`, `record_extras`, `on_refused`,
# `apply_released`, `confirm_gone`, `apply_list`, `on_listed`, `on_lost`,
# `apply_reclaimed`, `on_unlisted`, `clean_list`, `orphan_gone`, `adopt`); the
# hosts' part is in `hosts`.
#
# Differences from Rust: free functions over a `Pass`, with the `Input` and the
# pool given as arguments; a `Duration` is `UInt64` nanoseconds, and the
# provider's wait, which `Acquired.Deferred` states in milliseconds, is turned
# into nanoseconds before it is added to a `Millis`.
# =============================================================================

from js_elastic import (
    AcquireId,
    Acquired,
    Held,
    HostStatus,
    Instant,
    Offer,
    RefusalCode,
)
from js_types import ProviderId

from .block import end_of
from .brake import cool, strike
from .hosts import apply_hosts
from .input import AcquireResult, Input, PoolInput
from .millis import NS_PER_MS, Millis
from .passes import Pass, is_dead, listed
from .record import Phase, Record, StoredOffer
from .records import CooldownReason


def reconcile(mut p: Pass, input: Input, pool: PoolInput):
    """Applies the answers, the list and the hosts to the pool's records."""
    _apply_acquired(p, input, pool)
    _apply_released(p, input, pool)
    if pool.held:
        _apply_list(p, pool, pool.held.value())
    _apply_reclaimed(p, input, pool)
    apply_hosts(p, input, pool)
    for extra in p.extras.copy():
        p.records.instances.append(extra.copy())
    p.extras = List[Record]()


def _apply_acquired(mut p: Pass, input: Input, pool: PoolInput):
    for result in input.acquired:
        var found = -1
        for i in range(len(p.records.instances)):
            ref record = p.records.instances[i]
            if record.pool == pool.settings.pool and record.acquire:
                if record.acquire.value() == result.acquire:
                    found = i
                    break
        if found >= 0:
            _on_acquired(p, pool, found, result)


def _on_acquired(mut p: Pass, pool: PoolInput, i: Int, result: AcquireResult):
    # Pass 2 takes in an answer to an acquire still out; one for a record that
    # has moved on is a replay, and fails nothing over.
    if p.records.instances[i].phase == Phase.Launching:
        var offer = p.records.instances[i].offer.to_offer(
            p.records.instances[i].price_cents_per_hour
        )
        # The answer is charged to the provider the record was launched by.
        var provider = pool.settings.provider_of(
            p.records.instances[i].provider_id()
        )
        var refused = p.memory.answered(
            result.acquire,
            provider.provider,
            offer,
            result.answer,
            Instant.from_millis(p.now.as_millis()),
            provider.quota_backoff // NS_PER_MS,
        )
        if refused:
            p.refusals.append(refused.value().copy())
    ref answer = result.answer
    if answer.is_accepted():
        var failed = p.records.instances[i].phase == Phase.Failed
        var moved = False
        if failed:
            moved = p.start_release(i)
        else:
            moved = p.go(i, Phase.Booting)
        if moved:
            var held = answer.held.value().copy()
            p.records.instances[i].cloud_id = Optional[String](held.id.as_str())
            p.records.instances[i].ends_at = end_of(held)
            _record_extras(p, i, answer)
    elif answer.is_refused():
        _on_refused(p, pool, i, answer.refusal.value().code)
    elif answer.is_unknown():
        _ = p.go(i, Phase.Unresolved)
    elif result.attempt == p.records.instances[i].attempt:
        # A deferral answers one call. One for an earlier attempt than the
        # record's is a replay of an answer already acted on: planning the
        # launch again would send a second launch for a call that may have gone
        # out.
        if p.go(i, Phase.Planned):
            var wait_ns = UInt64.MAX
            if answer.wait_ms <= UInt64.MAX // NS_PER_MS:
                wait_ns = answer.wait_ms * NS_PER_MS
            p.records.instances[i].retry_at = Optional[Millis](p.now.plus(wait_ns))


def _record_extras(mut p: Pass, i: Int, answer: Acquired):
    """Records the machines an accepted launch named besides the one wanted, as
    the provider reported them: one it released is a gone record (billed like a
    boot that failed, which can only overstate), one it could not confirm
    released is an orphan that is counted until a list stops showing it. They
    carry the launch's pool, offer and price, and no acquire id or name, so a
    list matches them by the provider's id."""
    var launch = p.records.instances[i].copy()
    for extra in answer.extras:
        var released = extra.released.is_gone()
        var record = launch.copy()
        record.acquire = Optional[AcquireId]()
        record.name = String("")
        if released:
            record.phase = Phase.Gone
            record.gone_at = Optional[Millis](p.now)
        else:
            record.phase = Phase.Orphan
            record.gone_at = Optional[Millis]()
        record.since = p.now
        record.launched_at = p.now
        record.token_expires = Optional[Millis]()
        record.cloud_id = Optional[String](extra.id.as_str())
        record.retry_at = Optional[Millis]()
        record.attempt = 0
        record.registered = False
        record.condemned = False
        record.clean_lists = 0
        record.last_clean = Optional[Millis]()
        record.seen_live = False
        p.extras.append(record^)


def _on_refused(mut p: Pass, pool: PoolInput, i: Int, code: RefusalCode):
    """A refused acquire: the record is dropped. A `capacity` or `quota` answer
    is pass 2's to fail over from (`AcquireMemory.answered`, already taken in):
    neither cools the pool nor counts toward its brake. `denied` and `shape`
    cool the pool, as before."""
    if p.go(i, Phase.Refused):
        p.clean_up(i)
        if code == RefusalCode.Denied:
            cool(p, pool.settings, CooldownReason.Denied)
        elif code == RefusalCode.Shape:
            cool(p, pool.settings, CooldownReason.Shape)


def _apply_released(mut p: Pass, input: Input, pool: PoolInput):
    for result in input.released:
        var found = -1
        for i in range(len(p.records.instances)):
            ref record = p.records.instances[i]
            if record.pool == pool.settings.pool and record.name == result.host:
                found = i
                break
        if found >= 0 and result.answer.is_gone():
            p.confirm_gone(found)


def _apply_list(mut p: Pass, pool: PoolInput, held: List[Held]):
    for i in p.indices(pool.settings.pool):
        var matched = -1
        for k in range(len(held)):
            if listed(p.records.instances[i], held[k]):
                matched = k
                break
        if matched >= 0:
            _on_listed(p, pool, i, held[matched])
        else:
            _on_unlisted(p, pool, i)
    for each in held:
        _adopt(p, pool, each)


def _on_listed(mut p: Pass, pool: PoolInput, i: Int, held: Held):
    var before = p.records.instances[i].phase
    if not p.records.instances[i].cloud_id:
        p.records.instances[i].cloud_id = Optional[String](held.id.as_str())
    p.records.instances[i].ends_at = end_of(held)
    if before == Phase.Launching or before == Phase.Unresolved:
        _ = p.go(i, Phase.Booting)
    elif before == Phase.Failed:
        _ = p.start_release(i)
    var dead = is_dead(held.status)
    if before == Phase.Booting or before == Phase.Registered or before == Phase.Draining:
        if dead:
            _on_lost(p, pool, i, held.status == HostStatus.Preempted())
    elif before == Phase.Orphan:
        if dead:
            _orphan_gone(p, i)
        else:
            p.records.instances[i].clean_lists = 0
            p.records.instances[i].last_clean = Optional[Millis]()


def _on_lost(mut p: Pass, pool: PoolInput, i: Int, preempted: Bool):
    """A machine in `Booting`, `Registered` or `Draining` that the provider no
    longer runs (`preempted` when it took the machine back) is released. A boot
    that ended starts the cooldown. A host the provider took back (a spot
    preemption) after it booted counts toward the trip and the next cooldown's
    length, and starts none: the replacement launches at once. A machine in a
    block that has ended is released and nothing more: the cloud took it back
    as planned, in whatever phase it was."""
    var before = p.records.instances[i].phase
    _ = p.start_release(i)
    if p.records.instances[i].block_ended(p.now):
        return
    if before == Phase.Booting:
        cool(p, pool.settings, CooldownReason.BootFailed)
    elif preempted:
        _ = strike(p, pool.settings)


def _apply_reclaimed(mut p: Pass, input: Input, pool: PoolInput):
    """The machines the provider's notices said it reclaimed
    (`Input.reclaimed`), after the list: each takes the route of a machine the
    list shows preempted, so a machine both a notice and the list name is
    released and counted once."""
    for i in p.indices(pool.settings.pool):
        var phase = p.records.instances[i].phase
        var named = False
        if p.records.instances[i].cloud_id:
            for id in input.reclaimed:
                if id == p.records.instances[i].cloud_id.value():
                    named = True
        var held = phase == Phase.Booting or phase == Phase.Registered or phase == Phase.Draining
        if named and held:
            _on_lost(p, pool, i, True)


def _on_unlisted(mut p: Pass, pool: PoolInput, i: Int):
    var hold = pool.settings.unknown_hold
    var phase = p.records.instances[i].phase
    var waited = p.now.since(p.records.instances[i].since) >= hold
    if phase == Phase.Launching or phase == Phase.Unresolved:
        if waited:
            _ = p.go(i, Phase.Failed)
            p.clean_up(i)
            _clean_list(p, i, hold)
    elif phase == Phase.Failed:
        _clean_list(p, i, hold)
    elif phase == Phase.Orphan:
        _clean_list(p, i, hold)
        if p.records.instances[i].clean_lists >= 2:
            _orphan_gone(p, i)


def _clean_list(mut p: Pass, i: Int, hold: UInt64):
    """Counts a list that shows no instance of a failed acquire or of an orphan.
    Two of them, at least `hold` apart, settle it: a late list proves little,
    so one list that lacks a machine does not make it gone."""
    var now = p.now
    var lists = p.records.instances[i].clean_lists
    if lists == 0:
        p.records.instances[i].clean_lists = 1
        p.records.instances[i].last_clean = Optional[Millis](now)
    elif lists == 1:
        var last = p.records.instances[i].last_clean
        if last:
            if now.since(last.value()) >= hold:
                p.records.instances[i].clean_lists = 2


def _orphan_gone(mut p: Pass, i: Int):
    _ = p.go(i, Phase.Gone)
    p.records.instances[i].gone_at = Optional[Millis](p.now)


def _adopt(mut p: Pass, pool: PoolInput, held: Held):
    """A listed machine no record knows becomes an orphan of the provider that
    listed it (`PoolInput.listed_by`): counted at its offer's current price (or
    the whole hourly cap when the catalog has no price for it), reported and
    left alone. A record that is gone or was refused does not know it: a
    machine such a record described, listed running, is counted again as a new
    orphan and the old record keeps the time it was billed."""
    ref settings = pool.settings
    var known = False
    for record in p.records.instances:
        if (
            record.pool == settings.pool
            and record.phase != Phase.Gone
            and record.phase != Phase.Refused
            and listed(record, held)
        ):
            known = True
    if known or is_dead(held.status):
        return
    # The orphan is the provider's that listed it, and priced from that
    # provider's offers; a pool of several providers names it on the record.
    var provider = settings.provider.copy()
    var by = pool.listed_by.get(held.id.as_str())
    if by:
        provider = by.value().copy()
    var best = Optional[Offer]()
    for each in pool.offers_of(Optional[ProviderId](provider.copy())):
        if each.id == held.offer:
            var same_zone = each.zone == held.zone
            var best_same = False
            if best:
                best_same = best.value().zone == held.zone
            # `max_by_key` keeps the last of the greatest.
            if not best or same_zone or not best_same:
                best = Optional[Offer](each.copy())
    var price = settings.max_spend_per_hour
    var shape = StoredOffer.nothing(held.offer, held.zone)
    if best:
        shape = StoredOffer.from_offer(best.value())
        if best.value().price_cents_per_hour:
            var listed_price = best.value().price_cents_per_hour.value()
            if listed_price > 0:
                price = listed_price
    var acquire = Optional[AcquireId]()
    try:
        acquire = Optional[AcquireId](AcquireId.new(held.acquire))
    except:
        acquire = Optional[AcquireId]()
    var named = String("")
    if held.name:
        named = held.name.value()
    var named_provider = Optional[String]()
    if settings.several():
        named_provider = Optional[String](provider.as_str())
    p.records.instances.append(
        Record(
            pool=settings.pool.copy(),
            acquire=acquire^,
            name=named^,
            offer=shape^,
            price_cents_per_hour=price,
            phase=Phase.Orphan,
            since=p.now,
            launched_at=p.now,
            token_expires=Optional[Millis](),
            cloud_id=Optional[String](held.id.as_str()),
            retry_at=Optional[Millis](),
            attempt=0,
            gone_at=Optional[Millis](),
            registered=False,
            condemned=False,
            clean_lists=0,
            last_clean=Optional[Millis](),
            seen_live=False,
            ends_at=end_of(held),
            provider=named_provider^,
        )
    )
