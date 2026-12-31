# =============================================================================
# cover.mojo: the second half of a step before the launches: which waiting
# requests are already covered, what to drain, undrain, retire and release.
#
# The port of crates/js-scaler/src/scale.rs up to `launch` (`Claims`,
# `launch_actions`, `launched_offer`, `hold_save_every`, `settle`,
# `hold_reserved`, `cover`, `drop_unwanted`, `undrain`, `heal_undrain`,
# `advance_draining`, `aged`, `drain_idle`, `release`); the launches are in
# `launch` and the end of the step in `finish`.
#
# Differences from Rust: free functions over a `Pass`, with the `Input` and the
# pool given as arguments; the waiting requests a function takes and returns
# are their positions in `Input.waiting`, where Rust passes references; the
# sets of `Claims` are sorted `List`s; durations are `UInt64` nanoseconds.
# =============================================================================

from js_elastic import Demand, HostRef, Offer
from js_sched.acquire import needs_acquire
from js_types import Accelerator, HostMark, HostState

from .hosts import track_silent
from .input import Input, PoolInput
from .millis import MINUTE_NS
from .ordered import set_contains, set_insert
from .passes import Pass, awaited, host_index, host_live
from .record import Phase, Record
from .settings import Settings
from .state import AcquirePlan, Action


struct Claims(Copyable, Movable):
    """What the requests of this step have already been matched to, one request
    to one host or record, across all the pools."""

    # The hosts matched, by name (a sorted set).
    var hosts: List[String]
    # The records matched, by position (a sorted set).
    var records: List[Int]

    def __init__(out self):
        """No claim."""
        self.hosts = List[String]()
        self.records = List[Int]()


# The most a restart may lose of the time the scaler observed a pending silent
# or missing time: the records are written at least this often, or a sixth of
# the shortest `unknown_hold` among the pools if that is less. Derived, not a
# setting.
comptime HOLD_SAVE_MOST: UInt64 = 5 * MINUTE_NS


def hold_save_every(input: Input) -> Optional[UInt64]:
    """How often the records are written while a silent or missing time is
    pending and nothing else changed. None when no pool is configured."""
    var least = Optional[UInt64]()
    for pool in input.pools:
        var each = pool.settings.unknown_hold // 6
        if each > HOLD_SAVE_MOST:
            each = HOLD_SAVE_MOST
        if not least or each < least.value():
            least = Optional[UInt64](each)
    return least


def is_coming(phase: Phase) -> Bool:
    """Whether a machine in `phase` is on its way and so covers a request that
    fits it: planned, launching, unresolved or booting."""
    return (
        phase == Phase.Planned
        or phase == Phase.Launching
        or phase == Phase.Unresolved
        or phase == Phase.Booting
    )


def fits(offer: Offer, demand: Demand) -> Bool:
    """Whether `offer` serves `demand`."""
    try:
        offer.fit(demand)
        return True
    except:
        return False


def launch_actions(record: Record, settings: Settings) -> List[Action]:
    """The actions that start a launch of `record` in the pool of `settings`:
    the acquire, to the provider the record names."""
    var out = List[Action]()
    if record.acquire:
        var provider = settings.provider_of(record.provider_id()).provider.copy()
        out.append(
            Action.Acquire(
                AcquirePlan(
                    acquire=record.acquire.value().copy(),
                    attempt=record.attempt,
                    pool=record.pool.copy(),
                    provider=provider^,
                    name=record.name.copy(),
                    offer=record.offer.to_offer(record.price_cents_per_hour),
                    lifetime=settings.lifetime(),
                )
            )
        )
    return out^


