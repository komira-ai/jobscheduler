# =============================================================================
# core.mojo: the scheduler state machine: `Scheduler` and the records it keeps
# for operations and leases, with its builders.
#
# The port of crates/js-sched/src/scheduler.rs (the types `Operation`,
# `KeyApplied`, `UnservableWait`, `Held`, `StartSent`, the constants
# `PLACEMENT_ROUND`, `UNSERVABLE_WAIT` and `FINISHED_RETENTION`, `Scheduler`
# and `Scheduler::new`), of scheduler/builders.rs and of the builders of
# scheduler/loss.rs, memory.rs and reservation_log.rs that only set a field
# (`with_loss_requeues`, `with_memory_floors`, `set_memory_ladder`,
# `with_memory_climb`, `set_memory_climb`).
#
# Every other `impl Scheduler` block of the Rust crate is a module of this
# package of free functions that take the `Scheduler` first: `queueing`
# (`retire`, `submit`, `release`, `requeue`, `charging`), `place` (`place`),
# `note`, `commit`, `fault`, `give_up`, `phase`, `machine` (`apply`), `memory`,
# `recover`, `handoff`, `cancel`, `hold`, `ids`, `outage`, `matches`, `view`,
# `snapshot`, `whole_*`, `gate_ops`, `reservation_ops`, `loss` and `host_end`.
#
# Differences from the Rust code:
# - Rust's builders take the scheduler by value and return it
#   (`Scheduler::new(1).with_backfill(b)`); here each builder is a free
#   function that changes the scheduler in place: `with_whole_node(mut s, config)`.
#   `Scheduler(term)` is `Scheduler::new(term)`.
# - Every field is public: Mojo has no crate privacy, and the modules above
#   read and change them. A BTreeMap is an `OrderedMap`, a BTreeSet a sorted
#   `List`, `finished` a `List[FinishedAt]` whose oldest entry is first.
# - A `Duration` is `UInt64` nanoseconds. `queue` holds `QueueKey`s, which order
#   by `(Reverse(qos), id)` as the Rust tuple does.
# - The curves a scheduler admits by are the `CurveBook` in `curves`
#   (`js_sched.curve_book`); `with_curves` replaces it. Rust shares a
#   `dyn CurveSource` that its caller changes after installing it; here the
#   caller changes `s.curves`.
# - `memory` is a `MemoryState` held by value (Rust boxes it).
# =============================================================================

from js_sched.admission.config import LoadConfig
from js_sched.admission.state import Admission
from js_sched.cordon import Cordons
from js_sched.curve_book import CurveBook
from js_sched.headroom import MemoryPercent
from js_sched.input import Request
from js_sched.ordered import OrderedMap
from js_sched.requeue import Requeue
from js_sched.scheduler.gate import Gate
from js_sched.scheduler.memory_ladder import MemoryLadder
from js_sched.scheduler.memory_state import MemoryState
from js_sched.scheduler.reservation_log import Placement
from js_sched.scheduler.servable.matches import Matches
from js_sched.scheduler.worker import Worker
from js_sched.state import OpState
from js_sched.unservable import Unservable
from js_sched.whole.drain import Drain
from js_types.sched import (
    FarmRun,
    FarmTime,
    LeaseId,
    OperationId,
    Qos,
    Resources,
    WaiterId,
    WorkKey,
    WorkerId,
)
from js_types.sched.usage import LeaseCost
from js_whole import WholeNodeConfig

# At most this many leases are granted per `Event.Tick` (one log flush per
# round).
comptime PLACEMENT_ROUND: Int = 256

# How long a queued operation may wait while no live worker can run it (none
# satisfies its platform, or none that does is large enough) before it is
# refused, in nanoseconds. The default of `Scheduler(term)`; see
# `with_unservable_wait`.
#
# The wait restarts whenever a live worker can run it again, and does not run
# while only cordoned workers could (that work waits for the cordon). It is not
# zero because a worker that can is often only a moment away: after a server
# restart daemons reconnect over a few seconds, and a Mac that reboots is gone
# for a few minutes.
comptime UNSERVABLE_WAIT_NS: UInt64 = 300_000_000_000

