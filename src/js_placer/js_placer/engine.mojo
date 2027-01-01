# =============================================================================
# engine.mojo: the one scheduler a placer keeps for the life of the server,
# and the picture of the registry's hosts it keeps beside it: `Engine`, its
# `Settings`, `Placed`, `Node` and `JobHold`.
#
# The port of the struct, `Settings`, `Placed`, `Node`, `TERM`, `build`, the
# `with_*` builders, `knows`, `capacities` and the accessors of
# crates/js-sched-placer/src/engine.rs, and of the queries over the engine's
# own fields that the other `impl Engine` blocks make (`holds_jobs_on`,
# `job_leases_on` and `port_held_on` of jobs.rs, `window_opened` and
# `reading_window` of engine.rs).
#
# The engine learns the registry's hosts from the registry's events, not from a
# snapshot: a host that says hello is a worker up (`host_up`), an accepted
# heartbeat is a heartbeat with the reading the registry vetted (`heard`), and
# a host the registry forgets is forgotten (`host_gone`), worker and all, unless
# the engine holds a job's allocation there. The engine holds the job
# allocations of the job table (`jobs`), and queues a queued job that needs the
# whole host as a whole-machine request of the same scheduler (`whole_jobs`).
# The leases a reading covers are the engine's own: the job allocations it held
# on the host at the previous reading the scheduler accepted and holds still,
# which ran through the whole window between the two.
#
# Differences from Rust:
#
#   - Every other `impl Engine` block is a module of free functions that take
#     the engine first (`mut engine: Engine`): `engine_hosts` (host_up, heard,
#     host_gone, place_one, ...), `engine_whole` (`feed` and the whole-host
#     rounds), `engine_whole_jobs`, `engine_jobs`, `engine_walk`, `job_walk`,
#     `engine_memory`, `engine_memory_shadow`, `engine_curve`,
#     `engine_predict` and `engine_open_files`. The methods here are those that
#     read the engine's own fields and nothing another module defines, so that
#     any of those modules may call them.
#   - `feed` is in `engine_whole`, not here or in `engine_hosts`: the rounds of
#     `engine_whole` feed the scheduler and `feed` settles their grants, and Mojo
#     has no import cycle.
#   - The Rust fields gated by `cfg(test)` (`job_rounds`, `walk_notes`,
#     `start_searches`) are always there.
#   - `Engine.sched` and the other fields are public: the tests read them.
#   - `Engine` is moved, never copied. The builders take `var self`.
#   - The scheduler is the `Scheduler` of js_sched, whose methods are the free
#     functions of `js_sched.scheduler.*`; `Settings` and the builders call
#     them as `with_backfill(sched, ...)`.
#   - `Node` is a struct of the two parts of Rust's tuple.
#   - `JobHold.host_ports` is a `List[UInt16]` (sorted, each once).
#   - `at_reading` maps a host to an `AtReading` (when, and a sorted list of the
#     job leases), where Rust has a tuple with a `BTreeSet`.
# =============================================================================

from js_caps import NodeCaps
from js_jobs import Booked
from js_sched import Backfill, LoadConfig
from js_sched.headroom import MemoryPercent
from js_sched.ordered import OrderedMap, set_insert
from js_sched.scheduler.core import (
    Scheduler,
    with_load_config,
    with_memory_percent,
)
from js_sched.scheduler.gate_ops import with_backfill
from js_sched.scheduler.view import capacity as sched_capacity
from js_types import HostId, JobId, Shape
from js_types.sched import FarmTime, LeaseId, OperationId
from js_types.sched import Resources as SchedResources
from js_whole import WholeNodeConfig

from .curve_room_book import CurveBook
from .curve_table import HostTable
from .curves import CurveSettings
from .map import worker
from .memory_charge import RemainingBook
from .memory_shadow_book import MemoryShadow
from .open_files_learned import LearnedOpenFiles
from .record_book import RecordBook
from .refusal_book import Book
from .room import Room
from .sizes import JobSizes
from .sizes_base import ColdCpuOn, ColdMemoryOn, ColdSize
from .sizes_class import Curves
from .walk_notes import Notes

# The term of the scheduler's leases the engine numbers itself: an allocation
# of the job table it takes up is numbered in term 0, a job's placement in
# `JOB_TERM` and a whole-host job's grant in `WHOLE_TERM`.
comptime TERM: UInt64 = 1