def launched_offer(record: Record, pool: PoolInput) -> Offer:
    """The offer `record` was launched from, as a request's fit judges it: the
    stored shape, and, when it holds no ISA level, the level the pool's catalog
    states now for the same offer in the same zone, of the provider that
    launched it. The records file does not keep the level
    (`StoredOffer.isa_level`), so a record read back after a restart has none;
    the level is a fact of the offer, which the catalog states again, so a
    machine still booting for a request that asked for a level keeps covering
    it. An offer the catalog no longer lists states no level, as before. The
    accelerator is restored the same way (`StoredOffer.accelerator_facts`): a
    record that holds none takes the catalog's accelerator for the offer when it
    spells the stored class and count."""
    # The offers of the provider that launched the machine: a record that names
    # none is the first provider's.
    var listed = Optional[Offer]()
    for each in pool.offers_of(record.provider_id()):
        if each.id == record.offer.id and each.zone == record.offer.zone:
            listed = Optional[Offer](each.copy())
            break
    var offer = record.offer.to_offer(0)
    var listed_accelerator = Optional[Accelerator]()
    if listed:
        if not offer.isa_level:
            offer.isa_level = listed.value().isa_level.copy()
        listed_accelerator = listed.value().accelerator.copy()
    offer.accelerator = record.offer.accelerator_with(listed_accelerator)
    return offer^


def aged(p: Pass, record: Record, settings: Settings) -> Bool:
    """Whether `record`'s machine has reached the pool's `max_age`, counted from
    its launch. The launch time is in the records, so a restart does not start
    it again, and the time the scaler was down counts: the cloud bills through
    it. A machine in a block that has not ended is not aged: the block is paid
    for, so it runs to its end."""
    return settings.aged(record.launched_at, p.now) and not record.block_running(
        p.now
    )


def settle(mut p: Pass, input: Input, pool: PoolInput, claims: Claims):
    """The second half of a step for one pool, once every request has been
    matched to what covers it: notes the silent hosts, takes back the hosts
    whose undrain was lost, finishes the drains, drains the idle and asks for
    every release."""
    track_silent(p, input, pool)
    _heal_undrain(p, input, pool, claims)
    _advance_draining(p, input, pool)
    _drain_idle(p, input, pool, claims)
    _release(p, pool)


def hold_reserved(p: Pass, input: Input, mut claims: Claims):
    """Holds for each reserved request (`Waiting.reserved`) what it is set aside
    for, before any request is matched: the host of that name, so that no other
    request is matched to it and it is not drained as idle, and the pool's
    machine on its way of that name, so that no other request counts it. A
    reserved request is matched to nothing else and gets no machine."""
    for request in input.waiting:
        if not request.reserved:
            continue
        var host = request.reserved.value().as_str()
        _ = set_insert(claims.hosts, host.copy())
        for i in range(len(p.records.instances)):
            ref record = p.records.instances[i]
            if is_coming(record.phase) and record.name == host:
                _ = set_insert(claims.records, i)
                break


def cover(
    p: Pass,
    input: Input,
    pool: PoolInput,
    waiting: List[Int],
    mut claims: Claims,
) -> List[Int]:
    """Matches requests greedily, in queue order, to a free host that fits and
    is not set aside, then to a machine on its way whose offer fits, or to a
    restored machine still awaited (its host has not said hello since the
    restart, `boot_timeout` not yet run from it) whose offer fits. A request
    left over is uncovered: it is the one pass 2 is asked about
    (`needs_acquire`). The hosts are every host of the pool, whichever machine
    provider brought them (a host the scaler did not launch included); a
    machine on its way counts only when the offer it was launched for fits the
    request."""
    ref name = pool.settings.pool
    var uncovered = List[Int]()
    for k in waiting:
        ref demand = input.waiting[k].demand
        var host = -1
        for h in range(len(input.hosts)):
            ref each = input.hosts[h]
            if each.pool != name or each.state != HostState.Live:
                continue
            if each.mark or each.busy:
                continue
            var condemned = False
            for record in p.records.instances:
                if record.name == each.id.as_str():
                    if record.condemned or aged(p, record, pool.settings):
                        condemned = True
            if condemned or set_contains(claims.hosts, each.id.as_str()):
                continue
            if each.shape and fits(each.shape.value(), demand):
                host = h
                break
        var found = -1
        for i in range(len(p.records.instances)):
            ref record = p.records.instances[i]
            if record.pool != name:
                continue
            if not (
                is_coming(record.phase)
                or awaited(p, input, record, pool.settings.boot_timeout)
            ):
                continue
            if set_contains(claims.records, i):
                continue
            if fits(launched_offer(record, pool), demand):
                found = i
                break
        # Pass 2 runs for the request only when neither can serve it (design
        # 5.6, step 5). The host is taken before the machine on its way.
        if needs_acquire(UInt(1 if host >= 0 else 0), UInt(1 if found >= 0 else 0)):
            uncovered.append(k)
            continue
        if host >= 0:
            _ = set_insert(claims.hosts, input.hosts[host].id.as_str())
        else:
            _ = set_insert(claims.records, found)
    return uncovered^