# How long a finished operation is kept after its waiters are answered, in
# nanoseconds, so that a caller whose `Execute` stream broke can still
# `WaitExecution` on it and get its result; after that the operation is gone.
# The default of `Scheduler(term)`; see `with_finished_retention`.
#
# A client reconnects after a broken stream within seconds (its retries back
# off to a few seconds each), so a minute covers several attempts. The result it
# would miss is worth keeping that long: a failed or `do_not_cache` result is
# not in the action cache, so a client that finds the operation gone runs the
# action again. It is not longer because every operation finished in the last
# retention is held in memory: at the pilot's rate of about 4 operations a
# second, a minute is about 240.
comptime FINISHED_RETENTION_NS: UInt64 = 60_000_000_000


struct QueueKey(Copyable, Movable, Equatable, Comparable):
    """A queued operation's place in the queue: the Rust `(Reverse<Qos>, OperationId)`.
    The more urgent QoS sorts first, then the lower operation id."""

    var qos: Qos
    var id: OperationId

    def __init__(out self, var qos: Qos, id: OperationId):
        """The key of operation `id` queued at `qos`."""
        self.qos = qos^
        self.id = id

    def __eq__(self, other: Self) -> Bool:
        return self.qos == other.qos and self.id == other.id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        if self.qos != other.qos:
            return self.qos > other.qos
        return self.id < other.id

    def __le__(self, other: Self) -> Bool:
        return self < other or self == other

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)


@fieldwise_init
struct KeyApplied(ImplicitlyCopyable, Copyable, Movable):
    """A memory raise a key floor made to a queued operation."""

    # The memory the operation booked before the first raise.
    var base: UInt64
    # The memory the raise gave it.
    var applied: UInt64
    # The raise was taken back because no worker could take it without owning
    # the worker whole: the operation books what it asked for, and the floor
    # does not raise it again.
    var undone: Bool


struct UnservableWait(Copyable, Movable):
    """A queued operation no live worker can run: since when, why, and whether
    the wait counts toward its refusal."""

    var since: FarmTime
    var reason: Unservable
    # `reason` as callers are told it, made once when the reason changes.
    var text: String
    # `False` while only cordoned workers could run it: it waits for the cordon
    # to end and is never refused for it.
    var refusable: Bool

    def __init__(
        out self,
        since: FarmTime,
        var reason: Unservable,
        var text: String,
        refusable: Bool,
    ):
        """A wait begun at `since`."""
        self.since = since
        self.reason = reason^
        self.text = text^
        self.refusable = refusable


struct Operation(Copyable, Movable):
    """One operation: a request, who waits for it, and where it is."""

    var request: Request
    var waiters: List[WaiterId]
    var state: OpState
    # The lease of the newest committed grant, in log order. A committed result
    # is accepted only from this lease.
    var committed_lease: Optional[LeaseId]
    # A result from the current holding has been proposed; later reports for it
    # are duplicates.
    var result_proposed: Bool
    # The proposed result is the farm's give-up of a silent, replaced or
    # never-started lease past its budget (`give_up_charged`), not a worker's.
    var gave_up: Bool
    # While queued: since when, and why, no live worker can run it. Empty while
    # one can.
    var unservable: Optional[UnservableWait]
    # Its runs that ended as the farm's fault, oldest first: the farm reruns it
    # has used (`FARM_RERUNS`).
    var farm_runs: List[FarmRun]
    # The workers those runs ended on, as a sorted set: placement prefers any
    # other (see `fit`).
    var avoid: List[WorkerId]
    # Its leases given up as not started (`NOT_STARTED_RERUNS`).
    var not_started: UInt32
    # Its leases lost (`RequeueReason.is_loss`), counted toward the cap
    # (`with_loss_requeues`).
    var losses: UInt32
    # When it entered the queue: its submission, kept through every give-up of a
    # lease (each one the farm's fault, `RequeueReason`), or the moment a lease
    # was put back without keeping it (`unplace`), unless restored
    # (`restore_whole`); `queue_snapshot` ages the queue from it.
    var queued_at: FarmTime
    # While its memory is one a key floor raised: what it booked before and the
    # raise (`reclamp_key_floor` undoes the raise when no live worker is large
    # enough for it).
    var key_applied: Optional[KeyApplied]

    def __init__(
        out self, var request: Request, var waiters: List[WaiterId], queued_at: FarmTime
    ):
        """A queued operation of `request` that `waiters` wait for, queued at
        `queued_at`, with no lease, no run and no wait."""
        self.request = request^
        self.waiters = waiters^
        self.state = OpState.Queued()
        self.committed_lease = Optional[LeaseId]()
        self.result_proposed = False
        self.gave_up = False
        self.unservable = Optional[UnservableWait]()
        self.farm_runs = List[FarmRun]()
        self.avoid = List[WorkerId]()
        self.not_started = 0
        self.losses = 0
        self.queued_at = queued_at
        self.key_applied = Optional[KeyApplied]()