struct Settings(Copyable, Movable):
    """How the engine is built: the settings of the server's configuration."""

    var backfill: Backfill
    """Whether a job may backfill a host set aside, up to which wall time, and
    the margin."""
    var load: LoadConfig
    """The load settings, CPU slack included (`--cpu-slack`)."""
    var memory: MemoryPercent
    """The share of each host's memory the engine may book
    (`memory_schedulable_percent`)."""
    var cold: ColdSize
    """What a job that books nothing books while its class has no estimate
    (`server.cold_cpu_millis`, `server.cold_memory_bytes`); by default 22 cores
    and 4 GiB."""
    var curves: Curves
    """Whether the history learns a CPU and a memory profile for each class, and
    whether the curve hosts book by them (`--placement-curves`); off by
    default. Placement is the same with `Curves.Off` and `Curves.Shadow`; with
    `Curves.On` a job of a class that has kept a run is placed on a curve host
    by its CPU over time, not by its flat number."""

    def __init__(out self):
        """The defaults: the default backfill and load settings, the whole of
        each host's memory, the default cold size and no curves."""
        self.backfill = Backfill.default()
        self.load = LoadConfig.default()
        self.memory = MemoryPercent.default()
        self.cold = ColdSize.default()
        self.curves = Curves.Off

    def __init__(
        out self,
        backfill: Backfill,
        load: LoadConfig,
        memory: MemoryPercent,
        cold: ColdSize,
        curves: Curves,
    ):
        """The settings named."""
        self.backfill = backfill
        self.load = load
        self.memory = memory
        self.cold = cold
        self.curves = curves


struct Node(Copyable, Movable):
    """The scheduler form of a host: its capacity and the capabilities its node
    report gives."""

    var capacity: SchedResources
    """The bookable capacity."""
    var caps: NodeCaps
    """The capabilities."""

    def __init__(out self, var capacity: SchedResources, var caps: NodeCaps):
        """A node of `capacity` and `caps`."""
        self.capacity = capacity^
        self.caps = caps^


struct Placed(ImplicitlyCopyable, Copyable, Movable):
    """A job's allocation the engine holds."""

    var lease: LeaseId
    """The engine's lease."""
    var operation: OperationId
    """The engine's operation."""

    def __init__(out self, lease: LeaseId, operation: OperationId):
        """The allocation `lease` of `operation`."""
        self.lease = lease
        self.operation = operation


struct JobHold(Copyable, Movable):
    """A job allocation the engine holds."""

    var host: HostId
    """Its host."""
    var host_ports: List[UInt16]
    """The host ports it holds there, sorted, each once: the job's declared
    ports, booked with the allocation and let go with it."""
    var placed: Placed
    """The engine's lease and operation for it."""

    def __init__(out self, var host: HostId, var host_ports: List[UInt16], placed: Placed):
        """A hold of `placed` on `host`, holding `host_ports`."""
        self.host = host^
        self.host_ports = host_ports^
        self.placed = placed


struct AtReading(Copyable, Movable):
    """The job leases the engine held on a host when the scheduler last accepted
    a load reading of it, and when that was."""

    var at: FarmTime
    """When the reading was accepted."""
    var leases: List[LeaseId]
    """The job leases the engine held there then, sorted, each once."""

    def __init__(out self, at: FarmTime, var leases: List[LeaseId]):
        """The leases held at `at`."""
        self.at = at
        self.leases = leases^


