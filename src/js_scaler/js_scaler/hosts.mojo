# =============================================================================
# hosts.mojo: the second half of reconciling a pool: what the registry shows of
# the hosts of its machines.
#
# The port of the part of crates/js-scaler/src/pass.rs from `apply_hosts` on
# (`on_hello`, `on_mismatch`, `counted_since`, `on_boot_wait`, `on_held`,
# `on_silent`, `on_forgotten`, `on_mark`, `track_silent`).
#
# Differences from Rust: free functions over a `Pass`, with the `Input` and the
# pool given as arguments; a host is found by its position in `Input.hosts`.
# =============================================================================

from js_types import HostMark, HostState

from .brake import cool, credit
from .hello import HelloDimension
from .input import HostFacts, Input, PoolInput
from .millis import Millis
from .passes import Pass, host_index
from .record import Phase
from .records import CooldownReason, OfferCooldown
from .state import Action
from .verify import Verdict, verify_hello


def apply_hosts(mut p: Pass, input: Input, pool: PoolInput):
    """Reads what the registry shows of each host of the pool's machines into
    the records, and credits the hosts that are heard from."""
    for i in p.indices(pool.settings.pool):
        var at = host_index(input, p.records.instances[i].name)
        var heard = False
        if at >= 0:
            heard = (
                input.hosts[at].state == HostState.Live
                and input.hosts[at].heard_since_hello
            )
        var phase = p.records.instances[i].phase
        if heard:
            p.records.instances[i].seen_live = True
        if phase == Phase.Booting:
            if at >= 0:
                _on_hello(p, pool, i, input.hosts[at])
            else:
                _on_boot_wait(p, input, pool, i)
        elif phase == Phase.Registered or phase == Phase.Draining:
            _on_held(p, input, pool, i, at)
        credit(p, pool, i, heard)


def _on_hello(mut p: Pass, pool: PoolInput, i: Int, host: HostFacts):
    """The first hello of a booting machine, judged against the offer stored for
    its acquire (design 5.6.1, step 6, `verify_hello`). A host the registry
    shows has said hello whatever it has done since, so one that is silent now
    is judged too; if it was never heard from after its hello and books
    nothing, `on_silent` then releases it at `boot_timeout`.

    Three cases are kept apart:

    - the host's shape is not known (`HostFacts.shape` is None: the registry has
      not heard it since a restart): the machine is registered and nothing is
      judged;
    - the record holds no offer (`StoredOffer.nothing`): the registry already
      held the hello to the pool's capabilities, so the machine is registered,
      nothing more is judged, and the record is named in `State.unverified` for
      the shell to log;
    - otherwise the hello is compared with the offer: a match registers the
      machine, a mismatch is `on_mismatch`."""
    var provider = pool.settings.provider_of(p.records.instances[i].provider_id())
    var tolerance = provider.size_tolerance_percent
    var verdict = Verdict.Match()
    if host.shape:
        if p.records.instances[i].offer.is_recorded():
            verdict = verify_hello(
                p.records.instances[i].offer, host.shape.value(), tolerance
            )
        else:
            p.unverified.append(p.records.instances[i].name.copy())
    p.records.instances[i].registered = True
    if verdict.is_match():
        _ = p.go(i, Phase.Registered)
    else:
        _on_mismatch(p, pool, i, verdict.failed.copy())


def _on_mismatch(
    mut p: Pass, pool: PoolInput, i: Int, var failed: List[HelloDimension]
):
    """A hello that did not match its offer in the dimensions `failed`, in one
    step: the record is condemned and its release started (the shell marks the
    host ending once the records are saved, so the registry books nothing more
    on it; the provider is told to terminate the machine at every step until it
    is gone, and the shell holds that call while the host still holds work);
    the offer is cooled down for `offer_cooldown` from now, keyed by (provider,
    instance type, zone), in the records saved with the release; and the pool is
    cooled as for a failed boot, which counts toward its brake."""
    ref settings = pool.settings
    p.records.instances[i].condemned = True
    # Only a booting record is judged, and `Booting -> Releasing` is a
    # transition of the state machine, so the release always starts.
    _ = p.start_release(i)
    var provider = settings.provider_of(p.records.instances[i].provider_id())
    var entry = OfferCooldown(
        provider=provider.provider.as_str(),
        offer=p.records.instances[i].offer.id.copy(),
        zone=p.records.instances[i].offer.zone.copy(),
        until=p.now.plus(provider.offer_cooldown),
        pool=p.records.instances[i].pool.copy(),
        host=p.records.instances[i].name.copy(),
        failed=failed^,
    )
    p.records.cool_offer(entry.copy())
    p.mismatched.append(entry^)
    cool(p, settings, CooldownReason.BootFailed)