@fieldwise_init
struct StartSent(ImplicitlyCopyable, Copyable, Movable):
    """When a `Start` was emitted, and the worker session and daemon process it
    was sent to."""

    var at: FarmTime
    var session: UInt64
    var process: UInt64


struct Held(Copyable, Movable):
    """A lease currently held (leased or running)."""

    var operation: OperationId
    # What it booked on its worker.
    var booked: Resources
    # What admission charged it: fixed at its placement, kept until its result.
    var cost: LeaseCost
    # The iOS device it booked on its worker, by id.
    var device: Optional[String]
    # When and to which session its `Start` was emitted; empty until its grant
    # is committed.
    var start_sent: Optional[StartSent]
    # When the grant was made (proposed), and when the worker reported it
    # started.
    var granted_at: FarmTime
    var started_at: Optional[FarmTime]
    # What its placement expected of it, for its release record.
    var placement: Placement

    def __init__(
        out self,
        operation: OperationId,
        var booked: Resources,
        cost: LeaseCost,
        var device: Optional[String],
        granted_at: FarmTime,
        placement: Placement,
    ):
        """A lease just granted: its `Start` not sent and it not started."""
        self.operation = operation
        self.booked = booked^
        self.cost = cost
        self.device = device^
        self.start_sent = Optional[StartSent]()
        self.granted_at = granted_at
        self.started_at = Optional[FarmTime]()
        self.placement = placement


@fieldwise_init
struct FinishedAt(ImplicitlyCopyable, Copyable, Movable):
    """A finished operation still kept, and when it finished."""

    var at: FarmTime
    var operation: OperationId


