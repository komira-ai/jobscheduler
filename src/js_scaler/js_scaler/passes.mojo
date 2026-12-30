# =============================================================================
# passes.mojo: one step's working state.
#
# The port of the `Pass` struct of crates/js-scaler/src/pass.rs: the records a
# step reads and writes, the actions it has decided so far, and the facts it
# has recorded for a status page. The rules that work on it are free functions
# of the modules `reconcile`, `hosts`, `brake`, `go`, `cover`, `launch` and
# `finish`, because a Mojo struct keeps all its methods in one file.
#
# Differences from Rust: `Pass` does not hold the `Input`: every function takes
# it as its own argument, so a pool can be borrowed from it while the pass is
# changed; `Pass.new` copies the state it takes where Rust moves it; the sets
# are sorted `List`s kept by the `set_*` functions of `ordered`; durations are
# `UInt64` nanoseconds.
# =============================================================================

from js_elastic import Held, HostStatus
from js_sched.failover import AcquireMemory, Refused
from js_types import HostState, RequestId

from .input import HostFacts, Input
from .millis import Millis
from .ordered import OrderedMap
from .record import Phase, Record
from .records import OfferCooldown, Records
from .settings import Blocked
from .state import Action, PlanLine, State


struct Pass(Movable):
    """The records a step reads and writes, the actions it has decided so far,
    and the facts it has recorded for a status page."""

    # The time of the step.
    var now: Millis
    # The records, as the step has changed them so far.
    var records: Records
    # Since when each host was quiet at the last step.
    var quiet: OrderedMap[String, Millis]
    # The hosts that are quiet at this step (a sorted set).
    var quiet_now: List[String]
    # Since when each machine's host was heard from unbroken, at the last step.
    var heard: OrderedMap[String, Millis]
    # The same at this step.
    var heard_now: OrderedMap[String, Millis]
    # The machines that have ended the count of failures already (a sorted set).
    var credited: List[String]
    # The pools that have already been struck in this step (a sorted set).
    var struck: List[String]
    # Since when each silent host was silent at the last step.
    var silent: OrderedMap[String, Millis]
    # The same at this step.
    var silent_now: OrderedMap[String, Millis]
    # The machines released this step on their host's silence.
    var silent_released: List[String]
    # The machines launched this step, each with its request.
    var launched: OrderedMap[String, RequestId]
    # Since when each machine was missing from a complete view, at the last step.
    var missing: OrderedMap[String, Millis]
    # The same at this step.
    var missing_now: OrderedMap[String, Millis]
    # Since when each booting machine was unheard from on complete views, at the
    # last step.
    var unheard: OrderedMap[String, Millis]
    # The same at this step.
    var unheard_now: OrderedMap[String, Millis]
    # The restored machines not yet heard from since the restart, and the
    # instant of the restart.
    var awaiting: OrderedMap[String, Millis]
    # Records for the machines an acquire answer named besides the one wanted,
    # added when the lists have been read.
    var extras: List[Record]
    # How many of the step's random values the launches so far have used.
    var drawn: Int
    # Why each blocked pool launches nothing now.
    var blocked: OrderedMap[String, Blocked]
    # What `Plan` pools would launch.
    var plan: List[PlanLine]
    # How many transitions the state machine refused, including those of earlier
    # steps.
    var refused: UInt64
    # The actions decided so far, in order.
    var actions: List[Action]
    # What pass 2 remembers of refused acquires.
    var memory: AcquireMemory
    # The refusals this step took in.
    var refusals: List[Refused]
    # The hellos this step found not to match their offer.
    var mismatched: List[OfferCooldown]
    # The hellos this step registered with no offer to compare.
    var unverified: List[String]

    def __init__(out self, var state: State, now: Millis):
        """The pass of a step at `now` that starts from `state`. The first
        step of a scaler read from records was down since the step that wrote
        them, and no host could say hello meanwhile, so each silent and missing
        count moves forward by that span and holds only what the scaler
        observed. Records that name no such step give no span to take away, so
        the counts begin again now. Such a scaler also starts the window of
        every machine it holds as registered: those are the machines whose
        agents have not yet said hello to the registry of this process. A
        draining machine is left out: the registry places no new lease on it,
        so it could never serve the request it would be awaited for."""
        var last = state.records.last_step
        var awaiting = state.awaiting.copy()
        if state.restored:
            awaiting = OrderedMap[String, Millis]()
            for record in state.records.instances:
                if record.phase == Phase.Registered:
                    awaiting.insert(record.name.copy(), now)
        self.now = now
        self.silent = _after_downtime(state.silent, state.restored, last, now)
        self.missing = _after_downtime(state.missing, state.restored, last, now)
        self.awaiting = awaiting^
        self.records = state.records.copy()
        self.quiet = state.quiet.copy()
        self.quiet_now = List[String]()
        self.heard = state.heard.copy()
        self.heard_now = OrderedMap[String, Millis]()
        self.credited = state.credited.copy()
        self.struck = List[String]()
        self.silent_now = OrderedMap[String, Millis]()
        self.silent_released = List[String]()
        self.launched = OrderedMap[String, RequestId]()
        self.missing_now = OrderedMap[String, Millis]()
        self.unheard = state.unheard.copy()
        self.unheard_now = OrderedMap[String, Millis]()
        self.extras = List[Record]()
        self.drawn = 0
        self.blocked = OrderedMap[String, Blocked]()
        self.plan = List[PlanLine]()
        self.refused = state.refused
        self.actions = List[Action]()
        self.memory = state.acquire.copy()
        self.refusals = List[Refused]()
        self.mismatched = List[OfferCooldown]()
        self.unverified = List[String]()

    def indices(self, pool: String) -> List[Int]:
        """The positions of the pool's records."""
        var out = List[Int]()
        for i in range(len(self.records.instances)):
            if self.records.instances[i].pool == pool:
                out.append(i)
        return out^

    def go(mut self, i: Int, to: Phase) -> Bool:
        """Moves record `i` to `to`; an unlisted move is counted and changes
        nothing."""
        var moved = self.records.instances[i].go(to, self.now)
        if not moved:
            self.refused += 1
        return moved

    def start_release(mut self, i: Int) -> Bool:
        """Starts the release of a machine: from now on every step asks the
        provider to release it. Each machine enters `Releasing` once."""
        return self.go(i, Phase.Releasing)

    def confirm_gone(mut self, i: Int):
        """The machine is confirmed gone: the host is removed from the registry
        and its network device forgotten, once. Both are asked of the shell a
        single time: a failed forget is logged and does not block (the device
        is ephemeral and drops when offline), and the registry removes the host
        itself when it has heard nothing for its retention (`forget_lost`), so
        a repeat could only repeat a no-op."""
        if self.go(i, Phase.Gone):
            var name = self.records.instances[i].name.copy()
            self.records.instances[i].gone_at = Optional[Millis](self.now)
            self.actions.append(Action.RemoveHost(name))
            self.actions.append(Action.ForgetNetwork(name))

    def clean_up(mut self, i: Int):
        """Forgets the network key of a machine that never was."""
        var name = self.records.instances[i].name.copy()
        self.actions.append(Action.ForgetNetwork(name))