def drop_unwanted(mut p: Pass, input: Input, claims: Claims):
    """Forgets the launches the provider told to wait that no request waits for
    any more: no waiting request was matched to them. Nothing was sent for one,
    so its network key is forgotten and the record simply goes; kept, it would
    be retried at its time and launch a machine for nobody, or, in a pool that
    does not launch, stay counted for good.

    A record whose acquire id the provider holds an unresolved call for
    (`PoolInput.unresolved`) is kept even when nobody waits for it: an earlier
    call of the same acquire may have landed, so a machine may exist, and the
    retry at the record's time (the same acquire id, which the provider answers
    for what it launched) is what settles it. Dropped, the machine would show up
    later as an orphan.

    Runs once every request has been matched, before any record is added or
    removed, so the positions in `claims` still hold."""
    var unwanted = List[Int]()
    for i in range(len(p.records.instances)):
        ref record = p.records.instances[i]
        if record.phase != Phase.Planned or set_contains(claims.records, i):
            continue
        var unresolved = False
        for pool in input.pools:
            if pool.settings.pool == record.pool and record.acquire:
                for each in pool.unresolved:
                    if each == record.acquire.value():
                        unresolved = True
        if not unresolved:
            unwanted.append(i)
    for k in range(len(unwanted) - 1, -1, -1):
        p.clean_up(unwanted[k])
        _ = p.records.instances.pop(unwanted[k])


def undrain(
    mut p: Pass,
    input: Input,
    pool: PoolInput,
    uncovered: List[Int],
    mut claims: Claims,
) -> List[Int]:
    """Takes back a draining host that an uncovered request fits: reuse beats a
    launch. A registered host the registry still shows draining (an earlier
    undrain was lost) is taken back the same way, with no change to its
    record."""
    ref name = pool.settings.pool
    var left = List[Int]()
    for k in uncovered:
        ref demand = input.waiting[k].demand
        var hit = -1
        for i in range(len(p.records.instances)):
            ref record = p.records.instances[i]
            if record.pool != name:
                continue
            if not (record.phase == Phase.Draining or record.phase == Phase.Registered):
                continue
            if record.condemned or aged(p, record, pool.settings):
                continue
            if set_contains(claims.hosts, record.name):
                continue
            var at = host_index(input, record.name)
            if at < 0:
                continue
            ref host = input.hosts[at]
            if host.state != HostState.Live or not host.mark:
                continue
            if host.mark.value() != HostMark.Draining:
                continue
            if host.shape and fits(host.shape.value(), demand):
                hit = i
                break
        if hit >= 0:
            var host = p.records.instances[hit].name.copy()
            if p.records.instances[hit].phase == Phase.Draining:
                _ = p.go(hit, Phase.Registered)
            _ = set_insert(claims.hosts, host.copy())
            p.actions.append(Action.Undrain(host))
        else:
            left.append(k)
    return left^


def _heal_undrain(mut p: Pass, input: Input, pool: PoolInput, claims: Claims):
    """Undoes a drain the scaler took back and the registry never heard of: a
    registered host the registry shows draining is asked to undrain again, every
    step, until the mark is gone. Without this the host is marked, takes no
    work, is not idle (it has a mark) and is never released, yet is paid for."""
    var stuck = List[String]()
    for i in p.indices(pool.settings.pool):
        ref record = p.records.instances[i]
        if record.phase != Phase.Registered:
            continue
        var at = host_index(input, record.name)
        if at < 0:
            continue
        ref host = input.hosts[at]
        if host.state != HostState.Live or not host.mark:
            continue
        if host.mark.value() != HostMark.Draining:
            continue
        if set_contains(claims.hosts, record.name) or aged(p, record, pool.settings):
            continue
        stuck.append(record.name.copy())
    for name in stuck:
        p.actions.append(Action.Undrain(name))


