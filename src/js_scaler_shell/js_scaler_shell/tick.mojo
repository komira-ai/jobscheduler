# =============================================================================
# tick.mojo: the scaler's shell core: `js_scaler.step` run on the server's tick.
#
# The port of crates/js-lease-server/src/scaler/mod.rs (the part that is not the
# handle: `scaler.mojo`). Once per tick the core reads the job tables, the registry
# and the provider, calls the pure step, and runs the actions it returns in order.
# Everything it does to the world goes through `Effects`. No lock of the registry
# or of the shell's own memory is held across an effects call: a tick works on a
# copy of the memory and swaps the copy in when it is done, so a reader never waits
# for a provider's call. `one_tick` is held for the whole tick, so that two ticks
# never run together; only a tick waits for it.
#
# What waits for a machine and which hosts are in use are read from the job tables
# (`jobs.mojo`): each queued job without an allocation is a waiting request, and a
# host is busy while a live allocation is on it. A tick whose read of the tables
# fails does nothing else, since an unknown host is not an idle one.
#
# The rules of the shell, each tested with a fake `Effects`:
#
# - The records are written first. If they cannot be written the tick does nothing
#   else and the step's result is dropped, so the next tick decides again from the
#   same state. No launch, drain or release runs before the file holds the records
#   they depend on.
# - A machine is not released while its host holds work, read again just before the
#   release (`Effects.holds_work`): a live job allocation.
# - A machine whose record is `Releasing` is marked ending in the registry before
#   the step's other calls and before the server admits any hello after a restart
#   (`Core.__init__`).
# - The shell vouches for what the step cannot know: a registry view is complete
#   only once the server has been listening for `REGISTRY_FLOOR_NS` and every host
#   it knows of has said hello again or `REGISTRY_QUIET_NS` has passed
#   (`complete.mojo`); a silent host books nothing when no live job allocation is on
#   it; a machine is "not found" when a read by id says the provider no longer has
#   it; the acquire ids the provider has an unresolved call for are the provider's
#   own.
# - The hosts the registry refused to remove are kept in a set, tried again at
#   every tick. A host is added and the file written before the registry is asked
#   to remove it, and dropped (and the file written again) only after the registry
#   has removed it. A tick writes the file at most once after a failed write and
#   counts one error for it.
# - Nothing here reads a clock or draws a random value directly: the clock and the
#   `SessionSource` are the caller's.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from clock import Clock
from js_alert import Notifier
from js_elastic import (
    Held,
    HostRef,
    ProviderEvent,
    Released,
    SchedulerId,
)
from js_jobs import JobStoreError
from js_registry import Busy, HostView, SessionSource
from js_scaler import (
    AcquireResult,
    Action,
    Budgets,
    HostFacts,
    Input,
    Millis,
    NS_PER_MS,
    OfferCooldown,
    OrderedMap,
    Phase,
    PoolInput,
    Records,
    ReleaseResult,
    Settings,
    State,
    set_contains,
    set_insert,
    set_remove,
    step,
)
from js_sched.failover import Refused
from js_types import ExecMode, HostId, HostState, JobId, RequestId, TextMap, Timestamp

from .alert import alerts
from .complete import Gate
from .effects import Call, Effects, JobTables
from .events import Named, named
from .journal import Journal
from .jobs import Queued, in_use, demand, pass_two, request_id
from .memory import Answers, Cell, Listen, Memory, Reader, Snapshot
from .view import host_facts, open_to_jobs

# The most alerts waiting for the sink; beyond it the oldest is dropped and counted.
comptime ALERT_QUEUE = 64


def releasing(records: Records) -> List[String]:
    """The names of the machines of `records` that are being released."""
    var out = List[String]()
    for ref record in records.instances:
        if record.phase == Phase.Releasing:
            out.append(record.name.copy())
    return out^


def tail(bytes: List[UInt8]) -> List[UInt8]:
    """The last 16 bytes of a random value: the part that differs between the
    values of a deterministic source."""
    var out = List[UInt8]()
    var from_at = len(bytes) - 16 if len(bytes) > 16 else 0
    for i in range(from_at, len(bytes)):
        out.append(bytes[i])
    return out^


