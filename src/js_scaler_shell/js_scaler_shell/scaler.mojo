# =============================================================================
# scaler.mojo: the scaler of one elastic pool: the handle the server holds.
#
# The port of the `Scaler` of crates/js-lease-server/src/scaler/mod.rs. A handle: a
# copy shares one scaler. The tick itself, and what it keeps between ticks, are
# `tick.mojo` and `memory.mojo`.
#
# What differs from the Rust crate: a tick is a plain blocking call the server's
# tick loop runs on a worker, and komira has no detached thread, so the provider's
# notices are read when the caller asks (`poll_notices`: the notices the open stream
# has waiting are acted on, as the Rust reader's loop does), and an alert reaches
# its sink when the caller delivers (`flush_alerts`, or `Notifier.run_delivery` on a
# lane of the caller's own) and never on the tick.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_alert import AlertSink, Notifier
from js_registry import SessionSource
from js_scaler import (
    Budgets,
    Millis,
    NS_PER_MS,
    Records,
    Settings,
    State,
    set_insert,
)
from js_elastic import SchedulerId
from js_types import ExecMode

from .effects import Effects
from .in_flight import InFlight
from .journal import Journal
from .memory import Reader
from .tick import ALERT_QUEUE, Core


struct Scaler[E: Effects, S: SessionSource, C: Clock](Copyable, Movable):
    """The scaler of one elastic pool. A copy shares one scaler."""

    var _core: ArcPointer[Core[Self.E, Self.S, Self.C]]

    def __init__(out self, *, copy: Self):
        """A handle on the same scaler."""
        self._core = copy._core

    def __init__(
        out self,
        var effects: Self.E,
        var clock: Self.C,
        var entropy: Self.S,
        scheduler: SchedulerId,
        exec: ExecMode,
        settings: Settings,
        records: Records,
        journal: Journal,
    ):
        """A scaler for the pool `settings` describes, starting from `records`
        (what `RecordsFile.load` read), on `clock`, with `entropy` for the random
        part of each acquire id. `exec` is the mode the pool's hosts run jobs in.

        Before it returns, every machine the records show as being released is
        marked ending in the registry through `effects`. The server builds the
        scaler before it serves anything, so no hello is admitted for such a
        machine unmarked."""
        self._core = ArcPointer[Core[Self.E, Self.S, Self.C]](
            Core[Self.E, Self.S, Self.C](
                effects^,
                clock^,
                entropy^,
                scheduler,
                exec,
                settings,
                Budgets.default(),
                records,
                journal,
            )
        )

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
        """A scaler as the constructor above makes one, whose steps also hold the
        server-wide `budgets`."""
        self._core = ArcPointer[Core[Self.E, Self.S, Self.C]](
            Core[Self.E, Self.S, Self.C](
                effects^,
                clock^,
                entropy^,
                scheduler,
                exec,
                settings,
                budgets,
                records,
                journal,
            )
        )

    def reader(self) -> Reader:
        """A handle that reads the state, the count of failed saves and the
        launches out while a tick runs."""
        return self._core[].reader()

    def retry_removals(self, hosts: List[String]):
        """Adds the hosts a run before a restart could not remove from the registry
        (what `UnremovedFile.load` read) to the ones to remove, so that the first
        tick tries them again. Called after construction has marked the machines
        being released; a second call adds to the first."""
        ref core = self._core[]
        core.cell[].memory_mutex.lock()
        for ref host in hosts:
            if set_insert(core.cell[].memory.unremoved, host.copy()):
                pass
        core.cell[].memory_mutex.unlock()

    def listening(self, cap_ns: Optional[UInt64]):
        """The server's listeners are bound: the time before the scaler vouches
        for the registry's view counts from now. No tick adds more than `cap_ns`
        to the time counted, when given: a leap of the wall clock is not uptime."""
        ref core = self._core[]
        var now = Millis.new(core.clock.now_ns() // NS_PER_MS)
        core.gate_mutex.lock()
        core.gate.bound(now, cap_ns)
        core.gate_mutex.unlock()

    def set_sink[K: AlertSink](self, repeat_after_ns: UInt64):
        """Sends every alert the scaler raises to the sink `K` as well as the log:
        once when it begins to hold, again every `repeat_after_ns` while it holds,
        and again if it clears and returns. The tick only queues each alert, so a
        sink that refuses or hangs never delays it; the caller delivers them
        (`flush_alerts`). A refused alert is sent again after a wait that doubles
        up to a cap. Set once, before the first tick; a second call changes
        nothing."""
        ref core = self._core[]
        if not core.sink:
            core.sink = Optional[Notifier](Notifier(repeat_after_ns, ALERT_QUEUE))

    def flush_alerts[K: AlertSink](self, mut sink: K):
        """Delivers every alert queued for the sink through `sink`, and returns
        once each has been answered. For tests and for a program about to exit; a
        tick never calls it."""
        ref core = self._core[]
        if core.sink:
            var notifier = core.sink.value().copy()
            _ = notifier.deliver_all(sink)
            notifier.wait_idle()

    def alerts_pending(self) -> Int:
        """How many alerts are queued for the sink or being sent."""
        ref core = self._core[]
        if core.sink:
            return core.sink.value().pending()
        return 0

    def last_tick(self) -> Optional[Millis]:
        """The server's time at the end of the last tick that finished; none
        before the first. The status page shows it, and a watcher outside the
        server reads it as the server's heartbeat. A tick that cannot write the
        scaler's records does nothing else and does not finish, so the heartbeat
        stops then."""
        ref cell = self._core[].cell[]
        cell.last_mutex.lock()
        var out = Optional[Millis]()
        if cell.last:
            out = Optional[Millis](cell.last.value().now)
        cell.last_mutex.unlock()
        return out^

    def registry_complete(self) -> Bool:
        """Whether the last tick vouched for the registry's view; false before the
        first."""
        ref cell = self._core[].cell[]
        cell.last_mutex.lock()
        var out = False
        if cell.last:
            out = cell.last.value().registry_complete
        cell.last_mutex.unlock()
        return out

    def tick(self):
        """One tick. Before it, the provider's notice stream is opened if it is not
        open and the provider sends notices."""
        ref core = self._core[]
        core.listen()
        core.tick()

    def poll_notices(self):
        """Acts on each notice the open stream has waiting: a reclaim cordons the
        host and has the machine released at once, without waiting for a list."""
        self._core[].poll_notices()

    def notices_open(self) -> Bool:
        """Whether the scaler holds the provider's notice stream open: false before
        the first tick, and for a provider that sends no notices."""
        return self._core[].notices_open()

    def reclaims_ignored(self) -> UInt64:
        """How many reclaim notices named no machine of the scaler's records since
        it started. Such a notice changes nothing."""
        ref core = self._core[]
        core.reclaim_mutex.lock()
        var out = core.reclaims_ignored
        core.reclaim_mutex.unlock()
        return out

    def reset_brake(self, pool: String) -> Bool:
        """Asks for the failure brake of `pool` to be reset at the next tick: its
        count, its trip and its cooldown are cleared and the records written.
        Idempotent. The pool is the server's own or one the records still hold a
        brake for (a pool taken out of the file keeps its trip, and its alert,
        until this is asked); false, and nothing done, for any other name."""
        ref core = self._core[]
        var held = self.reader().state().records.brake.contains(pool)
        var known = held or pool == core.settings.pool
        if known:
            core.brake_mutex.lock()
            _ = set_insert(core.brake_resets, pool.copy())
            core.brake_mutex.unlock()
        return known

    def settings(self) -> Settings:
        """The settings the scaler was built with."""
        return self._core[].settings.copy()

    def state(self) -> State:
        """What the last tick left: the records, why each pool launches nothing,
        what a plan pool would launch."""
        return self.reader().state()

    def alerts(self) -> List[String]:
        """What an operator must act on now, one line each: what the shell logs
        once while it holds, as of the last tick."""
        ref cell = self._core[].cell[]
        var out = List[String]()
        cell.memory_mutex.lock()
        for i in range(len(cell.memory.alerts)):
            out.append(cell.memory.alerts.value_at(i))
        cell.memory_mutex.unlock()
        return out^

    def save_errors(self) -> UInt64:
        """How many times the records, or the file of hosts the registry refused to
        remove, could not be written since the scaler started."""
        return self.reader().save_errors()

    def in_flight(self) -> List[InFlight]:
        """The launches whose provider call is out now: each acquire a tick has
        handed to the provider and whose answer has not come back, with when it was
        called. Read while a tick runs, without waiting for the call."""
        return self.reader().in_flight()