def _counted_since(p: Pass, input: Input, seen: Optional[Millis]) -> Optional[Millis]:
    """The instant a count of complete views that miss something began, given
    the instant it began at an earlier step. A count starts at the first
    complete view; an incomplete view proves nothing either way, so it leaves a
    count that has begun as it was and starts none. The caller drops the count
    at any step on which the host is shown."""
    if seen:
        return seen
    if input.registry_complete:
        return Optional[Millis](p.now)
    return Optional[Millis]()


def _on_boot_wait(mut p: Pass, input: Input, pool: PoolInput, i: Int):
    """A machine that has not said hello is given up on `boot_timeout` after
    its launch, the instant its launch was recorded, and only once its host has
    also been unheard from on complete registry views for the pool's boot hold
    (`Settings.boot_hold`). A hello shows the host and ends the count. The hold
    is what keeps a machine launched before a restart, whose agent is waiting to
    retry against a registry that has just loaded, from being given up on at the
    first complete view; on an incomplete view its host may have said hello and
    be holding work. The machine is held and counted until then. A host that
    said hello and was never heard from again is not this case: see
    `on_silent`."""
    var name = p.records.instances[i].name.copy()
    var waited = p.now.since(p.records.instances[i].launched_at)
    var since = _counted_since(p, input, p.unheard.get(name))
    if since:
        p.unheard_now.insert(name^, since.value())
    var due = waited >= pool.settings.boot_timeout and input.registry_complete
    if due:
        due = False
        if since:
            due = p.now.since(since.value()) >= pool.settings.boot_hold()
    if due:
        _ = p.start_release(i)
        cool(p, pool.settings, CooldownReason.BootFailed)


def _on_held(mut p: Pass, input: Input, pool: PoolInput, i: Int, at: Int):
    """A registered or draining machine and what the registry shows of its host
    (`at`, its position among the hosts, or -1).

    - A live host: its mark is read back (`on_mark`).
    - A host the provider says it no longer has (`not_found`) and the registry
      does not hear from: forgotten and removed, and gone.
    - A host the registry no longer shows: it forgot it (`forget_lost`), so it
      holds no lease, and the machine is still billed and still counted; it is
      released.
    - A host the registry shows but does not hear from: held and counted while
      the registry still holds its leases (`on_silent`)."""
    var name = p.records.instances[i].name.copy()
    var not_found = False
    for each in input.not_found:
        if each == name:
            not_found = True
    if at >= 0 and input.hosts[at].state == HostState.Live:
        _on_mark(p, i, input.hosts[at].mark)
    elif not_found:
        _ = p.start_release(i)
        p.confirm_gone(i)
    elif at < 0:
        _on_forgotten(p, input, pool, i, name)
    else:
        _on_silent(p, input, pool, i, input.hosts[at])


