# =============================================================================
# placer.mojo: the placer the registry and the server hold: the engine behind a lock, the clock, the outcomes noted, and the registry's calls.
#
# The port of crates/js-sched-placer/src/place.rs: `SchedPlacer`, `Tell`, `farm_time`,
# `with_*`, `engine`, `free_engine`, `caught_up`, `tell`, `engine_changes`,
# `host_seen`, `pass`, `now`, `note_outcomes`, `restore_outcomes`,
# `take_outcomes`, `load_of`, `hosts_kept`, `passes_skipped`, the `Default`
# placer and the `js_registry.Placer` calls. `sized_from_of` is in
# placer_sizes.mojo.
#
# The registry tells the placer of its hosts under its own lock and a pass holds
# the engine for as long as it decides, so a call of the registry never waits for
# the engine: when the engine is free it is told at once, and when a pass holds
# it the call is kept, in the order the registry made it, and the engine is told
# first thing when it is next taken (`engine`).
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`) are the
#     `impl Engine` blocks; `Tell.apply` calls them.
#   - A copy of a `SchedPlacer` is the same placer: its state is one
#     `PlacerCell` behind an `ArcPointer`.
#   - Every `Mutex` is a `SpinMutex` of the cell, which has no poisoning. The
#     engine's lock, the pass's lock and the tables' lock are taken through a
#     guard (`EngineGuard`, `PassGuard`) that frees the lock when it is dropped
#     (also when an error is raised through the function that holds it) or when
#     `release` is called; Mojo drops a value after its last use, so a guard that
#     must be held to a point is released there. The other state (the calls kept
#     for the engine, the outcomes, what the last pass saw, where its walk ended,
#     the counts) is guarded by one leaf lock, `PlacerCell.leaf`, taken for a
#     moment and never while another lock is waited for.
#   - The counts Rust keeps in atomics (`changes`, `tables_changed`,
#     `tables_reshaped`, `skipped`) are plain fields under the leaf lock.
#   - `with_cold_memory_on`, `with_cold_cpu_on` and `with_curve_settings` set
#     the fields `Engine.with_*` sets, in place: the engine lives in a shared
#     cell and cannot be moved out of it.
#   - The placer is generic over its clock `C` (no trait object). Its clock reads
#     nanoseconds; the farm time and the timestamp are those divided down to
#     milliseconds.
#   - `SchedPlacer.default()` is the free function `default_placer`.
#   - `passes_skipped`, `load_of` and `hosts_kept` (test-support in Rust) are
#     always there.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock, ManualClock
from js_registry import Placer
from js_sched import LoadView
from js_sched.ordered import OrderedMap
from js_sched.queue_status import Outcome
from js_types import HostId, JobId, Shape, Timestamp
from js_types.sched import FarmTime
from js_types.sched.usage import NodeLoad
from sync import SpinMutex

from .curves import CurveSettings, CurveView, MemoryShadowView
from .engine import Engine, Settings
from .engine_hosts import (
    curve_view as engine_curve_view,
    heard_changed,
    hosts_kept as engine_hosts_kept,
    host_gone as engine_host_gone,
    host_reshaped as engine_host_reshaped,
    host_up as engine_host_up,
    load_of as engine_load_of,
    memory_shadow_view as engine_memory_shadow_view,
    telemetry as engine_telemetry,
)
from .engine_memory import jobs_memory_heard
from .seen import Kept, Seen
from .sizes_base import ColdCpuOn, ColdMemoryOn
from .sizes_budget_on import set_profile_budget
from .sizes_profile_bound import ProfileBudget
from .telemetry import Telemetry
from .walk_end import Resume
from .walker import Walker


struct Tell(Copyable, Movable):
    """What the registry told the placer while a pass held the engine, kept to be applied when the pass ends (plan R1: the re-expression of the Rust `Tell` enum)."""

    var _tag: UInt8
    """Which call: 0 host_up, 1 host_reshaped, 2 heard, 3 jobs_memory, 4 host_gone."""
    var host: HostId
    """The host the call is about."""
    var shape: Optional[Shape]
    """The shape, for host_up and host_reshaped."""
    var load: Optional[NodeLoad]
    """The reading, for heard."""
    var memory: OrderedMap[String, UInt64]
    """What each job holds, for jobs_memory."""
    var at: FarmTime
    """When the call was heard."""

    def __init__(out self, tag: UInt8, var host: HostId, at: FarmTime):
        """A call of kind `tag` about `host` heard at `at`."""
        self._tag = tag
        self.host = host^
        self.shape = Optional[Shape]()
        self.load = Optional[NodeLoad]()
        self.memory = OrderedMap[String, UInt64]()
        self.at = at

    def apply(self, mut engine: Engine) -> Bool:
        """Tells `engine`, answering whether that changed what a pass reads of it (`Tell::apply`)."""
        if self._tag == 0:
            engine_host_up(engine, self.host, self.shape.value(), self.at)
            return True
        if self._tag == 1:
            # The host is placed by its new shape from the next pass: a host
            # refused every job for want of swap may take one now.
            engine_host_reshaped(engine, self.host, self.shape.value(), self.at)
            return True
        if self._tag == 2:
            return heard_changed(engine, self.host, self.load.copy(), self.at)
        if self._tag == 3:
            # Like a load reading, what the jobs hold is no change a pass waits
            # for: the next pass that runs reads it.
            jobs_memory_heard(engine, self.host, self.memory.copy(), self.at)
            return False
        engine_host_gone(engine, self.host)
        return True


struct PlacerCell(Movable):
    """What the copies of one `SchedPlacer` share: the engine, the count of what changed in it, the passes skipped, the outcomes noted and the calls told during a pass."""

    var engine: Engine
    """The engine, guarded by `engine_lock`."""
    var engine_lock: SpinMutex
    """The engine's lock: held through an `EngineGuard`."""
    var pass_lock: SpinMutex
    """The lock of one pass over the queued jobs: taken before the engine's lock, never under it (`PassGuard`)."""
    var tables_lock: SpinMutex
    """The lock of `tables`, held while the job tables are read. A leaf."""
    var leaf: SpinMutex
    """The lock of every field below; held for a moment, and never while another lock is waited for."""
    var changes: UInt64
    """How many calls changed what a pass reads of the engine."""
    var skipped: UInt64
    """How many passes found nothing changed and did nothing."""
    var outcomes: OrderedMap[JobId, List[Outcome]]
    """The outcomes noted for the queue status, by job."""
    var told: List[Tell]
    """The calls told while a pass held the engine."""
    var seen: Optional[Seen]
    """What the last pass over the queued jobs that ran found, while it failed nothing."""
    var resume: Optional[Resume[Walker]]
    """Where the walk of the last pass that ran ended, while that pass placed nothing and failed nothing."""
    var tables: Optional[Kept]
    """The job tables the last pass read; guarded by `tables_lock`, not by `leaf`."""
    var tables_changed: UInt64
    """How many changes of what the job tables hold were counted."""
    var tables_reshaped: UInt64
    """How many of those changes were other than a job newly queued."""

    def __init__(out self, var engine: Engine):
        """A cell around `engine`."""
        self.engine = engine^
        self.engine_lock = SpinMutex()
        self.pass_lock = SpinMutex()
        self.tables_lock = SpinMutex()
        self.leaf = SpinMutex()
        self.changes = 0
        self.skipped = 0
        self.outcomes = OrderedMap[JobId, List[Outcome]]()
        self.told = List[Tell]()
        self.seen = Optional[Seen]()
        self.resume = Optional[Resume[Walker]]()
        self.tables = Optional[Kept]()
        self.tables_changed = 0
        self.tables_reshaped = 0


struct EngineGuard(Movable):
    """The engine under its lock, told first of the calls kept for it (`MutexGuard<Engine>`). Read the engine as `guard.cell[].engine`; the lock is let go when the guard is dropped or `release` is called."""

    var cell: ArcPointer[PlacerCell]
    """The placer's cell, whose engine the guard holds."""
    var _held: Bool

    def __init__(out self, var cell: ArcPointer[PlacerCell]):
        """A guard of `cell`, whose engine lock the caller took."""
        self.cell = cell^
        self._held = True

    def release(mut self):
        """Lets go of the engine's lock now; a guard released is held no more."""
        if self._held:
            self._held = False
            self.cell[].engine_lock.unlock()

    def __del__(deinit self):
        """Lets go of the engine's lock when the guard is dropped."""
        if self._held:
            self.cell[].engine_lock.unlock()


struct PassGuard(Movable):
    """The lock of one pass over the queued jobs, held until the guard is dropped or `release` is called (`pass`)."""

    var cell: ArcPointer[PlacerCell]
    """The placer's cell."""
    var _held: Bool

    def __init__(out self, var cell: ArcPointer[PlacerCell]):
        """A guard of `cell`, whose pass lock the caller took."""
        self.cell = cell^
        self._held = True

    def release(mut self):
        """Lets go of the pass's lock now."""
        if self._held:
            self._held = False
            self.cell[].pass_lock.unlock()

    def __del__(deinit self):
        """Lets go of the pass's lock when the guard is dropped."""
        if self._held:
            self.cell[].pass_lock.unlock()


struct SchedPlacer[C: Clock & Copyable](Placer, Copyable, Movable):
    """The placer: the engine behind a lock, read at the clock `C`. A copy is the same placer (it shares its cell behind an `ArcPointer`), so the registry and the server hold one."""

    var clock: Self.C
    """The clock the placer reads."""
    var cell: ArcPointer[PlacerCell]
    """What the copies share."""

    def __init__(out self, var settings: Settings, var clock: Self.C):
        """A placer of `settings`, reading `clock` (`SchedPlacer::new`)."""
        var now = FarmTime.from_millis(clock.now_ns() // 1_000_000)
        self.cell = ArcPointer[PlacerCell](PlacerCell(Engine.build(settings^, now)))
        self.clock = clock^

    def with_cold_memory_on(var self, on: ColdMemoryOn) -> Self:
        """The placer with the cold memory of `on` (`with_cold_memory_on`)."""
        self.cell[].engine.sizes.cold_on = on.copy()
        return self^

    def with_cold_cpu_on(var self, on: ColdCpuOn) -> Self:
        """The placer with the cold CPU of `on` (`with_cold_cpu_on`)."""
        self.cell[].engine.sizes.cold_cpu_on = on.copy()
        return self^

    def with_curve_settings(var self, var curve: CurveSettings) -> Self:
        """The placer with the curve settings `curve` (`with_curve_settings`)."""
        ref engine = self.cell[].engine
        engine.sizes.kind_curves = curve.kinds
        engine.curve = curve^
        return self^

    def with_profile_budget(var self, budget: ProfileBudget) -> Self:
        """The placer with the profile budget `budget` (`with_profile_budget`)."""
        var `guard` = self.engine()
        set_profile_budget(`guard`.cell[].engine.sizes, budget)
        `guard`.release()
        return self^

    def curve_view(self) -> Optional[CurveView]:
        """What `/metrics` reads of the curve mode (`curve_view`)."""
        var `guard` = self.engine()
        var out = engine_curve_view(`guard`.cell[].engine)
        `guard`.release()
        return out^

    def telemetry(self) -> Telemetry:
        """What `/metrics` reads of the placement (`telemetry`)."""
        var `guard` = self.engine()
        var out = engine_telemetry(`guard`.cell[].engine)
        `guard`.release()
        return out^

    def memory_shadow_view(self) -> Optional[MemoryShadowView]:
        """What `/metrics` reads of the memory shadow (`memory_shadow_view`)."""
        var `guard` = self.engine()
        var out = engine_memory_shadow_view(`guard`.cell[].engine)
        `guard`.release()
        return out^

    def engine(self) -> EngineGuard:
        """The engine, under its lock, told first of the registry's calls that found it held (`engine`). The lock is let go when the guard is dropped."""
        self.cell[].engine_lock.lock()
        var `guard` = EngineGuard(self.cell.copy())
        self._caught_up()
        return `guard`^

    def free_engine(self) -> Optional[EngineGuard]:
        """The engine, under its lock and told of the kept calls, when no one holds it; none, without waiting, while a pass does (`free_engine`)."""
        if not self.cell[].engine_lock.try_lock():
            return Optional[EngineGuard]()
        var `guard` = EngineGuard(self.cell.copy())
        self._caught_up()
        return Optional[EngineGuard](`guard`^)

    def _caught_up(self):
        """The engine, which the caller holds, told of the calls kept for it, in the order they came, each counted as it is told when it answers that it changed something (`caught_up`). A pass reads the count after the engine is caught up (`seen_now`), so a kept call is counted before it or after it, never missed."""
        ref cell = self.cell[]
        cell.leaf.lock()
        var kept = cell.told.copy()
        cell.told = List[Tell]()
        cell.leaf.unlock()
        for tell in kept:
            if tell.apply(cell.engine):
                self._count_change()

    def _count_change(self):
        """Counts one change of what a pass reads of the engine."""
        ref cell = self.cell[]
        cell.leaf.lock()
        cell.changes += 1
        cell.leaf.unlock()

    def _tell(self, var tell: Tell):
        """Tells the engine `tell` now when it is free, counting the change when it answers one; keeps it for the engine's next taker when a pass holds the engine, which counts it when it is told (`tell`)."""
        ref cell = self.cell[]
        var free = self.free_engine()
        if free:
            if tell.apply(cell.engine):
                self._count_change()
            free.value().release()
            return
        cell.leaf.lock()
        cell.told.append(tell^)
        cell.leaf.unlock()
        # The holder may have let go between the try and the push: an engine
        # free now is told of the kept calls here rather than at its next taker.
        var late = self.free_engine()
        if late:
            late.value().release()

    def engine_changes(self) -> UInt64:
        """How many times the registry changed the engine, through the `Placer` calls that can change what a pass over the queued jobs reads of it: a hello, a host forgotten and a heartbeat that gives an allocation up count; a heartbeat that gives none up does not, whatever load reading it brings. A call kept while a pass held the engine counts when it is told, by what it changes. The passes' own changes are not counted (`engine_changes`)."""
        ref cell = self.cell[]
        cell.leaf.lock()
        var out = cell.changes
        cell.leaf.unlock()
        return out

    def host_seen(self, host: HostId, shape: Shape):
        """`host`, booked as `shape`, is one a pass may offer jobs although its hello may have been taken by another server: the engine is told of it as at a hello when it does not know the host booked as `shape`, and the change is counted then only (`host_seen`)."""
        var now = self.now()
        var `guard` = self.engine()
        var known = `guard`.cell[].engine.knows(host, shape)
        if not known:
            engine_host_up(`guard`.cell[].engine, host, shape, now)
        `guard`.release()
        if not known:
            self._count_change()

    def passes_skipped(self) -> UInt64:
        """How many passes found nothing changed (`passes_skipped`)."""
        ref cell = self.cell[]
        cell.leaf.lock()
        var out = cell.skipped
        cell.leaf.unlock()
        return out

    def count_skipped(self):
        """Counts one pass skipped because nothing it depends on changed (the counter `passes_skipped` reads)."""
        ref cell = self.cell[]
        cell.leaf.lock()
        cell.skipped += 1
        cell.leaf.unlock()

    def pass_lock(self) -> PassGuard:
        """The lock of one pass over the queued jobs, taken before the engine's, never under it (`pass`). Held until the guard is dropped."""
        self.cell[].pass_lock.lock()
        return PassGuard(self.cell.copy())

    def now(self) -> FarmTime:
        """The placer's clock as a `FarmTime` (`now`)."""
        return FarmTime.from_millis(self.clock.now_ns() // 1_000_000)

    def timestamp(self) -> Timestamp:
        """The placer's clock as a `Timestamp`: the same milliseconds as `now`."""
        return Timestamp.from_millis(self.clock.now_ns() // 1_000_000)

    def note_outcomes(self, var outcomes: List[Tuple[JobId, Outcome]]):
        """Notes the outcomes of jobs for the queue status (`note_outcomes`): what pass 2 reached for jobs (a refused acquire, a launch), for the next pass to record on each job's queue status before its own outcome."""
        ref cell = self.cell[]
        cell.leaf.lock()
        for entry in outcomes:
            var noted = cell.outcomes.get(entry[0])
            var list = List[Outcome]()
            if noted:
                list = noted.take()
            list.append(entry[1].copy())
            cell.outcomes.insert(entry[0].copy(), list^)
        cell.leaf.unlock()

    def restore_outcomes(self, var earlier: OrderedMap[JobId, List[Outcome]]):
        """Puts back `earlier`, what pass 2 told of jobs whose write did not land, before what it told of each since, so the next pass takes them in the order they came (`restore_outcomes`)."""
        ref cell = self.cell[]
        cell.leaf.lock()
        for i in range(len(earlier)):
            var job = earlier.key_at(i)
            var outcomes = earlier.value_at(i)
            var since = cell.outcomes.get(job)
            if since:
                for later in since.value():
                    outcomes.append(later.copy())
            cell.outcomes.insert(job^, outcomes^)
        cell.leaf.unlock()

    def take_outcomes(self) -> OrderedMap[JobId, List[Outcome]]:
        """Takes what pass 2 told since the last pass (`note_outcomes`)."""
        ref cell = self.cell[]
        cell.leaf.lock()
        var out = cell.outcomes.copy()
        cell.outcomes = OrderedMap[JobId, List[Outcome]]()
        cell.leaf.unlock()
        return out^

    def load_of(self, host: String) -> Optional[LoadView]:
        """The scheduler's load view of the host named `host` (`load_of`): what the engine charges it by its load; none for a host that is no worker of the engine."""
        var `guard` = self.engine()
        var out = engine_load_of(`guard`.cell[].engine, host)
        `guard`.release()
        return out^

    def hosts_kept(self) -> Int:
        """How many hosts the engine keeps (`hosts_kept`)."""
        var `guard` = self.engine()
        var out = engine_hosts_kept(`guard`.cell[].engine)
        `guard`.release()
        return out

    # Each call is made under the registry's lock and never waits for the
    # engine's: the engine is told at once when it is free, else first thing
    # when it is next taken (`_tell`).

    def host_up(self, host: HostId, shape: Shape):
        """The registry listed `host` with `shape`."""
        var tell = Tell(0, host.copy(), self.now())
        tell.shape = Optional[Shape](shape.copy())
        self._tell(tell^)

    def host_reshaped(self, host: HostId, shape: Shape):
        """The registry listed `host` with another `shape`."""
        var tell = Tell(1, host.copy(), self.now())
        tell.shape = Optional[Shape](shape.copy())
        self._tell(tell^)

    def heard(self, host: HostId, load: Optional[NodeLoad]):
        """A heartbeat of `host` was accepted with `load`."""
        var tell = Tell(2, host.copy(), self.now())
        tell.load = load.copy()
        self._tell(tell^)

    def jobs_memory(self, host: HostId, memory: OrderedMap[String, UInt64]):
        """What each running job of `host` holds, by job id."""
        var tell = Tell(3, host.copy(), self.now())
        tell.memory = memory.copy()
        self._tell(tell^)

    def host_gone(self, host: HostId):
        """The registry no longer lists `host`. Told to the engine only: a removed host's job allocations are freed by the job pass, from the store's rows, never here."""
        self._tell(Tell(4, host.copy(), self.now()))

    def holds_work_on(self, host: HostId) -> Bool:
        """Whether the engine holds work on `host`: a host the engine holds a job allocation on is not forgotten for silence. While a pass holds the engine the answer is that it holds work there, so the host is kept until a call that finds the engine free asks again."""
        var free = self.free_engine()
        if not free:
            return True
        var held = free.value().cell[].engine.holds_jobs_on(host)
        free.value().release()
        return held


def default_placer() -> SchedPlacer[ManualClock]:
    """A placer with the default settings on a clock that stands still at zero (`SchedPlacer::default`)."""
    return SchedPlacer[ManualClock](Settings(), ManualClock())
