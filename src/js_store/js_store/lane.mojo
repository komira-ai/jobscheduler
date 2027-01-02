# =============================================================================
# js_store/lane.mojo -- the store lane
# =============================================================================
#
# The lane every store call of the server runs on (docs/design/mojo-jobscheduler.md,
# section 3.2). The Rust server runs each one through `blocking()`
# (crates/js-lease-server/src/util.rs) on tokio's blocking pool, which may grow
# to 512 threads, and the call then waits inside the store for one of its 8
# sessions (crates/js-state/src/postgres/session.rs). Here the lane has one
# thread per session, made at start: `sessions` threads, never more, and a call
# waits in the lane's queue for a free one, in the order the calls were made.
#
# The queue is komira's `FixedLane` (async_rt/runtime/fixed_lane.mojo) and is
# bounded: it holds `waiting` calls, rounded up to a power of two and to at
# least 2 (the ring of `channel.mpsc` needs two places to tell a full place
# from a free one). The server sizes it for a call of each task it may run
# and of its Listen and Pass lanes (js_server/server.mojo). A call past it is
# refused by name, and no thread is added for it.
#
# A call waits without a deadline. A caller that gave up on a call its session
# had not run yet would not stop the call from running later, a write among
# them, so the lane has no "late" answer: a call that waits for a session is
# answered once it ran.
#
# One body type runs on a lane, `C: StoreCall`, as on komira's runtime: a
# server with several kinds of call gives them one type that holds which kind
# it runs. Every session thread calls the one store the lane was given, which
# the `Store` trait lets threads share (js_state/store.mojo).
# =============================================================================

from std.memory import ArcPointer

from clock import MonotonicClock
from js_state import Store
from js_state.postgres import DEFAULT_MAX_CONNECTIONS

from async_rt.runtime.fixed_lane import (
    FixedLane,
    LANE_WAITING,
    LaneCall,
)
from async_rt.runtime.io_lane import IoWork

comptime DEFAULT_SESSIONS: Int = DEFAULT_MAX_CONNECTIONS
"""The store's sessions when nothing sets them: the Rust store's 8."""

comptime STORE_LANE = "js-store"
"""The lane's name, which each of its threads carries."""


trait StoreCall(Movable, Deinitable):
    """One call to the store, run on a session thread of the lane."""

    def call[S: Store](mut self, store: S) raises:
        """Runs the call against `store`. What it raises is handed to the
        caller, and the session serves the next call."""
        ...


struct _Session[S: Store, C: StoreCall](IoWork):
    """A call as the lane runs it: the call and the store it runs against."""

    var store: ArcPointer[Self.S]
    var body: Optional[Self.C]  # taken once, by the caller's `wait`

    def __init__(out self, store: ArcPointer[Self.S], var body: Self.C):
        self.store = store
        self.body = Optional[Self.C](body^)

    def run(mut self) raises:
        self.body.value().call(self.store[])


struct StoreWait[S: Store, C: StoreCall](Movable):
    """The caller's claim on one call the lane took."""

    var _call: LaneCall[_Session[Self.S, Self.C]]

    def __init__(out self, var call: LaneCall[_Session[Self.S, Self.C]]):
        self._call = call^

    def answered(self) -> Bool:
        """True once a session ran the call, whether it raised or not."""
        return self._call.poll(UInt64(0)) != LANE_WAITING

    def wait(mut self) raises -> Self.C:
        """Waits until a session ran the call, then hands the call back as
        it left it. Raises, naming the lane, what the call raised."""
        _ = self._call.wait(MonotonicClock())
        var session = self._call.take_work()
        return session.body.take()


struct StoreLane[S: Store, C: StoreCall](Movable):
    """The store, and the lane of one thread per session its calls run on."""

    var _store: ArcPointer[Self.S]
    var _lane: FixedLane[_Session[Self.S, Self.C]]
    var _sessions: Int
    var _queue: Int

    def __init__(out self, var store: Self.S, sessions: Int, waiting: Int) raises:
        """Starts `sessions` threads, one per session, with a queue for at
        least `waiting` calls that wait for one (and at least 2). Raises, naming the lane,
        for fewer than one session or no room for a waiting call."""
        self = Self(shared=ArcPointer[Self.S](store^), sessions=sessions, waiting=waiting)

    def __init__(out self, *, shared: ArcPointer[Self.S], sessions: Int, waiting: Int) raises:
        """The lane over `shared`, a store other holders call too (the job
        tables over it): the lane's calls and theirs go to the one store, and
        so to its one set of sessions. Starts the threads as the constructor
        above does, and raises as it does."""
        if sessions < 1:
            raise Error(
                STORE_LANE
                + ": the store's session count must be at least 1, got "
                + String(sessions)
            )
        if waiting < 1:
            raise Error(
                STORE_LANE
                + ": the calls that may wait for a session must be at least 1, got "
                + String(waiting)
            )
        var queue = 2
        while queue < waiting:
            queue *= 2
        self._store = shared.copy()
        self._lane = FixedLane[_Session[Self.S, Self.C]](STORE_LANE, sessions, queue)
        self._sessions = sessions
        self._queue = queue

    def sessions(self) -> Int:
        """The lane's threads, one per session: the number it was made with,
        for as long as it lives."""
        return self._lane.thread_count()

    def submit(mut self, var call: Self.C) raises -> StoreWait[Self.S, Self.C]:
        """Queues `call` for the next free session and returns at once.
        Raises, naming the lane, when every place of its queue holds a call
        that waits; nothing is queued then."""
        var sub = self._lane.submit(_Session[Self.S, Self.C](self._store, call^), UInt64.MAX)
        if not sub.accepted():
            raise Error(
                STORE_LANE
                + ": the "
                + String(self._queue)
                + " places of the lane's queue each hold a call that waits for one of the store's "
                + String(self._sessions)
                + " sessions"
            )
        return StoreWait[Self.S, Self.C](sub.take_call())
