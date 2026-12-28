# =============================================================================
# dispatch.mojo: what the session tells the dispatch poller: the route of the
# session it holds, and when to end (`Cell`).
#
# The port of crates/js-agent/src/dispatch/cell.rs. The agent polls
# `DISPATCH_PATH` only for a session whose welcome says `dispatch_poll`: the
# session publishes a `Route` (the host, the epoch, the session secret) at
# every welcome, a later welcome replaces it and one without the flag
# withdraws it. The poller (poller.mojo) waits for a route, polls, and pauses
# after a failure; a new welcome and the close end a pause at once. A drain
# and the end of the loop close the cell: the poller takes no route from then
# on.
#
# Copies of a `Cell` share one state, so the session's thread and the
# poller's hold one each. The state is under komira's `SpinMutex`, and the
# poller's waits are on a `Condvar` with a time limit read from the clock it
# is given (komira's `sync`, step K28); only the poller waits on it.
#
# The poller's lines wait here for the session to print, at most `LINES_CAP`;
# the rest are counted, and the count is the first line taken.
#
# A `Route`'s text names the secret as `..`.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from sync import Condvar, SpinMutex

from js_wire import Welcome


comptime LINES_CAP: Int = 64
"""The most poller lines the cell keeps for the session to print."""


struct Route(Copyable, Movable, Writable):
    """The session a poll belongs to, as its welcome gave it."""

    # The host's id.
    var host_id: String
    # The session epoch of the welcome.
    var epoch: UInt64
    # The session secret of the welcome. A poll carries it as a heartbeat does.
    var session: String

    def __init__(out self, var host_id: String, epoch: UInt64, var session: String):
        """The route of the given parts."""
        self.host_id = host_id^
        self.epoch = epoch
        self.session = session^

    def write_to(self, mut writer: Some[Writer]):
        """Writes every field but the secret, which reads `..`."""
        writer.write("Route { host_id: ", self.host_id, ", epoch: ", self.epoch, ", session: .. }")


struct Due(Copyable, Movable):
    """A route to poll, with the generation of the welcome that gave it."""

    # Counts the welcomes: a route is told apart from the one before it by it.
    var generation: UInt64
    # The route.
    var route: Route

    def __init__(out self, generation: UInt64, var route: Route):
        """The due route of the given parts."""
        self.generation = generation
        self.route = route^


struct _CellState(Movable):
    """What both threads see, the lock that guards it and the poller's
    signal."""

    var mutex: SpinMutex
    var changed: Condvar
    var generation: UInt64
    var route: Optional[Route]
    var closed: Bool
    var lines: List[String]
    var lost: UInt64

    def __init__(out self):
        self.mutex = SpinMutex()
        self.changed = Condvar()
        self.generation = 0
        self.route = None
        self.closed = False
        self.lines = List[String]()
        self.lost = 0


struct Cell(Copyable, Movable):
    """The meeting place of the heartbeat loop, which publishes a route at
    every welcome, and the poller, which waits for one."""

    var _state: ArcPointer[_CellState]

    def __init__(out self):
        """A cell with no route."""
        self._state = ArcPointer[_CellState](_CellState())

    def _wake(self):
        self._state[].changed.notify()

    def publish(self, host_id: String, welcome: Welcome):
        """Records the welcome of host `host_id`'s session: the route to poll
        when it says `dispatch_poll`, none otherwise (which stops the
        poller)."""
        ref state = self._state[]
        state.mutex.lock()
        state.generation += 1
        state.route = None
        if welcome.dispatch_poll:
            state.route = Route(host_id.copy(), welcome.epoch, welcome.session.copy())
        state.mutex.unlock()
        self._wake()

    def note(self, var lines: List[String]):
        """Keeps the poller's `lines` for the session to print; past
        `LINES_CAP` waiting they are counted and dropped."""
        ref state = self._state[]
        state.mutex.lock()
        for line in lines:
            if len(state.lines) < LINES_CAP:
                state.lines.append(line.copy())
            else:
                state.lost += 1
        state.mutex.unlock()

    def take_lines(self) -> List[String]:
        """The poller's lines since the last call; a first line says how many
        were dropped when more than `LINES_CAP` piled up."""
        ref state = self._state[]
        state.mutex.lock()
        var lines = List[String]()
        if state.lost > 0:
            lines.append("dispatch: " + String(state.lost) + " log line(s) were dropped")
            state.lost = 0
        lines.extend(state.lines.copy())
        state.lines = List[String]()
        state.mutex.unlock()
        return lines^

    def close(self):
        """Ends the poller: it takes no route from now on, and a pause ends at
        once."""
        ref state = self._state[]
        state.mutex.lock()
        state.closed = True
        state.mutex.unlock()
        self._wake()

    def try_route(self) -> Optional[Due]:
        """The route of the latest welcome, with its generation, when there is
        one and the cell is open; never waits."""
        ref state = self._state[]
        state.mutex.lock()
        var due = Optional[Due]()
        if state.route and not state.closed:
            due = Due(state.generation, state.route.value().copy())
        state.mutex.unlock()
        return due^

    def _closed_or_moved(self, generation: UInt64) -> Bool:
        ref state = self._state[]
        state.mutex.lock()
        var done = state.closed or state.generation != generation
        state.mutex.unlock()
        return done

    def wait_route[C: Clock](self, clock: C) -> Optional[Due]:
        """`try_route`, waiting for it: none once the cell is closed. `clock`
        only paces the waits; no time limit ends this one."""
        while True:
            var due = self.try_route()
            if due:
                return due^
            ref state = self._state[]
            state.mutex.lock()
            var closed = state.closed
            state.mutex.unlock()
            if closed:
                return None
            _ = state.changed.wait_until(clock, UInt64.MAX)

    def pause[C: Clock](self, limit_ns: UInt64, generation: UInt64, clock: C) -> Bool:
        """Waits at most `limit_ns` on `clock`, and not at all past the close
        or a welcome later than `generation`: the poller's backoff, which a new
        session or the end cuts short. True when it was cut short."""
        var now = clock.now_ns()
        var deadline = now + limit_ns if limit_ns < UInt64.MAX - now else UInt64.MAX
        while True:
            if self._closed_or_moved(generation):
                return True
            if not self._state[].changed.wait_until(clock, deadline):
                return self._closed_or_moved(generation)
