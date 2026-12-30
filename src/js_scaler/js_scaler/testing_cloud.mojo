# =============================================================================
# testing_cloud.mojo: a scaler run against the elastic fake cloud on a manual
# clock, for the tests of the cloud files (brake, cloud_crash, cloud_refusals,
# cloud_spend, cloud_stuck).
#
# The port of crates/js-scaler/tests/cloud_rig/mod.rs. `Sim` plays the shell:
# each tick it reads the cloud's list, builds the step's input (the registry's
# hosts are the cloud's booted machines, which say hello at once), runs the
# step and runs its actions in order against the cloud. A crash can stop it
# between two actions, and a restart rebuilds the scaler from the last records
# it wrote, as the server does after a crash. Nothing reads a real clock,
# sleeps or opens a socket.
#
# Differences from Rust: the marks, the lease ends and the lists are
# `OrderedMap`s and `List`s; `tick` takes no crash and `tick_crash` takes one
# (`Crash.Never` is none); durations are milliseconds where the cloud's clock
# is read and nanoseconds in `Settings`; the helper functions `minutes` and
# `phase_text` are here because a test file cannot export. The module lives in
# the library because a `test_deps` package may not depend on the library, and
# it is read by tests only.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from js_elastic import (
    AcquireRequest,
    Acquired,
    BootPayload,
    Held,
    HostName,
    HostRef,
    HostStatus,
    Offer,
    SchedulerId,
)
from js_elastic_fake import Billing, Call, ElasticFake, FakeClock
from js_types import HostMark

from .fixtures import START, host, offer, request
from .input import AcquireResult, HostFacts, ReleaseResult, Waiting
from .millis import MINUTE_NS, Millis, NS_PER_MS
from .ordered import OrderedMap
from .record import Phase
from .records import Records
from .settings import Blocked, Settings
from .state import AcquirePlan, Action, State
from .testing import Rig

# The pool the simulation runs.
comptime POOL: StaticString = "gpu"

# How far the clock moves between two ticks, in milliseconds.
comptime TICK_MS: UInt64 = 60000

# A day, in milliseconds.
comptime DAY_MS: UInt64 = 86400000

# The price of the one offer, in cents per hour: a cent a minute.
comptime PRICE: UInt64 = 60

comptime _GOLDEN: UInt64 = 0x9E3779B97F4A7C15
comptime _MIX_A: UInt64 = 0xBF58476D1CE4E5B9
comptime _MIX_B: UInt64 = 0x94D049BB133111EB


def minutes(n: UInt64) -> UInt64:
    """`n` minutes, in the nanoseconds `Settings` counts in."""
    return n * MINUTE_NS


def pool_name() -> String:
    """The pool the simulation runs, as text."""
    return String(POOL)


struct Rng(Movable):
    """A deterministic random stream (SplitMix64). A seed replays exactly."""

    # The stream's state.
    var _s: UInt64

    def __init__(out self, seed: UInt64):
        """The stream of `seed`."""
        self._s = seed

    def draw(mut self) -> UInt64:
        """The next 64 bits."""
        self._s = self._s + _GOLDEN
        var z = self._s
        z = (z ^ (z >> 30)) * _MIX_A
        z = (z ^ (z >> 27)) * _MIX_B
        return z ^ (z >> 31)

    def below(mut self, n: UInt64) -> UInt64:
        """A value in `0..n`."""
        return self.draw() % n

    def one_in(mut self, n: UInt64) -> Bool:
        """True once in `n` draws, on average."""
        return self.below(n) == 0


