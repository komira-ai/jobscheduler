# =============================================================================
# finish.mojo: the end of a step: the records are written if the step changed
# them, and the state the next step starts from is made.
#
# The port of `Pass::finish` of crates/js-scaler/src/scale.rs.
#
# Differences from Rust: a free function over a `Pass` that it consumes; the
# pair Rust returns is the struct `Stepped`; the requests nothing covers are
# their positions in `Input.waiting`.
# =============================================================================

from js_elastic import AcquireId, Dimension, Offer
from js_types import RequestId

from .caps import nearest_miss
from .cover import hold_save_every
from .go import forget
from .input import Input
from .millis import Millis
from .ordered import OrderedMap, set_contains
from .passes import Pass, host_live
from .record import Phase
from .records import Records
from .state import Action, State


struct Stepped(Movable):
    """What a step returns: the state to give the next step and the actions to
    run, in order."""

    # The state for the next step.
    var state: State
    # The actions, the `Action.Save` first when the step changed the records.
    var actions: List[Action]

    def __init__(out self, var state: State, var actions: List[Action]):
        self.state = state^
        self.actions = actions^


def finish(
    var p: Pass, input: Input, before: Records, uncovered: List[Int]
) -> Stepped:
    """Ends the step: forgets the records that no longer count and whose billed
    time has left the month window, and the refused ones; writes the records first
    among the actions if the step changed them; and names the requests no offer
    fits, among those nothing covered."""
    var now = p.now
    forget(p, input)
    p.records.silent_since = p.silent_now.copy()
    p.records.missing_since = p.missing_now.copy()
    # The time of the step is written with the records and never alone, so a
    # restart reads a time that is no later than the last step the old process
    # took. While a silent or missing time is pending the records are also
    # written once every `hold_save_every` of observed time, so a restart loses
    # at most that much of it.
    var pending = len(p.silent_now) > 0 or len(p.missing_now) > 0
    var stale = False
    var every = hold_save_every(input)
    if every:
        if p.records.last_step:
            stale = now.since(p.records.last_step.value()) >= every.value()
        else:
            stale = True
    var write = p.records != before or (pending and stale)
    if write:
        p.records.last_step = Optional[Millis](now)
    var actions = List[Action]()
    if write:
        actions.append(Action.Save(p.records.copy()))
    for each in p.actions:
        actions.append(each.copy())
    var no_offer = OrderedMap[RequestId, Dimension]()
    for k in uncovered:
        var offers = List[Offer]()
        for pool in input.pools:
            for each in pool.offers:
                offers.append(each.copy())
            for j in range(len(pool.later_offers)):
                for each in pool.later_offers.value_at(j):
                    offers.append(each.copy())
        var miss = nearest_miss(offers, input.waiting[k].demand)
        if miss:
            no_offer.insert(input.waiting[k].id.copy(), miss.value())
    var quiet = OrderedMap[String, Millis]()
    for i in range(len(p.quiet)):
        if set_contains(p.quiet_now, p.quiet.key_at(i)):
            quiet.insert(p.quiet.key_at(i), p.quiet.value_at(i))
    # The window closes for a machine whose host is live, whose record has left
    # the registered phase, or whose `boot_timeout` has run from the restart. A
    # pool absent from this step's input does not close it: the absence may be a
    # moment's (a pool list that failed to load), so the window is taken as not
    # yet run out. `cover` asks the pool for its `boot_timeout`, so nothing is
    # covered for a pool while it is absent either.
    var awaiting = OrderedMap[String, Millis]()
    for i in range(len(p.awaiting)):
        var name = p.awaiting.key_at(i)
        var restart = p.awaiting.value_at(i)
        var found = -1
        for r in range(len(p.records.instances)):
            if p.records.instances[r].name == name:
                found = r
                break
        if found < 0:
            continue
        if p.records.instances[found].phase != Phase.Registered:
            continue
        var open = True
        for pool in input.pools:
            if pool.settings.pool == p.records.instances[found].pool:
                open = p.now.since(restart) < pool.settings.boot_timeout
        if open and not host_live(input, name):
            awaiting.insert(name^, restart)
    var waiting = List[RequestId]()
    for each in input.waiting:
        waiting.append(each.id.copy())
    var pending_acquires = List[AcquireId]()
    for record in p.records.instances:
        if record.acquire:
            pending_acquires.append(record.acquire.value().copy())
    p.memory.retain(waiting, pending_acquires)
    var credited = List[String]()
    for name in p.credited:
        for each in p.records.instances:
            if each.name == name:
                credited.append(name.copy())
                break
    var state = State()
    state.awaiting = awaiting^
    state.records = p.records.copy()
    state.blocked = p.blocked.copy()
    state.plan = p.plan.copy()
    state.no_offer = no_offer^
    state.refused = p.refused
    state.quiet = quiet^
    state.heard = p.heard_now.copy()
    state.credited = credited^
    state.silent = p.silent_now.copy()
    state.silent_released = p.silent_released.copy()
    state.launched = p.launched.copy()
    state.refusals = p.refusals.copy()
    state.mismatched = p.mismatched.copy()
    state.unverified = p.unverified.copy()
    state.acquire = p.memory.copy()
    state.missing = p.missing_now.copy()
    state.unheard = p.unheard_now.copy()
    state.restored = False
    return Stepped(state^, actions^)
