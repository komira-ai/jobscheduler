# =============================================================================
# js_server/drain.mojo -- the requests a drain waits for
# =============================================================================
#
# The port of the wait and the cut of the request drain of the Rust server's
# listener (crates/js-lease-server/src/listener.rs, `accept_all`), whose
# closing of the listener comes with the listeners' step: a request holds a
# place while it runs, a drain refuses new requests from the moment it
# begins, and it waits, up to its deadline, for the places still held to be
# let go. What is still held at the deadline the stop cuts: `cut` tells the
# requests that do not run as tasks of the runtime (a connection on a thread
# of its own, whose place `admit_own` gives) to end, and the server's drain
# then waits, without a limit, for every such place to be given back, as the
# second wait of `accept_all` does (`finish_cut`). A place of a task of the
# runtime is not in that wait: the runtime's stop cancels the task but keeps
# its body, and so its place, until its last handle goes, which can be after
# the drain returns.
#
# An admission and the start of the drain cannot cross. An admission counts
# itself in before it reads whether the drain began, and the drain marks
# itself begun before it reads the count (both sequentially consistent). So
# either the admission sees the mark, counts itself out again and is refused,
# or the drain sees the count and waits for the request.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI32, AtomicI64
from clock import Clock
from sync import Condvar

struct _DrainCell(Movable):
    """What a drain and its requests share."""

    var running: AtomicI64  # the requests that hold a place
    var own: AtomicI64  # of them, those on a thread of their own
    var draining: AtomicI32  # 1 once the drain began
    var cut: AtomicI32  # 1 once the drain cut what still ran
    var idle: Condvar  # given each time a request lets its place go

    def __init__(out self):
        self.running = AtomicI64(Int64(0))
        self.own = AtomicI64(Int64(0))
        self.draining = AtomicI32(Int32(0))
        self.cut = AtomicI32(Int32(0))
        self.idle = Condvar()


struct Running(Movable):
    """The place of one running request. Letting it go (dropping it) ends
    the request for the drain."""

    var _cell: ArcPointer[_DrainCell]
    var _own: Bool  # whether the place is of a request on a thread of its own

    def __init__(out self, cell: ArcPointer[_DrainCell], own: Bool):
        self._cell = cell
        self._own = own

    def __deinit__(deinit self):
        if self._own:
            _ = self._cell[].own.fetch_sub(Int64(1))
        _ = self._cell[].running.fetch_sub(Int64(1))
        self._cell[].idle.notify()


struct Drain(Copyable, Movable):
    """The server's running requests, and whether a drain began. Copies
    share one count."""

    var _cell: ArcPointer[_DrainCell]

    def __init__(out self):
        self._cell = ArcPointer[_DrainCell](_DrainCell())

    def admit(self) -> Optional[Running]:
        """A place for a new request that runs as a task of the runtime, or
        none once the drain began."""
        return self._admit(False)

    def admit_own(self) -> Optional[Running]:
        """A place for a new request on a thread of its own, which reads
        `is_cut` and ends once it is cut, or none once the drain began.
        `finish_cut` waits for these places."""
        return self._admit(True)

    def _admit(self, own: Bool) -> Optional[Running]:
        """A place, counted in `own` too when `own`, or none once the drain
        began."""
        var step = Int64(1) if own else Int64(0)
        _ = self._cell[].running.fetch_add(Int64(1))
        _ = self._cell[].own.fetch_add(step)
        if self._cell[].draining.load() != 0:
            # Refused: count it out again, and give the drain's signal, as
            # a request that ends does.
            _ = self._cell[].own.fetch_sub(step)
            _ = self._cell[].running.fetch_sub(Int64(1))
            self._cell[].idle.notify()
            return None
        return Running(self._cell, own)

    def begin(self):
        """Begins the drain: from now on `admit` refuses. Begun once, it
        stays begun."""
        self._cell[].draining.store(Int32(1))

    def draining(self) -> Bool:
        """True once the drain began."""
        return self._cell[].draining.load() != 0

    def cut(self):
        """Cuts the requests still running: from now on `is_cut` is True,
        and a request that reads it ends at once, giving its place back.
        Cut once, it stays cut."""
        self._cell[].cut.store(Int32(1))

    def is_cut(self) -> Bool:
        """True once the drain cut the requests still running."""
        return self._cell[].cut.load() != 0

    def running(self) -> Int:
        """The requests that hold a place. An admission that is being
        refused counts in it until it counts itself out again."""
        return Int(self._cell[].running.load())

    def own(self) -> Int:
        """The requests on a thread of their own (`admit_own`) that hold a
        place."""
        return Int(self._cell[].own.load())

    def finish_cut[C: Clock](self, clock: C):
        """Waits, without a limit, until no request on a thread of its own
        holds a place: after `cut`, each reads it and ends."""
        while self.own() > 0:
            _ = self._cell[].idle.wait_until(clock, UInt64.MAX)

    def finish[C: Clock](self, clock: C, deadline_ns: UInt64) -> Int:
        """Waits until no request holds a place or `clock` reaches
        `deadline_ns`, and answers how many still hold one."""
        while self.running() > 0:
            if not self._cell[].idle.wait_until(clock, deadline_ns):
                break
        return self.running()