struct Scheduler(Copyable, Movable):
    """The scheduler core of one leader term.

    It owns the queue, the operations, the workers' bookings and the leases, and
    decides placements. It reads no clock: farm time arrives in every `Input`.
    Leases are numbered `(term, seq)` from the term it was built with.

    Two rules carry its safety, and each holds whatever order inputs arrive in:

    - Commit before Start. Placing an operation emits only `Effect.Commit` of
      the grant. The `Effect.Start` is emitted when that record comes back as
      `Event.Committed`, and never for a grant that is no longer current by
      then.
    - One accepted result per operation. A report is proposed only from the
      lease the operation currently holds under a committed grant, at most once
      per holding. A committed result is accepted only if its lease is the
      operation's newest committed grant (log order decides) and the operation
      is not finished. Results from an expired lease, duplicates and late
      arrivals are dropped. A committed memory kill or lost run that runs the
      operation again (`memory`, `fault`) finishes nothing: the operation is
      queued again, and only a later run's result can finish it.

    A lease is given up, and its operation requeued, when its worker is silent
    for G, and when a worker it still hears from does not list it as running
    (see `Event.WorkerUp` and `Event.Heartbeat`): at once only if the daemon
    process that received its `Start` says so, or was proven stopped by the
    process after it, after the handover grace if another process registered as
    the worker since. A given-up lease can no longer have a result proposed, and
    once the operation is granted again its result loses to the new grant in the
    log."""

    var term: UInt64
    var next_seq: UInt64
    # No lease gets a sequence at or past this one (`use_seq_block`).
    var seq_limit: UInt64
    var next_op: UInt64
    var now: FarmTime
    var ops: OrderedMap[OperationId, Operation]
    # Queued operations, most urgent first, then oldest first, as a sorted set.
    var queue: List[QueueKey]
    # Joinable operations not yet finished, by dedup key.
    var in_flight: OrderedMap[WorkKey, OperationId]
    var workers: OrderedMap[WorkerId, Worker]
    # Every lease currently held (leased or running).
    var held: OrderedMap[LeaseId, Held]
    # How long a queued operation no live worker can run waits before it is
    # refused, in nanoseconds.
    var unservable_wait: UInt64
    # Workers placement skips, and their drains.
    var cordons: Cordons
    # How long a finished operation is kept, in nanoseconds.
    var finished_retention: UInt64
    # Finished operations still kept, in the order they finished, with when they
    # did (so in time order: farm time never goes back); the oldest is first.
    var finished: List[FinishedAt]
    # Requeues not yet taken, while they are recorded at all
    # (`recording_requeues`).
    var requeues: Optional[List[Requeue]]
    # Queued whole-machine operations that fit nowhere, and the worker each
    # holds: work after it in queue order is placed there only as backfill (see
    # `place`).
    var reservations: OrderedMap[OperationId, WorkerId]
    # The memory floors, each operation's memory kills and each node's busy-node
    # kills (`memory`).
    var memory: MemoryState
    # The size key of each operation the caller named one for (`set_size_key`),
    # until the operation is retired. Not in the request, the log or the `Eq`
    # memory state.
    var size_keys: OrderedMap[OperationId, UInt64]
    # The rungs of an action's memory booking (`memory`).
    var ladder: MemoryLadder
    # Whether an own-limit kill climbs the ladder (`set_memory_climb`).
    var climb: Bool
    # Workers a recovered scheduler holds leases for that have not registered
    # yet, and until when they may take to (`recover`).
    var awaited: OrderedMap[WorkerId, FarmTime]
    # Awaited workers whose recovered leases went to a daemon process that may
    # not be the one that registers, and until when those leases are kept once
    # it does (`hold_recovered_leases`).
    var other_process: OrderedMap[WorkerId, FarmTime]
    # The state store refused a write and has not taken one since
    # (`store_unavailable`).
    var store_down: Bool
    # Until when no lease is given up, after the store returned
    # (`store_available`).
    var grace_until: FarmTime
    # How many lost leases refuse an operation (`with_loss_requeues`).
    var loss_cap: UInt32
    # The load predicate's settings, counters and cost predictions
    # (`admission`).
    var admission: Admission
    # The share of a worker's reported memory that is its capacity here
    # (`with_memory_percent`).
    var memory_percent: MemoryPercent
    # The worker each blocked head of the queue holds (see `place`); the last
    # round's, read only to count a hold that changed worker.
    var head_holds: OrderedMap[OperationId, WorkerId]
    # The whole-node settings (`with_whole_node`); empty holds a worker for a
    # blocked whole-machine request as for an action that owns its worker: by
    # the least tail, one per pool, with no mark and no cap.
    var whole_node: Optional[WholeNodeConfig]
    # The longest each operation the caller named one for may run
    # (`set_max_wall`), in nanoseconds, until the operation is retired. Not in
    # the request, the log or the `Eq` memory state.
    var max_walls: OrderedMap[OperationId, UInt64]
    # The max wall time of each operation placed on a worker whose host ends,
    # cut to the time that host had left (`max_wall`); `max_walls` keeps what was
    # given.
    var capped_walls: OrderedMap[OperationId, UInt64]
    # The marks, give-up counts and bars of whole-machine requests
    # (`whole_mark`); empty without whole-node settings.
    var drain: Drain
    # Backfill on held workers (`with_backfill`).
    var backfill: Gate
    # The platform matches the last placement round left, while they are held
    # (`hold_matches`); none otherwise.
    var matches: Matches
    # Whether the matches are held from one round to the next.
    var hold_matches: Bool
    # The curves and wall-minute P90s the scheduler admits by (`with_curves`).
    var curves: CurveBook

    def __init__(out self, term: UInt64):
        """An empty scheduler for the leader of `term`."""
        self.term = term
        self.next_seq = 0
        self.seq_limit = UInt64.MAX
        self.next_op = 0
        self.now = FarmTime.default()
        self.ops = OrderedMap[OperationId, Operation]()
        self.queue = List[QueueKey]()
        self.in_flight = OrderedMap[WorkKey, OperationId]()
        self.workers = OrderedMap[WorkerId, Worker]()
        self.held = OrderedMap[LeaseId, Held]()
        self.unservable_wait = UNSERVABLE_WAIT_NS
        self.cordons = Cordons()
        self.finished_retention = FINISHED_RETENTION_NS
        self.finished = List[FinishedAt]()
        self.requeues = Optional[List[Requeue]]()
        self.reservations = OrderedMap[OperationId, WorkerId]()
        self.memory = MemoryState()
        self.size_keys = OrderedMap[OperationId, UInt64]()
        self.ladder = MemoryLadder.default()
        self.climb = True
        self.awaited = OrderedMap[WorkerId, FarmTime]()
        self.other_process = OrderedMap[WorkerId, FarmTime]()
        self.store_down = False
        self.grace_until = FarmTime.default()
        self.loss_cap = UInt32.MAX
        self.admission = Admission()
        self.memory_percent = MemoryPercent.FULL
        self.head_holds = OrderedMap[OperationId, WorkerId]()
        self.whole_node = Optional[WholeNodeConfig]()
        self.max_walls = OrderedMap[OperationId, UInt64]()
        self.capped_walls = OrderedMap[OperationId, UInt64]()
        self.drain = Drain()
        self.backfill = Gate()
        self.matches = Matches()
        self.hold_matches = False
        self.curves = CurveBook()