def _advance_draining(mut p: Pass, input: Input, pool: PoolInput):
    """For each draining host whose mark the registry shows: ask `release_host`
    while it is quiet, take the host back if work has reached it."""
    for i in p.indices(pool.settings.pool):
        if p.records.instances[i].phase != Phase.Draining:
            continue
        var name = p.records.instances[i].name.copy()
        var at = host_index(input, name)
        if at < 0:
            continue
        ref host = input.hosts[at]
        if host.state != HostState.Live or not host.mark:
            continue
        if host.mark.value() != HostMark.Draining:
            continue
        # A busy host that reached `max_age` stays draining: the mark cuts no
        # work, and taking it back would let it live on.
        var retiring = aged(p, p.records.instances[i], pool.settings)
        if not host.busy:
            p.actions.append(Action.ReleaseHost(name))
        elif not retiring:
            _ = p.go(i, Phase.Registered)
            p.actions.append(Action.Undrain(name))


def _drain_idle(mut p: Pass, input: Input, pool: PoolInput, claims: Claims):
    """Drains a registered host that has been quiet for `idle` (and has lived
    `min_host_lifetime`) and that no request is matched to. A condemned host is
    drained as soon as it is quiet. A host that reached `max_age` is retired,
    busy or not."""
    for i in p.indices(pool.settings.pool):
        if p.records.instances[i].phase != Phase.Registered:
            continue
        var name = p.records.instances[i].name.copy()
        var condemned = p.records.instances[i].condemned
        var launched = p.records.instances[i].launched_at
        var running = p.records.instances[i].block_running(p.now)
        if aged(p, p.records.instances[i], pool.settings):
            # Retired whether or not it is busy. A host the registry does not
            # hear from is left to the silence rules, and the cloud's lifetime.
            if host_live(input, name):
                _ = p.go(i, Phase.Draining)
                p.actions.append(Action.Retire(name))
            continue
        var at = host_index(input, name)
        var quiet = (
            at >= 0
            and input.hosts[at].state == HostState.Live
            and not input.hosts[at].mark
            and not input.hosts[at].busy
        )
        if quiet and not set_contains(claims.hosts, name):
            var since = p.now
            var held = p.quiet.get(name)
            if held:
                since = held.value()
            else:
                p.quiet.insert(name.copy(), p.now)
            var grown = p.now.since(launched) >= pool.settings.min_host_lifetime
            var ripe = (
                p.now.since(since) >= pool.settings.idle
                and grown
                and not running
            )
            if condemned or ripe:
                _ = p.go(i, Phase.Draining)
                # A condemned host is also marked for release at once: each
                # call is checked by the registry while the host is quiet, so no
                # work is cut.
                p.actions.append(Action.Drain(name))
                if condemned:
                    p.actions.append(Action.ReleaseHost(name))
            else:
                _ = set_insert(p.quiet_now, name^)


def _release(mut p: Pass, pool: PoolInput):
    """Asks for the release of every machine that is being released, every step,
    until a read by id says it is gone. A machine with no provider id cannot be
    released by id; that is refused and counted, never sent as an empty id."""
    var releasing = List[Int]()
    for i in range(len(p.records.instances)):
        ref record = p.records.instances[i]
        if record.pool == pool.settings.pool and record.phase == Phase.Releasing:
            releasing.append(i)
    for i in releasing:
        var host = p.records.instances[i].name.copy()
        var cloud_id = p.records.instances[i].cloud_id.copy()
        if cloud_id:
            p.actions.append(Action.Release(host, HostRef(cloud_id.value())))
        else:
            p.refused += 1
