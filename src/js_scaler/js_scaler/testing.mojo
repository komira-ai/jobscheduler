# =============================================================================
# testing.mojo: the rig the tests of the step share.
#
# The port of the rest of crates/js-scaler/tests/common/mod.rs (`Rig`,
# `kinds`, `only_saves`, `count`, `acquires`, `listed`, `accepted`, `answered`,
# `stranger`, `booting`, `registered`) and the helpers the budget tests repeat
# (`day_total`, `month_total`, `since_go_total`, `server_budget`,
# `kind_budget`, `restart`); the fixtures that build inputs are in
# `fixtures`. A test file cannot export a function, so the helpers the test
# files share live here, in a public module of the package; nothing of the
# library reads it. Every test drives the pure `step` with a hand-built input
# and a time it names; none reads a clock or waits.
#
# Differences from Rust: `Rig.tick` copies the state it gives `step`; the
# pairs and triples Rust returns are the structs `Booted` and `Registered`.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from js_elastic import AcquireId, Acquired, Extra, Held, HostRef, HostStatus, Offer

from .fixtures import SECOND, at, draw, host, input, pool, request
from .budget import Budgets, Totals
from .input import AcquireResult, HostFacts, Input, Waiting
from .millis import Millis
from .record import Phase, Record
from .records_json import decode_records, encode_records
from .settings import Settings
from .state import AcquirePlan, Action, State
from .step import step


struct Rig(Movable):
    """A scaler and the input it is fed. `tick` runs a step and clears the
    answers and the random values, which the caller hands over once. A step
    with no values set is given sixteen new ones, numbered from 1000 up, that no
    earlier step had."""

    # The state the next step starts from.
    var state: State
    # The input the next step reads.
    var input: Input
    # The number of the next random value to give.
    var drawn: UInt64

    def __init__(out self, var settings: Settings) raises:
        """A rig with one pool of `settings` and nothing waiting."""
        self.state = State()
        self.input = input(pool(settings^))
        self.drawn = 1000

    def tick(mut self, now: Millis) -> List[Action]:
        """Runs a step at `now` and returns its actions."""
        if len(self.input.entropy) == 0:
            for k in range(16):
                self.input.entropy.append(draw(self.drawn + UInt64(k)))
            self.drawn += 16
        var stepped = step(self.state.copy(), self.input, now)
        self.state = stepped.state.copy()
        self.input.acquired = List[AcquireResult]()
        self.input.released.clear()
        self.input.not_found.clear()
        self.input.reclaimed.clear()
        self.input.entropy.clear()
        return stepped.actions.copy()

    def record(self, index: Int) -> Record:
        """The record at `index`."""
        return self.state.records.instances[index].copy()

    def phase(self, index: Int) -> Phase:
        """The phase of the record at `index`."""
        return self.state.records.instances[index].phase


def kinds(actions: List[Action]) -> List[String]:
    """The name of each action's kind, in order."""
    var out = List[String]()
    for action in actions:
        out.append(action.kind())
    return out^


def only_saves(actions: List[Action]) -> Bool:
    """Whether every action is a `Save`, none else: the step did nothing but
    write the records, as a step does while a silent or missing time is pending
    and a while has passed."""
    for action in actions:
        if action.kind() != "Save":
            return False
    return True


def count(actions: List[Action], kind: String) -> Int:
    """How many actions are of `kind`."""
    var n = 0
    for action in actions:
        if action.kind() == kind:
            n += 1
    return n


def acquires(actions: List[Action]) -> List[AcquirePlan]:
    """The acquires among `actions`."""
    var out = List[AcquirePlan]()
    for action in actions:
        if action.is_kind(Action.ACQUIRE):
            out.append(action.plan().value().copy())
    return out^


def listed(plan: AcquirePlan, cloud: String, status: HostStatus) -> Held:
    """The machine `plan` asked for, as the provider lists it with `status`."""
    return Held(
        id=HostRef(cloud),
        acquire=plan.acquire.as_str(),
        name=Optional[String](plan.name.copy()),
        offer=plan.offer.id.copy(),
        zone=plan.offer.zone.copy(),
        status=status.copy(),
        ends_unix_seconds=Optional[UInt64](),
    )


def accepted(plan: AcquirePlan, cloud: String) -> AcquireResult:
    """The provider's answer to `plan`: it launched the machine `cloud`."""
    return AcquireResult(
        acquire=plan.acquire.copy(),
        attempt=plan.attempt,
        answer=Acquired.Accepted(
            listed(plan, cloud, HostStatus.Booting()), List[Extra]()
        ),
    )


def answered(plan: AcquirePlan, var answer: Acquired) -> AcquireResult:
    """An answer to `plan` that is not an acceptance."""
    return AcquireResult(
        acquire=plan.acquire.copy(), attempt=plan.attempt, answer=answer^
    )


def stranger() raises -> AcquireId:
    """An acquire id that no record has."""
    return AcquireId.new("nobody-launched-this")


struct Booted(Movable):
    """A rig after `booting`, the plan it launched and the time of its last
    tick."""

    # The rig.
    var rig: Rig
    # The plan of the one launch.
    var plan: AcquirePlan
    # The time of the last tick, in milliseconds after the start.
    var last: UInt64

    def __init__(out self, var rig: Rig, var plan: AcquirePlan, last: UInt64):
        self.rig = rig^
        self.plan = plan^
        self.last = last