struct Crash(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Where in a tick that launches a machine the process dies."""

    var _v: UInt8

    # No crash.
    comptime Never = Crash(_v=0)
    # Before the records are written: nothing of the tick happened.
    comptime BeforeSave = Crash(_v=1)
    # After the records are written and before the call is sent.
    comptime AfterSave = Crash(_v=2)
    # After the call is sent, before its answer is read. Whether the cloud made
    # the machine is the cloud's script.
    comptime AfterCall = Crash(_v=3)
    # On the tick after a call was sent, after the list was read and before it
    # was used.
    comptime AfterList = Crash(_v=4)

    def __init__(out self, *, _v: UInt8):
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


def phase_text(*phases: Phase) -> String:
    """The names of `phases`, joined with commas, to compare with
    `Sim.phase_text`."""
    var names = List[String]()
    for each in phases:
        names.append(each.name())
    return String(",").join(names)


struct Sim(Movable):
    """The simulation: a scaler, a cloud and a registry that follows the
    cloud."""

    # The scaler and its input.
    var rig: Rig
    # The cloud.
    var fake: ElasticFake
    # The cloud's clock.
    var clock: FakeClock
    # How the cloud bills.
    var billing: Billing
    # What is on disk: the records of the last `Save` that ran.
    var saved: Records
    # The registry's marks by host name.
    var marks: OrderedMap[String, HostMark]
    # How many requests wait this tick.
    var waiting: Int
    # How many ticks the registry's view is incomplete for after a restart.
    var grace: Int
    # Acquire calls sent so far.
    var sent: Int
    # At each acquire call: the cents the cloud had billed in the 24 hours
    # before it.
    var window_at_acquire: List[UInt64]
    # The names of the machines released, in the order the calls were made.
    var released: List[String]
    # Whether the agent of a machine that only an orphan record knows never says
    # hello: it was launched by a scaler whose records are lost.
    var silent_orphans: Bool
    # Every answer the cloud gave an acquire, in order.
    var answers: List[Acquired]
    # Acquires answered `Unknown` whose machine was made all the same.
    var lost_landed: Int
    # Acquires answered `Unknown` that made nothing.
    var lost_unlanded: Int
    # When set, this many consumers always want a whole-node lease, each lasting
    # `lease_wall` and renewed at once on a host the scaler has not marked;
    # `waiting` is then what is left unserved, and a host keeps its lease until
    # it ends even after a retire mark. A lease starts the moment it is booked,
    # so the registry's `prepare_timeout` is not modelled.
    var consumers: Int
    # The wall time of each lease of `consumers`, in milliseconds; none: no
    # leases are modelled.
    var lease_wall: Optional[UInt64]
    # When the lease on each host ends, in milliseconds on the cloud's clock.
    var lease_end: OrderedMap[String, UInt64]
    # When set, no machine's agent ever says hello: every boot fails.
    var mute: Bool
    # How many times the records were written.
    var saves: Int

    def __init__(out self, var settings: Settings, billing: Billing) raises:
        """A scaler of the pool `settings` and a cloud that bills as `billing`,
        listing the one offer, with every call working."""
        self.clock = FakeClock(START)
        var offers = List[Offer]()
        offers.append(offer("a10", PRICE))
        self.billing = billing
        self.fake = ElasticFake(self.clock.copy(), billing, offers^)
        self.rig = Rig(settings^)
        self.saved = Records()
        self.marks = OrderedMap[String, HostMark]()
        self.waiting = 0
        self.grace = 0
        self.sent = 0
        self.window_at_acquire = List[UInt64]()
        self.released = List[String]()
        self.silent_orphans = False
        self.answers = List[Acquired]()
        self.lost_landed = 0
        self.lost_unlanded = 0
        self.consumers = 0
        self.lease_wall = Optional[UInt64]()
        self.lease_end = OrderedMap[String, UInt64]()
        self.mute = False
        self.saves = 0

    def use_offers(mut self, var offers: List[Offer]) raises:
        """Replaces the cloud by a new one, on the same clock and billing, that
        lists `offers`, and gives the pool the same catalog."""
        self.fake = ElasticFake(self.clock.copy(), self.billing, offers.copy())
        self.rig.input.pools[0].offers = offers^

    def now(self) -> Millis:
        """The time now, as the scaler reads it."""
        return Millis.new(self.clock.now_ms())

    def _hosts(self) raises -> List[HostFacts]:
        """The registry's hosts: each machine the cloud says is active has said
        hello."""
        var out = List[HostFacts]()
        if self.mute:
            return out^
        var orphans = List[String]()
        for i in range(len(self.rig.state.records.instances)):
            ref record = self.rig.state.records.instances[i]
            if record.phase == Phase.Orphan:
                orphans.append(record.name.copy())
        var truth = self.fake.truth()
        var now = self.clock.now_ms()
        for i in range(len(truth)):
            ref held = truth[i]
            if held.status != HostStatus.Active() or not held.name:
                continue
            var name = held.name.value()
            if self.silent_orphans and name in orphans:
                continue
            var facts = host(name, pool_name())
            facts.mark = self.marks.get(name)
            var end = self.lease_end.get(name)
            facts.busy = Bool(end) and end.value() > now
            out.append(facts^)
        return out^

    def _send(mut self, plan: AcquirePlan) raises -> Acquired:
        """Sends the acquire `plan` describes, as the server's launcher does."""
        var now = self.clock.now_ms()
        var from_ms = now - DAY_MS if now > DAY_MS else UInt64(0)
        self.window_at_acquire.append(self.fake.bill_between(from_ms, now).cents_up())
        self.sent += 1
        var scheduler = SchedulerId.new("sched")
        var before = self.fake.launched()
        var lifetime = Optional[UInt64]()
        if plan.lifetime:
            lifetime = Optional[UInt64](plan.lifetime.value() // NS_PER_MS)
        var answer = self.fake.acquire(
            AcquireRequest(
                acquire=plan.acquire.copy(),
                pool=plan.pool.copy(),
                name=HostName.derive(scheduler, plan.acquire),
                offer=plan.offer.copy(),
                lifetime_ms=lifetime,
                labels=List[Tuple[String, String]](),
                payload=BootPayload(String("payload-of-") + plan.name),
            )
        )
        if answer.is_unknown():
            if self.fake.launched() > before:
                self.lost_landed += 1
            else:
                self.lost_unlanded += 1
        self.answers.append(answer.copy())
        return answer^

    def _leased(self, name: String, now: UInt64) -> Bool:
        var end = self.lease_end.get(name)
        return Bool(end) and end.value() > now

    def _serve(mut self) raises:
        """Books a lease for each consumer on a free host the scaler has not
        marked, and leaves `waiting` as the consumers that have no lease. A
        no-op without `lease_wall`."""
        if not self.lease_wall:
            return
        var now = self.clock.now_ms()
        var wall_ms = self.lease_wall.value()
        var names = List[String]()
        var facts = self._hosts()
        for i in range(len(facts)):
            names.append(String(facts[i].id.as_str()))
        for key in self.lease_end.keys():
            if key not in names:
                _ = self.lease_end.remove(key)
        var busy = 0
        for name in names:
            if self._leased(name, now):
                busy += 1
        for name in names:
            var free = not self._leased(name, now) and not self.marks.contains(name)
            if free and busy < self.consumers:
                self.lease_end.insert(name.copy(), now + wall_ms)
                busy += 1
        self.waiting = max(self.consumers - busy, 0)

    def tick(mut self) raises -> Bool:
        """One tick with no crash: reads the cloud, takes a step and runs its
        actions, then moves the clock."""
        return self.tick_crash(Crash.Never)

    def tick_crash(mut self, crash: Crash) raises -> Bool:
        """One tick: reads the cloud, takes a step and runs its actions, then
        moves the clock. With a `crash`, the process dies at that point of the
        first tick that launches a machine (for `Crash.AfterList`, of the tick
        after a call was sent) and the answer is `True`: the caller restarts.
        Otherwise `False`."""
        self._serve()
        try:
            self.rig.input.pools[0].held = Optional[List[Held]](self.fake.list())
        except _:
            self.rig.input.pools[0].held = Optional[List[Held]]()
        self.rig.input.pools[0].unresolved = self.fake.unresolved()
        self.rig.input.hosts = self._hosts()
        self.rig.input.waiting = List[Waiting]()
        for n in range(self.waiting):
            self.rig.input.waiting.append(request(String("r") + String(n)))
        self.rig.input.registry_complete = self.grace == 0
        self.grace = max(self.grace - 1, 0)
        if crash == Crash.AfterList and self.sent > 0:
            return True
        var actions = self.rig.tick(self.now())
        var launches = False
        for action in actions:
            if action.is_kind(Action.ACQUIRE):
                launches = True
        var crashing = crash if launches else Crash.Never
        if crashing == Crash.BeforeSave:
            return True
        for action in actions:
            if action.is_kind(Action.SAVE):
                self.saved = action.records().value().copy()
                self.saves += 1
            elif action.is_kind(Action.ACQUIRE):
                var plan = action.plan().value().copy()
                if crashing == Crash.AfterSave:
                    return True
                var answer = self._send(plan)
                if crashing == Crash.AfterCall:
                    return True
                self.rig.input.acquired.append(
                    AcquireResult(
                        acquire=plan.acquire.copy(),
                        attempt=plan.attempt,
                        answer=answer^,
                    )
                )
            elif action.is_kind(Action.DRAIN) or action.is_kind(Action.RETIRE):
                self.marks.insert(action.host(), HostMark.Draining)
            elif action.is_kind(Action.UNDRAIN) or action.is_kind(Action.REMOVE_HOST):
                _ = self.marks.remove(action.host())
            elif action.is_kind(Action.RELEASE_HOST):
                var held = self.marks.get(action.host())
                if not held or held.value() == HostMark.Draining:
                    self.marks.insert(action.host(), HostMark.Releasing)
            elif action.is_kind(Action.RELEASE):
                var answer = self.fake.release(action.release_id().value())
                self.released.append(action.host())
                self.rig.input.released.append(
                    ReleaseResult(host=action.host(), answer=answer^)
                )
        self.clock.advance(TICK_MS)
        return False

    def restart(mut self) raises:
        """The process restarts: the scaler is rebuilt from the records on
        disk, what it held in memory (the answers not yet read, the registry's
        marks) is gone, the provider's client forgets the calls it had no
        answer for, the registry's view is incomplete for a few ticks, and the
        restart takes a tick."""
        self.rig.state = State.new(self.saved.copy())
        self.rig.input.acquired = List[AcquireResult]()
        self.rig.input.released.clear()
        self.marks = OrderedMap[String, HostMark]()
        self.fake.forget_calls_in_flight()
        self.grace = 3
        self.clock.advance(TICK_MS)

    def run(mut self, ticks: Int) raises:
        """Runs `ticks` ticks with no crash."""
        for _ in range(ticks):
            _ = self.tick()

    def instances(self) -> Int:
        """How many records the scaler holds."""
        return len(self.rig.state.records.instances)

    def phase_at(self, index: Int) -> Phase:
        """The phase of the record at `index`."""
        return self.rig.state.records.instances[index].phase

    def has_phase(self, phase: Phase) -> Bool:
        """Whether some record is in `phase`."""
        for i in range(len(self.rig.state.records.instances)):
            if self.rig.state.records.instances[i].phase == phase:
                return True
        return False

    def last_phase_is(self, phase: Phase) -> Bool:
        """Whether the last record is in `phase`; false with no record."""
        var n = len(self.rig.state.records.instances)
        return n > 0 and self.phase_at(n - 1) == phase

    def phase_text(self) -> String:
        """The phases of the records, in order, joined with commas."""
        var names = List[String]()
        for i in range(len(self.rig.state.records.instances)):
            names.append(self.rig.state.records.instances[i].phase.name())
        return String(",").join(names)

    def unrecorded(self) raises -> List[HostRef]:
        """The machines running in the cloud that no live record accounts for,
        by the provider's id or by the acquire id. A record that is `Gone` or
        `Refused` accounts for nothing."""
        var known = List[String]()
        for i in range(len(self.rig.state.records.instances)):
            ref record = self.rig.state.records.instances[i]
            if record.phase == Phase.Gone or record.phase == Phase.Refused:
                continue
            if record.cloud_id:
                known.append(record.cloud_id.value())
            if record.acquire:
                known.append(record.acquire.value().as_str())
        var running = self.fake.running()
        var truth = self.fake.truth()
        var out = List[HostRef]()
        for i in range(len(truth)):
            ref held = truth[i]
            if held.id not in running:
                continue
            if held.id.as_str() not in known and held.acquire not in known:
                out.append(held.id.copy())
        return out^

    def gone_but_running(self) -> List[HostRef]:
        """The machines the cloud runs whose records say `Gone`: a machine read
        as gone while it exists."""
        var running = self.fake.running()
        var out = List[HostRef]()
        for i in range(len(self.rig.state.records.instances)):
            ref record = self.rig.state.records.instances[i]
            if record.phase == Phase.Gone and record.cloud_id:
                var id = HostRef(record.cloud_id.value())
                if id in running:
                    out.append(id^)
        return out^

    def blocked(self) -> Optional[Blocked]:
        """The pool's blocked reason at the last tick."""
        return self.rig.state.blocked.get(pool_name())

    def is_blocked(self, reason: Blocked) -> Bool:
        """Whether the pool's blocked reason at the last tick is `reason`."""
        var held = self.blocked()
        return Bool(held) and held.value() == reason

    def lag_list(mut self, lag_ms: UInt64):
        """Makes the cloud's list show the cloud as it was `lag_ms`
        milliseconds ago."""
        var knobs = self.fake.knobs()
        knobs.list_lag_ms = lag_ms
        self.fake.set_knobs(knobs)

    def acquires(self) -> Int:
        """How many acquire calls the cloud was sent."""
        return self.fake.count(Call.Acquire)