def with_finished_retention(mut s: Scheduler, retention_ns: UInt64):
    """Keeps a finished operation for `retention_ns` nanoseconds after its
    waiters are answered (instead of `FINISHED_RETENTION_NS`), then drops it."""
    s.finished_retention = retention_ns


def with_whole_node(mut s: Scheduler, var config: WholeNodeConfig):
    """Holds the worker for a blocked whole-machine request that is the cheapest
    to drain (`js_whole.cost.drain_cost`: the latest end bound of its leases,
    then the fewest leases, then the first by name) under a mark, held to the
    caps below. An end bound is a lease's start plus the longest it may run
    (`set_max_wall`). Without this a scheduler holds the worker cheapest to drain
    as for an action that owns its worker: picked again every round, for the
    first whole-machine request of a pool in queue order, with no mark and no
    cap.

    A worker that fits (one with no lease) is taken at once while the ceiling
    and the floor kept for ordinary work allow one more whole worker
    (`max_draining` does not apply: the take drains nothing, and the
    last-capable rule is not read: an older ordinary request a quiet worker
    could run is placed on it first). A request that holds a mark takes it
    whatever the caps, as its mark is already counted; any other that a cap
    stops stays queued and `whole_wait` says which. A request that fits nowhere
    holds a worker in the first round that sees it, and marks it (`whole_mark`)
    with a deadline of `drain_deadline`, or the longest it may run when none is
    set (the one given with `set_max_wall`; with neither, the end of time). The
    deadline is when the worker is expected to be drained at the latest:
    reaching it does not give the hold up, so the mark stays until the request
    is placed or cancelled, and nothing running is stopped. `drain_after`,
    `max_reserve_attempts` and `reserve_backoff` are not read: nothing waits
    before it holds, and nothing counts its attempts. The marks and bars are in
    memory only; a recovered scheduler has none until `restore_whole` puts them
    back.

    A new mark is made only while the caps allow it: whole workers (marks and
    held whole-machine leases, never a head's hold) below `max_whole_node` when
    it is set and below the capable workers less `keep_for_ordinary`, counted at
    each round, so with no `max_whole_node` the workers that serve whole-machine
    leases are the only bound; marks on busy workers below `max_draining`, and
    the worker not the last one an older ordinary request that waits could run
    on, unless `allow_last_capable` (then the next worker by drain cost is
    tried). A request a cap stops holds nothing and `whole_wait` says which. The
    pool is every worker that serves whole-machine leases: all but a quarantined
    or draining one counts as capable, a lost one too. When the ceiling falls
    below the whole workers, the newest marks beyond it are dropped, never a held
    lease. `max_whole_node_per_consumer` is not enforced here: no request,
    waiter or qos names a consumer, so the setting is ignored. The lease server
    or the registry, where the caller's identity exists, enforces it. Workers of
    every platform count toward one ceiling and one `max_draining`."""
    s.whole_node = Optional[WholeNodeConfig](config^)


