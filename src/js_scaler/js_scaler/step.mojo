# =============================================================================
# step.mojo: the scaler's step: the pure rule that matches waiting demand to
# elastic pools by their offers, launches machines within the caps, and drains
# and releases the idle ones; and `launchable`.
#
# The port of `step` and `launchable` of crates/js-scaler/src/lib.rs (its long
# header, which says what a step decides, is the header of the Rust crate and
# is not repeated: the rules are those of the modules this one calls).
#
# `step` takes the previous `State`, one `Input` snapshot and the time now, and
# returns the next `State` and the `Action`s to run. The same state and input
# give the same answer. It reads no clock and does no I/O. The first action of a
# step that changed the records is `Action.Save`: all of `Records`, written as
# one file before the next action runs.
#
# Differences from Rust: `step` returns the struct `Stepped`; the sets and maps
# are the sorted lists and maps of `ordered`; the requests waiting are
# positions in `Input.waiting`.
# =============================================================================

from js_elastic import Demand
from js_types import HostMark, HostState

from .brake import reset_brakes
from .budget_check import check as check_budget
from .caps import check as check_caps, holding
from .cover import Claims, cover, drop_unwanted, hold_reserved, settle, undrain
from .finish import Stepped, finish
from .go import end_go
from .input import Input
from .launch import launch
from .millis import Millis
from .ordered import set_insert
from .passes import Pass, host_index
from .pick import decide
from .reconcile import reconcile
from .record import Phase, Record
from .settings import Health, LaunchMode
from .state import State


def step(var state: State, input: Input, now: Millis) -> Stepped:
    """One step of the scaler at `now`: applies the provider's answers, the
    lists and the hosts' hellos to `state`, then decides what to drain, release
    and launch."""
    var before = state.records.copy()
    var p = Pass(state^, now)
    p.records.forget_cooled_offers(now)
    reset_brakes(p, input.brake_resets)
    end_go(p, input)
    for pool in input.pools:
        reconcile(p, input, pool)
    # Every request is matched to what covers it, in every pool, before any pool
    # launches: a request a later pool's host or machine on its way covers gets
    # nothing from an earlier one.
    var claims = Claims()
    hold_reserved(p, input, claims)
    var waiting = List[Int]()
    for k in range(len(input.waiting)):
        if not input.waiting[k].reserved:
            waiting.append(k)
    for pool in input.pools:
        waiting = cover(p, input, pool, waiting, claims)
        waiting = undrain(p, input, pool, waiting, claims)
    drop_unwanted(p, input, claims)
    var uncovered = waiting.copy()
    for pool in input.pools:
        settle(p, input, pool, claims)
        waiting = launch(p, input, pool, waiting)
    return finish(p^, input, before, uncovered)


def launchable(state: State, input: Input, now: Millis, demand: Demand) -> Bool:
    """Whether a request for `demand` could be served by launching a machine
    now: some pool is live and available, pass 2 picks an offer of it (the same
    pick a step stages), and the caps allow one more machine once the idle hosts
    that would be released count as free. A request it refuses would wait on a
    pool that cannot launch. A pool cooling off after a failure still answers
    yes: the request waits."""
    for pool in input.pools:
        ref settings = pool.settings
        var idle = List[String]()
        for record in state.records.instances:
            if record.pool != settings.pool:
                continue
            if not (record.phase == Phase.Registered or record.phase == Phase.Draining):
                continue
            var at = host_index(input, record.name)
            if at < 0:
                continue
            ref host = input.hosts[at]
            var unmarked = not host.mark
            if host.mark:
                unmarked = host.mark.value() == HostMark.Draining
            if host.state == HostState.Live and not host.busy and unmarked:
                _ = set_insert(idle, record.name.copy())
        var nothing = List[Record]()
        var machines = holding(settings, state.records.instances, nothing, idle)
        var decided = decide(pool, demand, machines)
        var within = False
        if decided.is_ok():
            var price = UInt64(0)
            if decided.offer.value().price_cents_per_hour:
                price = decided.offer.value().price_cents_per_hour.value()
                var capped = check_caps(
                    settings, now, state.records.instances, nothing, idle, price
                )
                var budget = check_budget(
                    input,
                    state.records,
                    settings,
                    decided.provider.value().kind,
                    now,
                    state.records.instances,
                    nothing,
                    price,
                )
                within = not capped and not budget
        if (
            pool.health == Health.Available
            and settings.mode(now) == LaunchMode.Live
            and not state.records.tripped(settings.pool)
            and within
        ):
            return True
    return False