def _say_release(journal: Journal, host: String, answer: Released):
    """Says an answer to a release that is neither "gone" nor "being terminated":
    the step repeats the release at every tick, and the machine stays up and is
    paid for until the provider says otherwise."""
    if answer.is_refused():
        journal.warn(
            "the provider refused to release the machine; it is tried again host="
            + host
            + " claim="
            + String(answer.claim)
        )
    elif answer.is_unknown():
        journal.warn(
            "the provider gave no answer to a release; it is tried again host=" + host
        )


def _log_mismatch(journal: Journal, cooled: OfferCooldown):
    """The log line of a hello that did not match its offer: the host, the
    provider, offer and zone that are cooled down and until when (milliseconds
    since the epoch), and every dimension that failed. It holds no credential."""
    var failed = String()
    for i in range(len(cooled.failed)):
        if i > 0:
            failed += ", "
        failed += cooled.failed[i].name()
    var zone = String("-")
    if cooled.zone:
        zone = cooled.zone.value().copy()
    journal.warn(
        "the machine's hello does not match the offer it was acquired for: the"
        " machine is released, the offer is cooled down and a failed boot is"
        " counted toward the pool's brake host="
        + cooled.host
        + " provider="
        + cooled.provider
        + " offer="
        + cooled.offer
        + " zone="
        + zone
        + " until_ms="
        + String(cooled.until.as_millis())
        + " failed="
        + failed
    )


def _log_refusal(journal: Journal, refused: Refused):
    """The log line of one refused acquire: the provider, offer and zone and the
    code, and for `quota` the instance type and region passed over and until when
    (milliseconds since the epoch)."""
    var zone = String("-")
    if refused.zone:
        zone = refused.zone.value().copy()
    var head = (
        " provider="
        + refused.provider.as_str()
        + " offer="
        + refused.offer
        + " zone="
        + zone
        + " code="
        + String(refused.code)
    )
    if refused.passed_over:
        ref over = refused.passed_over.value()
        var region = String("-")
        if over.key.region:
            region = over.key.region.value().copy()
        journal.info(
            "acquire refused: the instance type is passed over in the region until"
            " the time given"
            + head
            + " instance_type="
            + over.key.instance_type
            + " region="
            + region
            + " until_ms="
            + String(over.until.millis())
        )
    else:
        journal.info(
            "acquire refused: the next zone, offer or provider is asked" + head
        )


struct Read(Movable):
    """A tick's reading of the world: the step's input and the job of each waiting
    request, by request id."""

    var input: Input
    var jobs: OrderedMap[RequestId, JobId]

    def __init__(out self, var input: Input, var jobs: OrderedMap[RequestId, JobId]):
        self.input = input^
        self.jobs = jobs^


