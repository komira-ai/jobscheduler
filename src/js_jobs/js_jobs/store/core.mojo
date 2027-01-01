# =============================================================================
# core.mojo: `_Core`, what every operation of the job store works on, and the
# state its guarded views share.
#
# The port of the struct and the shared machinery of crates/js-jobs/src/store.rs
# (`JobStore`'s fields, `new`'s struct building, `with_retention`,
# `with_allocation_retention`, `retention`, `allocation_retention`,
# `stored_schema`, the constants), of store/guard.rs (the `Guard` and the
# guarded views), of store/ends.rs (`tell_ends`, `told_end`), and of the
# state types the shared cells hold: `Heads` (store/written.rs), `Unclean`
# (store/unclean.rs), `Sweeps` (store/ending.rs) and `Pass` with its `Stage`
# (store/indexing.rs). The state types live here, not with the code that
# reads them, so that this module imports no other module of the store and
# every topic module can import it without a cycle.
#
# `JobStore` (store/job_store.mojo) is a thin struct holding one `_Core`; every
# method of it forwards to a free function of a topic module that takes the
# `_Core`. The calls of the state store (and the conversion of a `StoreError`
# into a `JobStoreError`) are in `_io.mojo`.
#
# Differences from the Rust code:
#   - Rust's `Arc<AtomicU64>`, `Arc<Mutex<..>>` and `Arc<OnceLock<..>>` are
#     fields of one `_Shared` behind an `ArcPointer`, each in a `Locked` cell
#     with a komira `SpinMutex`. A `SpinMutex` is not reentrant and is not
#     poisoned; every method here unlocks on every path, and none holds a lock
#     across a call of the store. A caller that must hold a lock across a store
#     call (`tables_head`, `unclean_nodes`) uses `lock_heads` / `unlock_heads`
#     (or the `unclean` pair) and reads and writes the cell's `value`
#     in between, and unlocks on every path itself.
#   - `INSTANCES`, the process-wide counter of job stores, has no counterpart
#     (Mojo has no module-level mutable state to keep it in): a job store's
#     instance number is 64 random bits drawn when it is made (0 when the
#     system's random source fails), so two job stores made by one process
#     differ, as `Written` needs.
#   - `EndTold`, a callback, is `EndRecorder`: a handle on a list of the jobs
#     told, which `tell_ends` registers once (a second call, with another
#     recorder, is ignored) and which a caller drains with `take_told`.
#   - `peek::DECODES`, a thread-local counter of decoded job rows, is the
#     `decodes` field of the shared state, bumped by `count_decode` (and by
#     `_io.decode_job_counted`, which every decode of a job row in the store
#     goes through).
#   - `tracing` is `LogSink` (`js_jobs/_log.mojo`): the store says a line with
#     `say` / `say_fields`; `set_log` sets the sink for the job store and all
#     its views.
#   - `NonZeroUsize` of `MAX_PAGE` is an `Int`.
#   - `JobStore { retention, ..self }` is `with_retention(var self, ..)`, which
#     changes the field and returns the whole value.
# =============================================================================

from std.memory import ArcPointer

from crypto import system_entropy
from sync import SpinMutex

from js_state import Cond, ResumeToken, Revision, Store, Txn, Version
from js_types import HostId

from .._eq import _opt_eq
from .._log import LogField, LogLevel, LogSink
from .._ordered import OrderedSet
from .._time import sat_add
from ..ids import IdSource
from ..keys import node as node_key
from ..record_rows import JobRecord
from ..result import Retention

# The schema version of the rows this build writes.
comptime SCHEMA_VERSION: UInt32 = 1

# How many ids `insert_queued` mints for a job without one before it gives up.
comptime MINT_TRIES: Int = 8

# The most jobs one `list_jobs` page holds, whatever limit is asked for.
comptime MAX_PAGE: Int = 1000

# The most rows of the feed one `table_changes` call reads: past that many
# changes since the revision asked after, the call answers that it cannot tell.
comptime MOST_TABLE_CHANGES: Int = 4096


