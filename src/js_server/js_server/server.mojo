# =============================================================================
# js_server/server.mojo -- the server's start, lanes and drain
# =============================================================================
#
# What the Rust server's start makes (crates/js-lease-server/src/program.rs:
# one tokio runtime with its defaults, as many workers as CPUs and a blocking
# pool that may grow to 512 threads), made of fixed lanes instead
# (docs/design/mojo-jobscheduler.md, section 3.2):
#
#   * the workers of komira's work-stealing runtime: the CPUs the process may
#     use (`host_probe.service_worker_count`), unless the start names a count.
#     They run the tasks: the listeners and their connections, the routes,
#     the tick loop. The runtime holds at most one task per connection
#     (`max_connections`) and `SERVICE_TASKS` more. Its blocking pool is
#     the smallest komira takes (`BLOCKING_THREADS`, `BLOCKING_QUEUE`), as no
#     task hands it a job, and its reactor's table holds a registration for
#     each task and each queued pool job;
#   * the store lane (js_store): one thread per session of the store. A call
#     waits in its queue for a session; the queue is sized for a call of each
#     task and of the two lanes below, and a call past it is refused by name.
#     A server with no store (the Rust server started with neither `--store`
#     nor `--job-listen`, `Server.without_store`) has no such lane: its
#     `store` slot is empty, reports 0 sessions, and refuses a call by name;
#   * the Listen lane, of one thread, and the Pass lane, of one thread.
#
# No lane grows. `start_line` names their sizes as read back from the lanes
# (`store 0` for a server with no store).
#
# The drain: `drain` refuses new requests, waits up to the drain timeout for
# the ones running (`Limits.drain_timeout_ms`), then stops the runtime, which
# cuts what still runs (`Drain.cut`, which the connections read, and the
# runtime's stop, which cancels the tasks), and then waits, with no deadline,
# until every request place is let go: the wait and the cut of the drain in
# the Rust listener's `accept_all`, which after its cut waits for all the
# connection permits again so that the cut tasks are dropped (the router
# clone released, the job store's file free for a restart) before `serve`
# returns. A task's place is let go when the task is dropped, which is when
# nothing holds its handle any more: a request task is spawned and its handle
# dropped (detached), as the accept loop does, or joined from another thread.
# A connection on a thread of its own lets its place go once it reads the
# cut. A timeout too long to count in nanoseconds waits without a limit. The
# lanes end when the server is dropped: their threads run the calls already
# queued, then end.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from js_config.config import Limits
from js_state import Store
from js_store.lane import STORE_LANE, StoreCall, StoreLane, StoreWait

from async_rt.runtime.fixed_lane import FixedLane
from async_rt.runtime.io_lane import IoWork
from async_rt.work_stealing.runtime import (
    WorkStealingConfig,
    WorkStealingRuntime,
)
from async_rt.work_stealing.task_cell import StealableTask

from js_server.drain import Drain
from js_server.lanes import (
    BLOCKING_QUEUE,
    BLOCKING_THREADS,
    LISTEN_LANE,
    LaneSizes,
    PASS_LANE,
    SERVICE_TASKS,
    start_line,
)

comptime _NS_PER_MS = UInt64(1_000_000)


def _tasks(limits: Limits) -> Int:
    """The tasks the runtime holds: one per connection and `SERVICE_TASKS`."""
    return Int(limits.max_connections) + SERVICE_TASKS


struct StoreSlot[S: Store, C: StoreCall](Movable):
    """The server's store lane, or nothing for a server that has no store."""

    var _lane: Optional[StoreLane[Self.S, Self.C]]

    def __init__(out self):
        """The slot of a server with no store."""
        self._lane = None

    def __init__(out self, var lane: StoreLane[Self.S, Self.C]):
        """The slot that holds `lane`."""
        self._lane = Optional[StoreLane[Self.S, Self.C]](lane^)

    def present(self) -> Bool:
        """True when the server has a store lane."""
        return Bool(self._lane)

    def sessions(self) -> Int:
        """The lane's threads, one per session; 0 when there is no store."""
        if not self._lane:
            return 0
        return self._lane.value().sessions()

    def submit(mut self, var call: Self.C) raises -> StoreWait[Self.S, Self.C]:
        """Queues `call` on the lane (`StoreLane.submit`); raises, naming the
        lane, when the server has no store."""
        if not self._lane:
            raise Error(STORE_LANE + ": the server has no store")
        return self._lane.value().submit(call^)