struct Core[E: Effects, S: SessionSource, C: Clock](Movable):
    """What a `Scaler` handle shares: the effects, the clock, the source of
    randomness, the settings and everything the shell keeps between ticks."""

    var effects: Self.E
    var clock: Self.C
    var entropy: Self.S
    var scheduler: SchedulerId
    var exec: ExecMode
    var settings: Settings
    # The server-wide totals every step is given.
    var budgets: Budgets
    var journal: Journal
    # The memory and the last tick's snapshot.
    var cell: ArcPointer[Cell]
    # What decides whether the registry's view is complete.
    var gate_mutex: SpinMutex
    var gate: Gate
    # Held for the whole of a tick, so that two ticks never work on the same copy.
    var one_tick: SpinMutex
    # The pools whose failure brake an operator has asked to reset and no tick has
    # taken yet. The next tick takes them and puts them back if its records were not
    # written.
    var brake_mutex: SpinMutex
    var brake_resets: List[String]
    # The provider ids of reclaimed machines that no tick has written records for
    # yet, and the count of notices that named no machine of the records.
    var reclaim_mutex: SpinMutex
    var reclaimed: List[String]
    var reclaims_ignored: UInt64
    # Whether the provider's notice stream is open, and the stream.
    var listen_mutex: SpinMutex
    var listening: Listen
    var stream: Optional[Self.E.Events]
    # Where each alert is sent besides the log; set once.
    var sink: Optional[Notifier]

    def __init__(
        out self,
        var effects: Self.E,
        var clock: Self.C,
        var entropy: Self.S,
        scheduler: SchedulerId,
        exec: ExecMode,
        settings: Settings,
        budgets: Budgets,
        records: Records,
        journal: Journal,
    ):
        for ref name in releasing(records):
            effects.call(Call.MarkEnding, name)
        var now = Millis.new(clock.now_ns() // NS_PER_MS)
        self.effects = effects^
        self.clock = clock^
        self.entropy = entropy^
        self.scheduler = scheduler.copy()
        self.exec = exec
        self.settings = settings.copy()
        self.budgets = budgets.copy()
        self.journal = journal.copy()
        self.cell = ArcPointer[Cell](Cell(Memory(State.new(records.copy()))))
        self.gate_mutex = SpinMutex()
        self.gate = Gate.starting(now)
        self.one_tick = SpinMutex()
        self.brake_mutex = SpinMutex()
        self.brake_resets = List[String]()
        self.reclaim_mutex = SpinMutex()
        self.reclaimed = List[String]()
        self.reclaims_ignored = 0
        self.listen_mutex = SpinMutex()
        self.listening = Listen.Closed
        self.stream = Optional[Self.E.Events]()
        self.sink = Optional[Notifier]()

    def _now(self) -> Millis:
        return Millis.new(self.clock.now_ns() // NS_PER_MS)

    def reader(self) -> Reader:
        """A reader of the state, the count of failed saves and the launches out."""
        return Reader(self.cell)

    # -- the tick ---------------------------------------------------------------

    def tick(mut self):
        """One tick, on a copy of the memory: the lock of the memory is taken to
        copy it and to put the copy back, and not while a call is made."""
        self.one_tick.lock()
        var now = self._now()
        var work = self.cell[].memory_copy()
        work.unremoved_failed = False
        self._retry_removes(work)
        var fetches = self.effects.catalog_fetches()
        var refreshed = fetches != work.catalog_fetches
        work.catalog_fetches = fetches
        var made = self._input(work, now)
        if not made:
            self.cell[].swap_in(work^)
            self.one_tick.unlock()
            return
        var read = made.take()
        for i in range(len(read.input.pools)):
            read.input.pools[i].catalog_refreshed = refreshed
        self.brake_mutex.lock()
        var asked = self.brake_resets.copy()
        self.brake_resets = List[String]()
        self.brake_mutex.unlock()
        read.input.brake_resets = asked.copy()
        self.reclaim_mutex.lock()
        var reclaimed = self.reclaimed.copy()
        self.reclaimed = List[String]()
        self.reclaim_mutex.unlock()
        read.input.reclaimed = reclaimed.copy()
        var stepped = step(work.state.copy(), read.input, now)
        var next = stepped.state.copy()
        var answers = self._run(work, stepped.actions)
        if not answers:
            # The records were not written, so the reset is not made and the
            # reclaims are not acted on: ask again.
            self.brake_mutex.lock()
            for ref pool in asked:
                _ = set_insert(self.brake_resets, pool.copy())
            self.brake_mutex.unlock()
            self.reclaim_mutex.lock()
            for ref id in reclaimed:
                _ = set_insert(self.reclaimed, id.copy())
            self.reclaim_mutex.unlock()
            self.cell[].swap_in(work^)
            self.one_tick.unlock()
            return
        self._report(work, next, read.input, now)
        self.effects.pass_two(pass_two(next, read.jobs))
        work.reserved.note(next.launched, read.jobs)
        work.state = next^
        var kept = answers.take()
        work.acquired = kept.acquired.copy()
        work.released = kept.released.copy()
        self.cell[].swap_in(work^)
        self.cell[].last_mutex.lock()
        self.cell[].last = Optional[Snapshot](Snapshot(read.input.registry_complete, now))
        self.cell[].last_mutex.unlock()
        self.one_tick.unlock()

    def _retry_removes(mut self, mut memory: Memory):
        """Tries again the removals of hosts from the registry that it refused. The
        file is written once before them (a write that failed earlier) and once
        after, and not between: a tick that cannot write counts one error."""
        self._flush_unremoved(memory)
        var pending = memory.unremoved.copy()
        for ref host in pending:
            self._ask_removal(memory, host, False)
        self._flush_unremoved(memory)

    def _flush_unremoved(mut self, mut memory: Memory):
        """Writes the set of hosts the registry refused to remove when it differs
        from the file's. After a failed write nothing more is tried in the tick:
        the failure is counted once and the next tick writes again."""
        if not memory.unremoved_dirty or memory.unremoved_failed:
            return
        try:
            self.effects.save_unremoved(memory.unremoved)
            memory.unremoved_dirty = False
        except why:
            self.journal.warn(
                "cannot write the hosts the registry did not remove; it is tried again"
                " why="
                + String(why)
            )
            memory.save_errors += 1
            memory.unremoved_failed = True

    def _remove(mut self, mut memory: Memory, host: String):
        """Takes the host of a machine that is gone out of the registry. A host not
        yet in the set is added and the file written first, so that a crash after
        the registry's refusal leaves the host in the file; a failed write does not
        stop the removal."""
        var added = set_insert(memory.unremoved, host.copy())
        memory.unremoved_dirty = memory.unremoved_dirty or added
        self._flush_unremoved(memory)
        self._ask_removal(memory, host, added)
        self._flush_unremoved(memory)

    def _ask_removal(mut self, mut memory: Memory, host: String, added: Bool):
        """Asks the registry to remove the host, and drops it from the set when it
        did. The refusal is a warning the first time only (`added`): the same
        refusal at each later tick (a lease can last until its maximum wall time)
        is a debug line, and the alert says it once for as long as it holds."""
        try:
            self.effects.remove(host)
            if set_remove(memory.unremoved, host):
                memory.unremoved_dirty = True
        except why:
            if added:
                self.journal.warn(
                    "the registry did not remove the host of a machine that is gone; it"
                    " is tried again host="
                    + host
                    + " why="
                    + String(why)
                )
            else:
                self.journal.debug(
                    "the registry still does not remove the host of a machine that is"
                    " gone host="
                    + host
                    + " why="
                    + String(why)
                )

    def _report(self, mut memory: Memory, next: State, input: Input, now: Millis):
        """Says what the step did that an operator should see: each machine
        released because its host was silent, each refused acquire, each hello that
        did not match its offer, each hello of a machine with no offer record, and
        each alert that was not already said."""
        for ref name in next.silent_released:
            self.journal.warn(
                "released a machine whose host was silent and booked nothing host="
                + name
            )
        for ref refused in next.refusals:
            _log_refusal(self.journal, refused)
        for ref cooled in next.mismatched:
            _log_mismatch(self.journal, cooled)
        for ref name in next.unverified:
            self.journal.warn(
                "no offer record was found for the machine; its hello was checked"
                " against the pool's capabilities only host="
                + name
            )
        var found = alerts(next, input, now, self.settings, memory.unremoved)
        var said = TextMap()
        for i in range(len(found)):
            var key = found.key_at(i)
            var message = found.value_at(i)
            if not memory.alerts.contains(key):
                self.journal.warn(message)
            _ = said.insert(key^, message^)
        if self.sink:
            var notifier = self.sink.value().copy()
            notifier.observe(now.as_millis() * NS_PER_MS, said)
        memory.alerts = found^

    def _not_found(self, state: State, views: List[HostView]) -> List[String]:
        """The machines the provider no longer has, as far as the records and the
        registry tell where to look: a registered or draining machine whose host
        the registry does not hear from, read by id."""
        var heard = List[String]()
        for ref host in views:
            if host.state == HostState.Live:
                _ = set_insert(heard, host.id.as_str())
        var out = List[String]()
        for ref record in state.records.instances:
            if record.phase != Phase.Registered and record.phase != Phase.Draining:
                continue
            if set_contains(heard, record.name):
                continue
            if record.cloud_id and self.effects.is_gone(HostRef(record.cloud_id.value())):
                out.append(record.name.copy())
        return out^

    def _registry_complete(mut self, records: Records, views: List[HostView], now: Millis) -> Bool:
        """The verdict of this tick for the step's `registry_complete`."""
        var live = List[String]()
        for ref view in views:
            if view.state == HostState.Live:
                live.append(view.id.as_str())
        self.gate_mutex.lock()
        var done = self.gate.observe(now, records, live)
        self.gate_mutex.unlock()
        return done

    def _input(mut self, mut memory: Memory, now: Millis) -> Optional[Read]:
        """The step's input: the job tables, the registry's hosts, the pool's
        checks and the provider's list, the answers of the last tick's calls, and
        random values for the launches this step may make; with the job of each
        waiting request, by request id. The reservations of `memory` that no
        longer hold are let go first (`jobs.mojo`). None, and nothing read but the
        tables, when the job tables cannot be read: demand and the hosts in use are
        not known, and an unknown host is not idle, so the tick does nothing and the
        next one reads again."""
        var read_tables = JobTables()
        try:
            read_tables = self.effects.jobs()
        except err:
            self.journal.warn(
                "cannot read the job tables; the scaler does nothing this tick err="
                + String(err)
            )
            return Optional[Read]()
        var checked = self.effects.checks()
        var held = Optional[List[Held]]()
        try:
            held = Optional[List[Held]](self.effects.list())
        except err:
            self.journal.warn(
                "cannot list the provider's machines; nothing is launched err="
                + String(err)
            )
        var views = self.effects.hosts()
        var complete = self._registry_complete(memory.state.records, views, now)
        var not_found = self._not_found(memory.state, views)
        var at = Timestamp.from_millis(self._now().as_millis())
        var open = List[HostId]()
        for ref view in views:
            if open_to_jobs(view, at):
                open.append(view.id.copy())
        var used = in_use(read_tables.live)
        var hosts = List[HostFacts]()
        for ref host in views:
            var allocated = False
            for ref each in used:
                if each == host.id:
                    allocated = True
                    break
            hosts.append(host_facts(host, self.settings.pool, self.exec, allocated))
        # A job read queued and then found among the live allocations was placed
        # between the two reads: it waits for nothing.
        var whole_host = self.effects.whole_host()
        var queued = List[Queued]()
        for ref job in read_tables.queued:
            var placed = False
            for ref live in read_tables.live:
                if live.job == job.id:
                    placed = True
                    break
            if placed:
                continue
            var request = request_id(job.id)
            if request:
                queued.append(Queued(job.id.copy(), request.take(), demand(job, whole_host)))
        memory.reserved.settle(queued, memory.state.records, hosts, open)
        var ids = OrderedMap[RequestId, JobId]()
        for ref each in queued:
            ids.insert(each.request.copy(), each.job.copy())
        var waiting = memory.reserved.waiting(queued)
        var draws = List[List[UInt8]]()
        for _ in range(self.settings.max_step):
            var fresh = self.entropy.fresh()
            if fresh:
                draws.append(tail(fresh.value()))
        var pool = PoolInput(
            settings=self.settings.copy(),
            health=checked.health,
            offers=checked.offers.copy(),
            later_offers=self.effects.later_offers(now),
            held=held^,
            listed_by=self.effects.listed_by(),
            unresolved=self.effects.unresolved(),
            catalog_refreshed=False,
        )
        var pools = List[PoolInput]()
        pools.append(pool^)
        var input = Input(
            scheduler=self.scheduler.copy(),
            pools=pools^,
            waiting=waiting^,
            hosts=hosts^,
            registry_complete=complete,
            acquired=memory.acquired.copy(),
            released=memory.released.copy(),
            not_found=not_found^,
            entropy=draws^,
            budgets=self.budgets.copy(),
            brake_resets=List[String](),
            reclaimed=List[String](),
        )
        return Optional[Read](Read(input^, ids^))

    def _run(mut self, mut memory: Memory, actions: List[Action]) -> Optional[Answers]:
        """Runs the step's actions in order. None when the records could not be
        written, which is the first action of a step that changed them: nothing
        else is run."""
        var acquired = List[AcquireResult]()
        var released = List[ReleaseResult]()
        for ref action in actions:
            if action.is_kind(Action.SAVE):
                var records = action.records().value().copy()
                try:
                    self.effects.save(records)
                except why:
                    self.journal.warn(
                        "cannot write the scaler's records; nothing else is done this"
                        " tick why="
                        + String(why)
                    )
                    memory.save_errors += 1
                    return Optional[Answers]()
                for ref name in releasing(records):
                    self.effects.call(Call.MarkEnding, name)
            elif action.is_kind(Action.ACQUIRE):
                var plan = action.plan().value().copy()
                var landing = self.cell[].in_flight.begin(plan, self._now())
                var answer = self.effects.acquire(plan)
                landing.end()
                acquired.append(AcquireResult(plan.acquire.copy(), plan.attempt, answer^))
            elif action.is_kind(Action.DRAIN):
                self.effects.call(Call.Drain, action.host())
            elif action.is_kind(Action.RETIRE):
                self.effects.call(Call.Retire, action.host())
            elif action.is_kind(Action.UNDRAIN):
                self.effects.call(Call.Undrain, action.host())
            elif action.is_kind(Action.RELEASE_HOST):
                self.effects.call(Call.ReleaseHost, action.host())
            elif action.is_kind(Action.RELEASE):
                var host = action.host()
                if self.effects.holds_work(host):
                    self.journal.warn(
                        "the host holds a job allocation; the machine is not released"
                        " until it ends host="
                        + host
                    )
                else:
                    var answer = self.effects.release(action.release_id().value())
                    _say_release(self.journal, host, answer)
                    released.append(ReleaseResult(host^, answer^))
            elif action.is_kind(Action.FORGET_NETWORK):
                self.effects.forget(action.host())
            else:
                self._remove(memory, action.host())
        return Optional[Answers](Answers(acquired^, released^))

    # -- the provider's notices ---------------------------------------------------

    def listen(mut self):
        """Opens the provider's stream if it is not open and the provider has one.
        Called before every tick the server runs."""
        self.listen_mutex.lock()
        if self.listening != Listen.Closed:
            self.listen_mutex.unlock()
            return
        var stream = self.effects.events()
        if not stream:
            self.journal.debug(
                "the provider sends no notices; its list shows what it reclaims"
            )
            self.listening = Listen.Unsupported
        else:
            self.stream = stream^
            self.listening = Listen.Open
        self.listen_mutex.unlock()

    def notices_open(mut self) -> Bool:
        """Whether the provider's stream is open."""
        self.listen_mutex.lock()
        var open = self.listening == Listen.Open
        self.listen_mutex.unlock()
        return open

    def _next_notice(mut self) -> Optional[ProviderEvent]:
        self.listen_mutex.lock()
        var out = Optional[ProviderEvent]()
        if self.listening == Listen.Open:
            out = self.stream.value().next()
        self.listen_mutex.unlock()
        return out^

    def poll_notices(mut self):
        """Acts on each notice the open stream has waiting."""
        while True:
            var event = self._next_notice()
            if not event:
                return
            self._notice(event.value())

    def _notice(mut self, event: ProviderEvent):
        """Acts on one notice: a reclaim of a machine the records hold cordons its
        host (if the host has said hello), adds the id to the step's `reclaimed` and
        runs a tick at once. The id is kept until a tick that carried it has written
        its records."""
        var id = event.reclaimed()
        self.cell[].memory_mutex.lock()
        var found = named(self.cell[].memory.state.records, self.settings.pool, id)
        self.cell[].memory_mutex.unlock()
        if found.kind == Named.ENDING:
            self.journal.debug(
                "a reclaim notice for a machine already being released id=" + id.as_str()
            )
            return
        if found.kind == Named.UNKNOWN:
            self.journal.warn(
                "a reclaim notice names no machine the records know; it is ignored,"
                " and the list shows the reclaim if the machine is ours id="
                + id.as_str()
            )
            self.reclaim_mutex.lock()
            self.reclaims_ignored += 1
            self.reclaim_mutex.unlock()
            return
        self.reclaim_mutex.lock()
        var fresh = set_insert(self.reclaimed, id.as_str())
        self.reclaim_mutex.unlock()
        if not fresh:
            self.journal.debug("a repeated reclaim notice host=" + found.host)
            return
        self.journal.warn(
            "the provider reclaimed the machine; its host is cordoned and it is"
            " released now host="
            + found.host
            + " id="
            + id.as_str()
        )
        if found.joined:
            self.effects.call(Call.Cordon, found.host)
        self.tick()