struct Engine(Movable):
    """The scheduler and what ties it to the registry's hosts."""

    var sched: Scheduler
    """The one scheduler the engine keeps."""
    var hosts: OrderedMap[HostId, Shape]
    """Every host the engine was told of, with the shape the registry books it
    as."""
    var now: FarmTime
    """The farm time last fed."""
    var taken: UInt64
    """The number the next allocation the engine takes up gets, in term 0."""
    var jobs: OrderedMap[JobId, JobHold]
    """The job allocations the engine holds, each with its host and what it
    books: the live allocations of the job table, and the placements of the pass
    under way until their commit answers."""
    var whole_jobs: OrderedMap[JobId, OperationId]
    """The operation of each queued whole-host job the engine queues, until the
    job is placed, cancelled or ended."""
    var whole_settings: Optional[WholeNodeConfig]
    """The whole-node settings the scheduler has now, if it has any."""
    var tainted: List[HostId]
    """The tainted hosts the engine cordoned in the scheduler, sorted."""
    var at_reading: OrderedMap[HostId, AtReading]
    """The job leases the engine held on each host when the scheduler last
    accepted a load reading of it, and when that was: the leases the next
    reading can cover, and when its window opened. A host whose reading the
    scheduler dropped has none."""
    var window_from: OrderedMap[HostId, FarmTime]
    """When the window of each host's newest accepted reading opened, for a
    reading that covers leases: a job that started after it ran only part of the
    window, so the reading holds only part of its use."""
    var sizes: JobSizes
    """The history the jobs that book nothing are sized from."""
    var open_files: LearnedOpenFiles
    """The open files each class's runs held, which a job that asks for none is
    charged from."""
    var refused: Book
    """Why hosts refused the queued jobs the walks offered them, until a pass
    announces it."""
    var whole_seq: UInt64
    """The sequence the next grant of a whole-host job gets, in `WHOLE_TERM`."""
    var room: Room
    """What each open host has room for in the walk under way, which a placement
    is held to; empty (every host has room) until a pass sets it."""
    var curves: Curves
    """The `--placement-curves` mode the engine was built with."""
    var curve: CurveSettings
    """Where and how `Curves.On` books by curve."""
    var cpu_slack_permille: UInt32
    """The CPU slack of the load settings, in thousandths: a host the
    scheduler's own CPU test judges is booked up to its cores times one plus
    this; a curve host's limit is its cores whatever it is."""
    var book: CurveBook
    """What the curve mode keeps beside the scheduler: the live jobs it charges
    and the tables of the curve hosts."""
    var memory: MemoryShadow
    """What the memory shadow keeps under `shadow` and `on`: each host's last
    reading, the queued jobs the memory sum fitted sooner and its counts."""
    var remaining: RemainingBook
    """What the memory sum keeps for the walk under way under `shadow` and
    `on`: each host's memory sum, the hosts whose memory the walk judges by it
    and the judged hosts it refuses for want of swap."""
    var records: RecordBook
    """What each host's predictions of its sums later met, under `shadow` and
    `on`."""
    var job_rounds: UInt64
    """How many placement rounds the walks over the queued jobs ran, for the
    tests that count them."""
    var walk_notes: Notes
    """What the last walk held and backfilled, for a test that reads it."""
    var start_searches: UInt64
    """How many hosts the walks searched for a waiting job's earliest start, for
    the tests that count them."""

    def __init__(out self, var settings: Settings, now: FarmTime):
        """An engine built with `settings` at `now`, over no host: the
        registry's hosts come with `host_up`."""
        var sched = Scheduler(TERM)
        with_backfill(sched, settings.backfill)
        with_load_config(sched, settings.load)
        with_memory_percent(sched, settings.memory)
        self.sched = sched^
        self.hosts = OrderedMap[HostId, Shape]()
        self.now = now
        self.taken = 0
        self.jobs = OrderedMap[JobId, JobHold]()
        self.whole_jobs = OrderedMap[JobId, OperationId]()
        self.whole_settings = Optional[WholeNodeConfig]()
        self.tainted = List[HostId]()
        self.at_reading = OrderedMap[HostId, AtReading]()
        self.window_from = OrderedMap[HostId, FarmTime]()
        self.sizes = JobSizes.with_cold(settings.cold).with_curves(settings.curves)
        self.open_files = LearnedOpenFiles()
        self.refused = Book()
        self.whole_seq = 0
        self.room = Room()
        self.curves = settings.curves
        self.curve = CurveSettings()
        self.cpu_slack_permille = settings.load.normalised().s_cpu_permille
        self.book = CurveBook()
        self.memory = MemoryShadow()
        self.remaining = RemainingBook()
        self.records = RecordBook()
        self.job_rounds = 0
        self.walk_notes = Notes()
        self.start_searches = 0

    @staticmethod
    def build(var settings: Settings, now: FarmTime) -> Self:
        """An engine built with `settings` at `now`, over no host: the
        registry's hosts come with `host_up`."""
        return Self(settings^, now)

    def with_curve_settings(var self, var curve: CurveSettings) -> Self:
        """The same engine, booking by curve under `Curves.On` as `curve` says:
        on the hosts it names, falling back to a kind's curve as its kind mode
        says."""
        self.sizes = self.sizes^.with_kind_curves(curve.kinds)
        self.curve = curve^
        return self^

    def with_cold_memory_on(var self, var on: ColdMemoryOn) -> Self:
        """The same engine, a job of an operating system `on` names booking
        that cold memory while its class has no estimate, in place of
        `Settings.cold`'s."""
        self.sizes = self.sizes^.with_cold_memory_on(on^)
        return self^

    def with_cold_cpu_on(var self, var on: ColdCpuOn) -> Self:
        """The same engine, a job of an operating system `on` names booking
        that cold CPU while its class has no CPU sample, in place of
        `Settings.cold`'s."""
        self.sizes = self.sizes^.with_cold_cpu_on(on^)
        return self^

    def set_room(mut self, var room: Room):
        """Holds the walks that follow to `room`, the ledger a pass builds
        (`Room.of`)."""
        self.room = room^

    def capacities(self) -> List[SchedResources]:
        """The bookable capacity of every host the engine knows as a worker."""
        var out = List[SchedResources]()
        for i in range(len(self.hosts)):
            var found = sched_capacity(self.sched, worker(self.hosts.key_at(i)))
            if found:
                out.append(found.take())
        return out^

    def knows(self, host: HostId, shape: Shape) -> Bool:
        """Whether the engine knows `host` booked as `shape`."""
        var known = self.hosts.get(host)
        if not known:
            return False
        return known.value() == shape

    def holds_jobs_on(self, host: HostId) -> Bool:
        """Whether the engine holds a job allocation on `host`."""
        for i in range(len(self.jobs)):
            if self.jobs.value_ref(i).host == host:
                return True
        return False

    def job_leases_on(self, host: HostId) -> List[LeaseId]:
        """The engine's leases of the job allocations it holds on `host`,
        sorted, each once."""
        var out = List[LeaseId]()
        for i in range(len(self.jobs)):
            ref hold = self.jobs.value_ref(i)
            if hold.host == host:
                _ = set_insert(out, hold.placed.lease)
        return out^

    def port_held_on(self, host: HostId, ports: List[UInt16]) -> Bool:
        """Whether the engine holds a job allocation on `host` that holds one of
        the host ports `ports`."""
        for i in range(len(self.jobs)):
            ref hold = self.jobs.value_ref(i)
            if hold.host != host:
                continue
            for p in hold.host_ports:
                if _has_port(ports, p):
                    return True
        return False

    def books_by_curve(self, host: HostId) -> Bool:
        """Whether `host` books by curve now: the mode is on and the settings
        name it."""
        return self.curves == Curves.On and self.curve.hosts.books(host)

    def judges_by_curve(self, host: HostId) -> Bool:
        """Whether `host` has a table in a walk: the mode is on or shadow and the
        settings name it. Under shadow the table is only judged by, never placed
        by."""
        return self.curves != Curves.Off and self.curve.hosts.books(host)

    def room_fits(self, host: HostId, booked: Booked) -> Bool:
        """Whether `host` has room for `booked` but for its CPU, which the curve
        judges, when it is a curve host of the walk under `Curves.On`; as the
        ledger says otherwise."""
        if self.curves == Curves.On and self.book.tables.contains(host):
            return self.room.fits_without_cpu(host, booked)
        return self.room.fits(host, booked)

    def has_cpu_table(self, host: HostId) -> Bool:
        """Whether `host` has a CPU sum in this walk (`cpu_table` answers one),
        without copying it."""
        return self.book.held.contains(host) or self.book.tables.contains(host)

    def cpu_table(self, host: HostId) -> Optional[HostTable]:
        """The CPU sum `host` is judged by in this walk: its table with the job
        it is held for in it (`hold_for`), else its table."""
        var held = self.book.held.get(host)
        if held:
            return held.copy()
        return self.book.tables.get(host)

    def window_opened(self, host: HostId) -> Optional[UInt64]:
        """When the window of the newest accepted reading of `host` opened, in
        milliseconds of farm time, when that reading covers leases: the reading
        holds the use of a job that started by then."""
        var from_ = self.window_from.get(host)
        if not from_:
            return Optional[UInt64]()
        return Optional[UInt64](from_.value().as_millis())

    def reading_window(self, host: HostId) -> Optional[Tuple[UInt64, UInt64]]:
        """When the window of the newest accepted reading of `host` opened and
        closed, in milliseconds of farm time, when it has one (`window_opened`):
        it closed when the reading was accepted."""
        var opened = self.window_opened(host)
        var held = self.at_reading.get(host)
        if not opened or not held:
            return Optional[Tuple[UInt64, UInt64]]()
        return Optional[Tuple[UInt64, UInt64]](
            Tuple[UInt64, UInt64](opened.value(), held.value().at.as_millis())
        )


def _has_port(ports: List[UInt16], port: UInt16) -> Bool:
    # Whether `port` is one of `ports` (any order).
    for p in ports:
        if p == port:
            return True
    return False