struct Locked[T: Movable & Deinitable](Movable):
    """A value and the `SpinMutex` that guards it. The mutex is not reentrant
    and not poisoned: lock, read or change `value`, and unlock on every path,
    never across a call of the store."""

    # The lock.
    var mutex: SpinMutex
    # What it guards.
    var value: Self.T

    def __init__(out self, var value: Self.T):
        """A cell holding `value`, unlocked."""
        self.mutex = SpinMutex()
        self.value = value^


@fieldwise_init
struct Stage(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What a page of the pass over the tables reads (store/indexing.rs
    `Stage`): `Stage.Jobs`, `Stage.Allocations` or `Stage.Entries`."""

    var _v: UInt8

    # The job table.
    comptime Jobs = Stage(_v=0)
    # The allocation table.
    comptime Allocations = Stage(_v=1)
    # The index spaces.
    comptime Entries = Stage(_v=2)

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def name(self) -> String:
        """`Jobs`, `Allocations` or `Entries`, Rust's Debug text."""
        if self._v == 0:
            return "Jobs"
        if self._v == 1:
            return "Allocations"
        return "Entries"

    def write_to(self, mut writer: Some[Writer]):
        """Writes `name()`."""
        writer.write(self.name())


struct Pass(Copyable, Movable, Equatable):
    """Where the pass over the tables stands (store/indexing.rs `Pass`): done
    (`Pass.done()`, nothing to do) or running (`Pass.running(stage, resume)`:
    the next page is of `stage`, from its start or past `resume`)."""

    # Whether the pass is under way; false is Rust's `Done`.
    var is_running: Bool
    # The table or index spaces the next page reads (`Stage.Jobs` when done).
    var stage: Stage
    # Past which key the next page starts (empty when done).
    var resume: Optional[ResumeToken]

    def __init__(
        out self, is_running: Bool, stage: Stage, var resume: Optional[ResumeToken]
    ):
        self.is_running = is_running
        self.stage = stage
        self.resume = resume^

    @staticmethod
    def done() -> Self:
        """Nothing to do: the layout row names this build's layout, or this
        server's pass ended."""
        return Self(False, Stage.Jobs, Optional[ResumeToken]())

    @staticmethod
    def running(stage: Stage, var resume: Optional[ResumeToken]) -> Self:
        """Under way: the next page is of `stage`, past `resume` when given."""
        return Self(True, stage, resume^)

    def is_done(self) -> Bool:
        """Whether there is nothing left to do."""
        return not self.is_running

    def __eq__(self, other: Self) -> Bool:
        if self.is_running != other.is_running:
            return False
        if not self.is_running:
            return True
        return self.stage == other.stage and _opt_eq(self.resume, other.resume)


struct Heads(Copyable, Movable):
    """The store's head as the last reading read it, and the head at the last
    commit that changed a job table as far as the readings since have told
    (store/written.rs `Heads`)."""

    # The store's head at the last reading.
    var seen: Optional[Revision]
    # The head a reading gives: the store's head when the last change of a job
    # table was seen.
    var tables: Optional[Revision]

    def __init__(out self):
        """Nothing read yet."""
        self.seen = None
        self.tables = None


struct Unclean(Copyable, Movable):
    """The unclean hosts as of a head of the store (store/unclean.rs
    `Unclean`)."""

    # The store's head when the set was last brought up to date; empty before
    # the first call and for a store that tells no head.
    var seen: Optional[Revision]
    # Whether the set was read whole once: from then on this job store's own
    # writes of node rows keep it up to date.
    var ready: Bool
    # The hosts whose row said their last listing was not clean.
    var hosts: OrderedSet[HostId]

    def __init__(out self):
        """Nothing read yet."""
        self.seen = None
        self.ready = False
        self.hosts = OrderedSet[HostId]()


struct Sweeps(Copyable, Movable):
    """Where each of the tick's sweeps goes on from in its index space
    (store/ending.rs `Sweeps`)."""

    # The retention sweep's place in `idx/job/due/`.
    var due: Optional[ResumeToken]
    # The collection's place in `idx/alloc/freed/`.
    var freed: Optional[ResumeToken]
    # The place of the pass over the tables (Rust's field `pass`).
    var pass_: Pass

    def __init__(out self):
        """Every sweep at its start, the pass done."""
        self.due = None
        self.freed = None
        self.pass_ = Pass.done()


struct _EndCell(Movable):
    """The lock and the list of an `EndRecorder`."""

    var mutex: SpinMutex
    var told: List[JobRecord]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.told = List[JobRecord]()


struct EndRecorder(Copyable, Movable):
    """Whom each end a commit makes is told (Rust's `EndTold` callback): a
    handle on a list of the jobs told, as the commits wrote them, oldest
    first. A copy is a handle on the same list. Register one with
    `tell_ends`."""

    var _cell: ArcPointer[_EndCell]

    def __init__(out self):
        """An empty recorder."""
        self._cell = ArcPointer[_EndCell](_EndCell())

    def push(self, job: JobRecord):
        """Records that `job` was told."""
        ref cell = self._cell[]
        cell.mutex.lock()
        cell.told.append(job.copy())
        cell.mutex.unlock()

    def told(self) -> List[JobRecord]:
        """The jobs told so far, oldest first."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.told.copy()
        cell.mutex.unlock()
        return out^

    def take_told(self) -> List[JobRecord]:
        """The jobs told so far, oldest first, and forgets them."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var out = cell.told.copy()
        cell.told = List[JobRecord]()
        cell.mutex.unlock()
        return out^

    def count(self) -> Int:
        """How many jobs were told and not yet taken."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var n = len(cell.told)
        cell.mutex.unlock()
        return n


struct _Shared(Movable):
    """The interior-mutable state a job store shares with its guarded views
    (Rust: the `Arc<AtomicU64>`, `Arc<Mutex<..>>` and `Arc<OnceLock<..>>`
    fields, and the thread-local decode counter)."""

    # How many writes of the job tables the job store has sent.
    var writes: Locked[UInt64]
    # The store's head readings.
    var heads: Locked[Heads]
    # The unclean hosts.
    var unclean: Locked[Unclean]
    # Where the tick's sweeps go on from.
    var sweeps: Locked[Sweeps]
    # Where the search for orphan attempt rows goes on from.
    var orphans: Locked[Optional[ResumeToken]]
    # Whom the ends are told to; set once.
    var ends: Locked[Optional[EndRecorder]]
    # How many job rows were decoded through `count_decode`.
    var decodes: Locked[Int]
    # Where the store says what it passes over.
    var log: Locked[LogSink]

    def __init__(out self):
        self.writes = Locked[UInt64](0)
        self.heads = Locked[Heads](Heads())
        self.unclean = Locked[Unclean](Unclean())
        self.sweeps = Locked[Sweeps](Sweeps())
        self.orphans = Locked[Optional[ResumeToken]](Optional[ResumeToken]())
        self.ends = Locked[Optional[EndRecorder]](Optional[EndRecorder]())
        self.decodes = Locked[Int](0)
        self.log = Locked[LogSink](LogSink())


struct Guard(Copyable, Movable):
    """The node row a guarded view's writes are conditional on (store/guard.rs
    `Guard`)."""

    # The host whose row it is.
    var host: HostId
    # The version the row must be at, or empty for a row that must be absent.
    var at: Optional[Version]

    def __init__(out self, var host: HostId, var at: Optional[Version]):
        """The guard on `host`'s node row at `at` (absent when empty)."""
        self.host = host^
        self.at = at^