def boot_one(mut rig: Rig, cloud: String) raises -> AcquirePlan:
    """Launches one machine for `r1` on `rig`, tells it the machine is `cloud`
    and lists it Booting, with the request gone; returns the launch's plan."""
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    var actions = rig.tick(at(0))
    var plan = acquires(actions)[0].copy()
    rig.input.acquired.append(accepted(plan, cloud))
    var held = List[Held]()
    held.append(listed(plan, cloud, HostStatus.Booting()))
    rig.input.pools[0].held = Optional[List[Held]](held^)
    rig.input.waiting = List[Waiting]()
    _ = rig.tick(at(SECOND))
    return plan^


def booting(var settings: Settings, cloud: String) raises -> Booted:
    """A rig whose pool has launched one machine for `r1` and been told it is
    `cloud`, with the machine listed and the request gone: the machine is
    Booting."""
    var rig = Rig(settings^)
    var plan = boot_one(rig, cloud)
    return Booted(rig^, plan^, SECOND)


struct Registered(Movable):
    """A rig after `registered` and the plan it launched."""

    # The rig.
    var rig: Rig
    # The plan of the one launch.
    var plan: AcquirePlan

    def __init__(out self, var rig: Rig, var plan: AcquirePlan):
        self.rig = rig^
        self.plan = plan^


def hello_one(mut rig: Rig, plan: AcquirePlan, later: UInt64) raises:
    """The agent of the machine `plan` launched says hello at `later`
    milliseconds, on a rig as `boot_one` leaves it: the machine is Registered
    and quiet, first seen quiet at `later`."""
    var pool_name = rig.input.pools[0].settings.pool.copy()
    rig.input.hosts = List[HostFacts]()
    rig.input.hosts.append(host(plan.name, pool_name))
    _ = rig.tick(at(later))


def registered(var settings: Settings, cloud: String, later: UInt64) raises -> Registered:
    """A rig as `booting` leaves it, then the agent's hello at `later`
    milliseconds: the machine is Registered and quiet, first seen quiet at
    `later`."""
    var rig = Rig(settings^)
    var plan = boot_one(rig, cloud)
    hello_one(rig, plan, later)
    return Registered(rig^, plan^)


def kind_text(actions: List[Action]) -> String:
    """The kinds of `actions` in order, joined with commas (`Save,Drain`); empty
    for no action. A test compares it with the text it expects, so a failure
    shows both lists."""
    return String(",").join(kinds(actions))


def shape(host: HostFacts) -> Offer:
    """The shape a fixture host announced, to change and put back with
    `with_shape`."""
    return host.shape.value().copy()


def with_shape(mut host: HostFacts, var shape: Offer):
    """Sets the shape `host` announces."""
    host.shape = Optional[Offer](shape^)


def day_total(total: UInt64) -> Totals:
    """A total of `total` cents over the last 24 hours."""
    var made = Totals.default()
    made.per_day = Optional[UInt64](total)
    return made


def month_total(total: UInt64) -> Totals:
    """A total of `total` cents over the last 30 days."""
    var made = Totals.default()
    made.per_month = Optional[UInt64](total)
    return made


def since_go_total(total: UInt64) -> Totals:
    """A total of `total` cents since the pool's go."""
    var made = Totals.default()
    made.since_go = Optional[UInt64](total)
    return made


def server_budget(totals: Totals) -> Budgets:
    """Budgets with the server's total `totals` and none for a kind."""
    var made = Budgets.default()
    made.server = totals
    return made^


def kind_budget(name: String, totals: Totals) -> Budgets:
    """Budgets with only the total `totals` for the kind `name`."""
    var made = Budgets.default()
    made.kinds.insert(name.copy(), totals)
    return made^


def restart(rig: Rig, var settings: Settings) raises -> Rig:
    """A scaler started from the records file that `rig` has written, given the
    input `rig` was last given and continuing its random draws: the restarted
    scaler draws new random values, as a real one does, since a repeat of one
    already used for an acquire id is refused."""
    var text = encode_records(rig.state.records)
    var fresh = Rig(settings^)
    fresh.input = rig.input.copy()
    fresh.drawn = rig.drawn
    fresh.state = State.new(decode_records(text))
    return fresh^


def strings(*items: String) -> List[String]:
    """The texts `items` as a list."""
    var out = List[String]()
    for each in items:
        out.append(each)
    return out^


def launched(var settings: Settings) raises -> Registered:
    """A rig with one request `r1` waiting, whose launch is made at the start,
    and the plan of that launch."""
    var rig = Rig(settings^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    var plan = acquires(rig.tick(at(0)))[0].copy()
    return Registered(rig^, plan^)


def deferred(seconds: UInt64) -> Acquired:
    """An answer that tells the caller to wait `seconds` seconds."""
    return Acquired.Deferred(seconds * 1000)


def stray(id: String) -> Held:
    """A machine of the offer `a10` that no record of the scaler launched,
    which the provider lists Active."""
    return Held(
        id=HostRef(id),
        acquire=String("stray-1"),
        name=Optional[String](),
        offer=String("a10"),
        zone=Optional[String]("z1"),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )


def small_host(name: String) raises -> HostFacts:
    """A host too small to cover the waiting request, so it only counts."""
    var small = host(name, "gpu")
    var made = shape(small)
    made.cpu_millis = 1000
    with_shape(small, made^)
    return small^