def operations(s: Scheduler) -> Int:
    """How many operations it holds: every unfinished one, and each finished one
    for the finished retention."""
    return len(s.ops)


def recording_requeues(mut s: Scheduler):
    """Keeps a `Requeue` for each lease the scheduler gives up until
    `take_requeues` takes it. Off by default, so a caller that never takes them
    (a simulation) does not collect them without end."""
    s.requeues = Optional[List[Requeue]](List[Requeue]())


def take_requeues(mut s: Scheduler) -> List[Requeue]:
    """The leases given up since the last call, oldest first; always empty
    unless built with `recording_requeues`."""
    if not s.requeues:
        return List[Requeue]()
    var out = s.requeues.value().copy()
    s.requeues = Optional[List[Requeue]](List[Requeue]())
    return out^


def with_unservable_wait(mut s: Scheduler, wait_ns: UInt64):
    """Refuses a queued operation once no live worker has been able to run it
    for `wait_ns` nanoseconds (instead of `UNSERVABLE_WAIT_NS`)."""
    s.unservable_wait = wait_ns


def with_load_config(mut s: Scheduler, config: LoadConfig):
    """Admits actions as `config` says. A scheduler built with `Scheduler(term)`
    places by load with the defaults of `LoadConfig`: `On`, 5 s windows, `f` 1.0,
    `s_cpu` 0.10, `s_mem` 0, the flat-memory guard at `d` 0 and charges ending at
    the expected life plus 2 minutes. `PlacementLoad.Off` here is the rollback
    switch to the booked rule."""
    s.admission.configure(config)


def with_memory_percent(mut s: Scheduler, percent: MemoryPercent):
    """Takes `percent` of the memory a worker reports as that worker's capacity:
    `floor(memory * percent / 100)` bytes, once, when the worker registers or its
    report changes. Every admission path reads the capacity so cut (the load
    predicate, the flat-memory guard, the memory ladder's cap, the whole-host
    test, VM booking, the unservable check) and `capacity` shows it. Cores,
    GPUs, VM slots and the lease cap are not cut, and neither is any figure an
    agent measures or a job's learned memory. Set it before the first worker
    registers."""
    s.memory_percent = percent


def memory_percent(s: Scheduler) -> MemoryPercent:
    """The share of a worker's reported memory this scheduler takes as its
    capacity."""
    return s.memory_percent


def with_curves(mut s: Scheduler, var curves: CurveBook):
    """Holds `curves` for the rule that charges a lease by a curve over its
    lifetime. The flat rule does not read them: a key that has a curve is charged
    flat and counted (`LoadCounters.curve_flat`)."""
    s.curves = curves^


def with_loss_requeues(mut s: Scheduler, cap: UInt32):
    """Refuses an operation whose lease has been lost `cap` times (instead of
    requeueing it again for ever). The refusal is committed through the log like
    an unservable one, and answers the callers with its reason. Off by default:
    `Scheduler(term)` never refuses for losses."""
    s.loss_cap = cap


def with_memory_floors(mut s: Scheduler, bound: Int):
    """Keeps at most `bound` memory floors (instead of `MEMORY_FLOORS`); past
    that, the one raised longest ago is forgotten first. Replaces the memory
    state."""
    s.memory = MemoryState(bound)


def set_memory_ladder(mut s: Scheduler, var ladder: MemoryLadder):
    """Climbs `ladder` after an own-limit kill, instead of
    `MemoryLadder.default`. Runs already booked keep their booking."""
    s.ladder = ladder^


def with_memory_climb(mut s: Scheduler, climb: Bool):
    """The climb on or off: `set_memory_climb`."""
    s.climb = climb


def set_memory_climb(mut s: Scheduler, climb: Bool):
    """Whether an own-limit kill climbs the ladder (the default, `True`) or
    finishes the operation with `Failure.OutOfMemory` as a kill at the cap does.

    With the climb off the kill is still recorded as a `MemoryRun`, but no
    booking, floor or key floor is raised and the operation is not requeued, so
    every run of an action books what the front asked for. A node-pressure kill
    is unchanged. The setting is not stored: a recovered scheduler holds the one
    its caller gave it. Runs already killed keep what they raised."""
    s.climb = climb