def _on_silent(mut p: Pass, input: Input, pool: PoolInput, i: Int, host: HostFacts):
    """A registered or draining machine whose host the registry shows but does
    not hear from. It is held and counted, and `silent` says since when, until
    the host books nothing and has been silent for `unknown_hold`; only then
    does the machine cost money for nothing. A host that holds an allocation, a
    run or a stream, or is set aside for work (`Held`, `Reserved`, or a waiting
    request's reservation), is never released, whatever else the snapshot says;
    except that once no allocation is on the host (`HostFacts.lease_given_up`)
    the runs and streams it lists are stale and do not count, and only a mark or
    a reservation keeps it. Otherwise:

    - a registered host that has not been heard from since its hello
      (`HostFacts.heard_since_hello` false: its Welcome was lost, so it cannot
      heartbeat) and was never seen live and heard from on any step
      (`Record.seen_live`) is a failed boot: it is released `boot_timeout` after
      the launch and the boot-failure cooldown starts, as for a boot that never
      said hello. A host that was heard from once booted, so a re-hello after an
      agent restart (the registry starts its heartbeat count over) does not make
      it a failed boot. The rule reads `busy`, the mark and the waiting
      requests, and not `HostFacts.lease_given_up`: it relies on `busy`
      reflecting the allocation booked on the host. For a silent host
      `lease_given_up` is true when the host holds no allocation, which is what
      `not busy` already says, so reading it as well would add no case and would
      make the rule wait for a give-up it is meant to skip; the unknown-hold
      rules below are what read it. A draining host is not caught by this rule:
      it falls back to those rules, which wait for `unknown_hold`, the safe
      direction;
    - the registry marks the host `Releasing` (it booked nothing when it did):
      the machine is released and named in `silent_released` for the shell to
      log;
    - the registry's lease grace has given up the leases
      (`HostFacts.lease_given_up`): the host is drained and marked for release,
      as an idle one is, and the registry checks it is quiet when it runs those
      actions. Its mark is read back on a later step (`Releasing` above, or
      `Draining` again if the registry found it busy, when both are asked once
      more)."""
    var name = p.records.instances[i].name.copy()
    var hold = pool.settings.unknown_hold
    var ripe = False
    var since = p.silent.get(name)
    if since:
        ripe = p.now.since(since.value()) >= hold
    # A run a silent host lists is no work when no allocation is on the host: the
    # job can no longer report, and the registry keeps the listing until the host
    # is forgotten. Only a live allocation, or a mark, keeps the host.
    var requested = False
    for each in input.waiting:
        if each.reserved:
            if each.reserved.value() == host.id:
                requested = True
    var marked_work = False
    if host.mark:
        marked_work = host.mark.value() == HostMark.Held or host.mark.value() == HostMark.Reserved
    var working = (host.busy and not host.lease_given_up) or marked_work or requested
    var idle = not working
    var failed_boot = (
        not host.heard_since_hello
        and not p.records.instances[i].seen_live
        and p.records.instances[i].phase == Phase.Registered
        and p.now.since(p.records.instances[i].launched_at) >= pool.settings.boot_timeout
        and idle
    )
    if failed_boot:
        _ = p.start_release(i)
        cool(p, pool.settings, CooldownReason.BootFailed)
        return
    var due = ripe and idle
    var marked = False
    if host.mark:
        marked = host.mark.value() == HostMark.Releasing
    if not due:
        return
    if marked:
        _ = p.start_release(i)
        p.silent_released.append(name^)
    elif host.lease_given_up:
        if p.records.instances[i].phase == Phase.Registered:
            _ = p.go(i, Phase.Draining)
        p.actions.append(Action.Drain(name))
        p.actions.append(Action.ReleaseHost(name))


def _on_forgotten(mut p: Pass, input: Input, pool: PoolInput, i: Int, name: String):
    """A machine the registry does not show. It is released only when the view
    is complete and the machine has been missing from every complete view since
    one at least `unknown_hold` ago: the registry may have restarted or been
    read in part, and releasing on that would cut work. Any step on which the
    host is shown starts the count over; an incomplete view leaves it as it was
    and adds nothing to it. The time the count began is in the records, so it
    survives a restart of the scaler. Until then the machine is held and
    counted."""
    var since = _counted_since(p, input, p.missing.get(name))
    if since:
        p.missing_now.insert(name.copy(), since.value())
    var due = input.registry_complete
    if due:
        due = False
        if since:
            due = p.now.since(since.value()) >= pool.settings.unknown_hold
    if due:
        _ = p.start_release(i)


def _on_mark(mut p: Pass, i: Int, mark: Optional[HostMark]):
    """Reads the registry's mark on a live host back into its record.
    `Releasing` means the registry books nothing on the host and nothing clears
    the mark, so the machine is released, whatever the scaler had last done with
    it. For a draining record, a mark that is still `Draining` changes nothing,
    and any other means the drain did not take (the host was busy) or was
    undone, so the host is registered again."""
    var phase = p.records.instances[i].phase
    if mark:
        if mark.value() == HostMark.Releasing:
            _ = p.start_release(i)
            return
    if phase == Phase.Draining:
        if mark:
            if mark.value() == HostMark.Draining:
                return
        _ = p.go(i, Phase.Registered)


def track_silent(mut p: Pass, input: Input, pool: PoolInput):
    """Notes since when each registered or draining machine whose host the
    registry does not hear from, or does not show, has been silent."""
    for i in p.indices(pool.settings.pool):
        var phase = p.records.instances[i].phase
        var held = phase == Phase.Registered or phase == Phase.Draining
        var at = host_index(input, p.records.instances[i].name)
        var silent = at >= 0 and input.hosts[at].state != HostState.Live
        if silent and held:
            var name = p.records.instances[i].name.copy()
            var since = p.now
            var earlier = p.silent.get(name)
            if earlier:
                since = earlier.value()
            p.silent_now.insert(name^, since)