def _new_instance() -> UInt64:
    """64 random bits (0 if the system's random source fails): the number of a
    job store among those a process made."""
    var bits = List[UInt8](length=8, fill=0)
    try:
        system_entropy(Span(bits))
    except:
        return 0
    var n: UInt64 = 0
    for i in range(8):
        n = (n << 8) | UInt64(bits[i])
    return n


struct _Core[S: Store, I: IdSource](Copyable, Movable):
    """What every operation of the job store works on: the store, the id
    source, the retention windows and the shared state. A copy is a view: it
    shares the store (by `ArcPointer`) and the `_Shared` cells, so a guarded
    view (`guarded`) and its parent count the same writes and share the same
    heads, sweeps and recorder."""

    # The state store.
    var store: ArcPointer[Self.S]
    # Where ids are minted.
    var ids: Self.I
    # The schema version the store holds, which a later build may have raised.
    var schema: UInt32
    # The number of this job store among those this process made (`Written`).
    var instance: UInt64
    # The state shared with the guarded views.
    var shared: ArcPointer[_Shared]
    # The node row every write is conditional on; empty when not a guarded
    # view.
    var `guard`: Optional[Guard]
    # How long an ended job is kept: applied when a job ends.
    var retention: Retention
    # How long a freed allocation's row is kept after its free.
    var allocation_retention: Retention

    def __init__(
        out self,
        var store: ArcPointer[Self.S],
        var ids: Self.I,
        schema: UInt32,
    ):
        """A core over `store` that mints from `ids`, over a store whose
        schema row holds `schema`: no guard, the default retentions, empty
        shared state, and a fresh instance number. This is the struct Rust's
        `JobStore::new` builds once the schema step is done; the caller then
        opens the indexes."""
        self.store = store^
        self.ids = ids^
        self.schema = schema
        self.instance = _new_instance()
        self.shared = ArcPointer[_Shared](_Shared())
        self.guard = None
        self.retention = Retention.DEFAULT
        self.allocation_retention = Retention.ALLOCATION_DEFAULT

    def with_retention(var self, retention: Retention) -> Self:
        """The same core keeping each job that ends from now on for
        `retention` after its end."""
        self.retention = retention
        return self^

    def with_allocation_retention(var self, retention: Retention) -> Self:
        """The same core keeping each freed allocation's row for `retention`
        after its free."""
        self.allocation_retention = retention
        return self^

    def with_log(var self, sink: LogSink) -> Self:
        """The same core, whose store (and every view of it) says what it
        passes over to `sink`."""
        self.set_log(sink)
        return self^

    # -- guarded views (store/guard.rs) ---------------------------------------

    def guarded(self, host: HostId, at: Version) -> Self:
        """A view over the same store, ids, schema, retention, instance and
        shared state, whose every write also checks that the node row of
        `host` is at `at` (Rust `JobStore::guarded`)."""
        return self._guarded_at(host, Optional[Version](at))

    def guarded_absent(self, host: HostId) -> Self:
        """A view whose every write checks instead that `host` has no node
        row (Rust `JobStore::guarded_absent`)."""
        return self._guarded_at(host, Optional[Version]())

    def _guarded_at(self, host: HostId, at: Optional[Version]) -> Self:
        var view = self.copy()
        view.guard = Optional[Guard](Guard(host.copy(), at.copy()))
        return view^

    def guard_txn(self, var txn: Txn) -> Txn:
        """`txn` with the check of the guard's node row appended as its last
        operation, or `txn` itself for a core that is not guarded."""
        if not self.guard:
            return txn^
        ref `guard` = self.guard.value()
        var cond = Cond.absent()
        if `guard`.at:
            cond = Cond.version(`guard`.at.value())
        return txn^.check(node_key(`guard`.host), cond)

    # -- the shared counters ---------------------------------------------------

    def writes_add(self, n: UInt64) -> UInt64:
        """Counts `n` more writes of the job tables (saturating) and returns
        how many there were before (Rust `fetch_add`)."""
        ref cell = self.shared[]
        cell.writes.mutex.lock()
        var before = cell.writes.value
        cell.writes.value = sat_add(before, n)
        cell.writes.mutex.unlock()
        return before

    def writes_load(self) -> UInt64:
        """How many writes of the job tables the job store has sent."""
        ref cell = self.shared[]
        cell.writes.mutex.lock()
        var n = cell.writes.value
        cell.writes.mutex.unlock()
        return n

    def count_decode(self):
        """Counts one decode of a job row (Rust's `peek::DECODES`)."""
        ref cell = self.shared[]
        cell.decodes.mutex.lock()
        cell.decodes.value += 1
        cell.decodes.mutex.unlock()

    def decodes(self) -> Int:
        """How many job rows were decoded through `count_decode`."""
        ref cell = self.shared[]
        cell.decodes.mutex.lock()
        var n = cell.decodes.value
        cell.decodes.mutex.unlock()
        return n

    # -- heads, unclean, sweeps, orphans ---------------------------------------

    def lock_heads(self):
        """Locks the heads cell; read and write `shared[].heads.value` while
        locked, and `unlock_heads` on every path."""
        ref cell = self.shared[]
        cell.heads.mutex.lock()

    def unlock_heads(self):
        """Unlocks the heads cell."""
        ref cell = self.shared[]
        cell.heads.mutex.unlock()

    def lock_unclean(self):
        """Locks the unclean cell; read and write `shared[].unclean.value`
        while locked, and `unlock_unclean` on every path."""
        ref cell = self.shared[]
        cell.unclean.mutex.lock()

    def unlock_unclean(self):
        """Unlocks the unclean cell."""
        ref cell = self.shared[]
        cell.unclean.mutex.unlock()

    def sweeps_get(self) -> Sweeps:
        """A copy of where the tick's sweeps stand."""
        ref cell = self.shared[]
        cell.sweeps.mutex.lock()
        var out = cell.sweeps.value.copy()
        cell.sweeps.mutex.unlock()
        return out^

    def sweeps_set_pass(self, var pass_: Pass):
        """Sets where the pass over the tables stands, under the lock, leaving
        the other sweeps' places as they are."""
        ref cell = self.shared[]
        cell.sweeps.mutex.lock()
        cell.sweeps.value.pass_ = pass_^
        cell.sweeps.mutex.unlock()

    def orphans_get(self) -> Optional[ResumeToken]:
        """Where the search for orphan attempt rows goes on from."""
        ref cell = self.shared[]
        cell.orphans.mutex.lock()
        var out = cell.orphans.value.copy()
        cell.orphans.mutex.unlock()
        return out^

    def orphans_set(self, var resume: Optional[ResumeToken]):
        """Sets where the search for orphan attempt rows goes on from."""
        ref cell = self.shared[]
        cell.orphans.mutex.lock()
        cell.orphans.value = resume^
        cell.orphans.mutex.unlock()

    # -- ends (store/ends.rs) --------------------------------------------------

    def tell_ends(self, told: EndRecorder):
        """From now on `told` is given each job a commit of this job store, or
        of a view of it, ends (Rust `JobStore::tell_ends`). Set once and
        shared with every view, those made before as well as after: a second
        call is ignored."""
        ref cell = self.shared[]
        cell.ends.mutex.lock()
        if not cell.ends.value:
            cell.ends.value = Optional[EndRecorder](told.copy())
        cell.ends.mutex.unlock()

    def told_end(self, fresh: Bool, job: JobRecord):
        """Tells `job` to the recorder `tell_ends` named, when `fresh` says the
        commit just made ended it; nothing otherwise, or when none was
        named."""
        if not fresh:
            return
        ref cell = self.shared[]
        cell.ends.mutex.lock()
        var told = cell.ends.value.copy()
        cell.ends.mutex.unlock()
        if told:
            told.value().push(job)

    # -- the log ---------------------------------------------------------------

    def set_log(self, sink: LogSink):
        """Sets where the job store and every view of it say what they pass
        over."""
        ref cell = self.shared[]
        cell.log.mutex.lock()
        cell.log.value = sink.copy()
        cell.log.mutex.unlock()

    def log(self) -> LogSink:
        """The sink the job store says its lines to (a handle on the one
        sink)."""
        ref cell = self.shared[]
        cell.log.mutex.lock()
        var sink = cell.log.value.copy()
        cell.log.mutex.unlock()
        return sink^

    def say(self, level: LogLevel, line: String):
        """Says `line` (a message and its fields already rendered) at
        `level`."""
        self.log().say(level, line)

    def say_fields(
        self, level: LogLevel, message: String, fields: List[LogField]
    ):
        """Says `message` with `fields` after it, as tracing writes an
        event."""
        self.log().say_fields(level, message, fields)