struct Server[T: StealableTask, S: Store, C: StoreCall, W: IoWork](Movable):
    """The server's lanes, from its start on: the runtime's tasks of type
    `T`, the store `S` and its calls `C`, and the Listen and Pass lanes'
    work `W`."""

    var runtime: WorkStealingRuntime[Self.T]
    """The work-stealing runtime the tasks run on."""
    var store: StoreSlot[Self.S, Self.C]
    """The store, and its lane of one thread per session; empty for a server
    with no store."""
    var listen: FixedLane[Self.W]
    """The Listen lane, of one thread."""
    var placement: FixedLane[Self.W]
    """The Pass lane, of one thread."""
    var requests: Drain
    """The running requests, which a drain waits for."""
    var _drain_ns: UInt64

    def __init__(
        out self,
        limits: Limits,
        var store: Self.S,
        sessions: Int,
        worker_threads: Optional[Int],
    ) raises:
        """Starts the lanes: the runtime's workers (`worker_threads`, or the
        CPUs the process may use), `sessions` store sessions, and the Listen
        and Pass lanes. Raises what the part that refuses its size raises."""
        # Every task, and the one thread of each of the two lanes below, may
        # wait on the store at once.
        var lane = StoreLane[Self.S, Self.C](
            store^, sessions, _tasks(limits) + 2
        )
        self = Self._start(limits, StoreSlot[Self.S, Self.C](lane^), worker_threads)

    @staticmethod
    def over_shared(
        limits: Limits,
        store: ArcPointer[Self.S],
        sessions: Int,
        worker_threads: Optional[Int],
    ) raises -> Self:
        """Starts the lanes as the constructor does, over `store`, a store the
        job tables hold too: the store lane's calls and theirs go to the one
        store and its one set of sessions. Raises as the constructor does."""
        var lane = StoreLane[Self.S, Self.C](
            shared=store, sessions=sessions, waiting=_tasks(limits) + 2
        )
        return Self._start(limits, StoreSlot[Self.S, Self.C](lane^), worker_threads)

    @staticmethod
    def without_store(
        limits: Limits, worker_threads: Optional[Int]
    ) raises -> Self:
        """Starts the lanes of a server that has no store (the Rust server
        started with neither `--store` nor `--job-listen`): the runtime's
        workers and the Listen and Pass lanes, and an empty store slot, so
        `sizes` reports `store 0`. Raises what the part that refuses its size
        raises."""
        return Self._start(limits, StoreSlot[Self.S, Self.C](), worker_threads)

    @staticmethod
    def _start(
        limits: Limits,
        var store: StoreSlot[Self.S, Self.C],
        worker_threads: Optional[Int],
    ) raises -> Self:
        """The lanes around `store`."""
        var tasks = _tasks(limits)
        var runtime = WorkStealingRuntime[Self.T](
            WorkStealingConfig(
                blocking_queue=BLOCKING_QUEUE,
                blocking_threads=BLOCKING_THREADS,
                # A registration for each task, and the pool's completion
                # entries, which the table counts too.
                max_registrations=tasks + BLOCKING_QUEUE,
                max_tasks=tasks,
                worker_threads=worker_threads,
            )
        )
        var listen = FixedLane[Self.W](LISTEN_LANE, 1, 2)
        var placement = FixedLane[Self.W](PASS_LANE, 1, 2)
        # A timeout too long to count in nanoseconds waits without a limit.
        var drain_ns = UInt64.MAX
        if limits.drain_timeout_ms <= UInt64.MAX // _NS_PER_MS:
            drain_ns = limits.drain_timeout_ms * _NS_PER_MS
        return Self(runtime^, store^, listen^, placement^, drain_ns)

    def __init__(
        out self,
        var runtime: WorkStealingRuntime[Self.T],
        var store: StoreSlot[Self.S, Self.C],
        var listen: FixedLane[Self.W],
        var placement: FixedLane[Self.W],
        drain_ns: UInt64,
    ):
        """The server of lanes already started."""
        self.runtime = runtime^
        self.store = store^
        self.listen = listen^
        self.placement = placement^
        self.requests = Drain()
        self._drain_ns = drain_ns

    def sizes(self) -> LaneSizes:
        """The size of each lane, read from the lanes."""
        return LaneSizes(
            workers=self.runtime.worker_count(),
            store=self.store.sessions(),
            listen=self.listen.thread_count(),
            placement=self.placement.thread_count(),
        )

    def start_line(self, version: String) -> String:
        """The start line of `version`, with the size of each lane."""
        return start_line(version, self.sizes())

    def drain[K: Clock](mut self, clock: K) -> Int:
        """Refuses new requests, waits until the running ones finish or
        `clock` passes the drain timeout, then cuts what still runs (the
        requests' `is_cut`, and the runtime's stop) and waits, with no
        deadline, until every request place is let go: the cut requests have
        been dropped when this returns. Answers how many requests still ran
        at the deadline: the cut ended them."""
        self.requests.begin()
        var now = clock.now_ns()
        var deadline = UInt64.MAX
        if self._drain_ns <= UInt64.MAX - now:
            deadline = now + self._drain_ns
        var cut = self.requests.finish(clock, deadline)
        self.requests.cut()
        self.runtime.signal_shutdown_all()
        # A connection on a thread of its own lets its place go once it reads
        # the cut, a task once it is dropped: the drain returns only when
        # every place is back, with no deadline, as the second wait of the
        # Rust listener's `accept_all`.
        _ = self.requests.finish(clock, UInt64.MAX)
        return cut