def _after_downtime(
    times: OrderedMap[String, Millis],
    restored: Bool,
    last: Optional[Millis],
    now: Millis,
) -> OrderedMap[String, Millis]:
    """The counts of `times` moved forward by the time the scaler was down, when
    the state was read from records; the same counts otherwise."""
    if not restored:
        return times.copy()
    var out = OrderedMap[String, Millis]()
    for i in range(len(times)):
        var since = times.value_at(i)
        var moved = now
        if last:
            var shifted = since.plus(now.since(last.value()))
            if shifted < now:
                moved = shifted
        out.insert(times.key_at(i), moved)
    return out^


def host_index(input: Input, name: String) -> Int:
    """The position among `input.hosts` of the host named `name`, or -1 when the
    registry does not know it."""
    for i in range(len(input.hosts)):
        if input.hosts[i].id.as_str() == name:
            return i
    return -1


def host_named(input: Input, name: String) -> Optional[HostFacts]:
    """The host named `name`, if the registry knows it."""
    var at = host_index(input, name)
    if at < 0:
        return Optional[HostFacts]()
    return Optional[HostFacts](input.hosts[at].copy())


def host_live(input: Input, name: String) -> Bool:
    """Whether the registry knows a host named `name` and it is live."""
    var at = host_index(input, name)
    return at >= 0 and input.hosts[at].state == HostState.Live


def is_dead(status: HostStatus) -> Bool:
    """Whether a listed machine is gone or going for good."""
    return status == HostStatus.Terminated() or status == HostStatus.Preempted()


def listed(record: Record, held: Held) -> Bool:
    """Whether `held` is the machine of `record`: the same acquire id, name or
    provider id."""
    if record.acquire:
        if record.acquire.value().as_str() == held.acquire:
            return True
    if record.name.byte_length() > 0 and held.name:
        if held.name.value() == record.name:
            return True
    if record.cloud_id:
        if record.cloud_id.value() == held.id.as_str():
            return True
    return False


def awaited(
    p: Pass, input: Input, record: Record, boot_timeout: UInt64
) -> Bool:
    """Whether `record` is a restored registered machine whose host has not yet
    said hello to this process and whose window, `boot_timeout` from the
    restart, is still open: it covers a request its offer fits. The window is
    open for `boot_timeout` less a millisecond after the restart and closed
    from `boot_timeout` on.

    "The restart" is the first step the process takes. A machine that is
    draining is never awaited: the registry places no new lease on it (which is
    why `cover` asks a host to be live), so a request it covered would wait the
    whole window and be launched for anyway. The trade-off: a restored machine
    that is dead holds a request its offer fits for up to `boot_timeout` before
    the request gets a machine. A server that crashes again inside
    `boot_timeout` starts the window afresh at each restart (it is not written
    to disk), so it can hold a launch for as long as it keeps crashing; that is
    bounded per restart and accepted."""
    var restart = p.awaiting.get(record.name)
    if not restart:
        return False
    if not (p.now.since(restart.value()) < boot_timeout):
        return False
    if host_live(input, record.name):
        return False
    return record.phase == Phase.Registered and not record.condemned
