# =============================================================================
# js_server/drain.mojo -- the requests a drain waits for
# =============================================================================
#
# The port of the wait and the cut of the request drain of the Rust server's
# listener (crates/js-lease-server/src/listener.rs, `accept_all`), whose
# closing of the listener comes with the listeners' step: a request holds a
# place while it runs, a drain refuses new requests from the moment it
# begins, and it waits, up to its deadline, for the places still held to be
# let go. What is still held at the deadline the stop cuts.
#
# One word holds both the count of running requests and the mark that the
# drain began, so an admission and the start of the drain cannot cross: a
# request either was admitted before the drain began, and the drain waits for
# it, or is refused.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI64
from clock import Clock
from sync import Condvar

# The bit of the word that marks a drain begun; the bits below it count the
# running requests.
comptime _DRAINING: Int64 = Int64(1) << 62


struct _DrainCell(Movable):
    """What a drain and its requests share."""

    var word: AtomicI64
    var idle: Condvar  # given each time a request lets its place go

    def __init__(out self):
        self.word = AtomicI64(Int64(0))
        self.idle = Condvar()


struct Running(Movable):
    """The place of one running request. Letting it go (dropping it) ends
    the request for the drain."""

    var _cell: ArcPointer[_DrainCell]

    def __init__(out self, cell: ArcPointer[_DrainCell]):
        self._cell = cell

    def __deinit__(deinit self):
        _ = self._cell[].word.fetch_sub(Int64(1))
        self._cell[].idle.notify()


struct Drain(Copyable, Movable):
    """The server's running requests, and whether a drain began. Copies
    share one count."""

    var _cell: ArcPointer[_DrainCell]

    def __init__(out self):
        self._cell = ArcPointer[_DrainCell](_DrainCell())

    def admit(self) -> Optional[Running]:
        """A place for a new request, or none once the drain began."""
        while True:
            var word = self._cell[].word.load()
            if (word & _DRAINING) != 0:
                return None
            if self._cell[].word.compare_exchange(word, word + 1):
                return Running(self._cell)

    def begin(self):
        """Begins the drain: from now on `admit` refuses. Begun once, it
        stays begun."""
        while True:
            var word = self._cell[].word.load()
            if self._cell[].word.compare_exchange(word, word | _DRAINING):
                return

    def draining(self) -> Bool:
        """True once the drain began."""
        return (self._cell[].word.load() & _DRAINING) != 0

    def running(self) -> Int:
        """The requests that hold a place."""
        return Int(self._cell[].word.load() & (_DRAINING - 1))

    def finish[C: Clock](self, clock: C, deadline_ns: UInt64) -> Int:
        """Waits until no request holds a place or `clock` reaches
        `deadline_ns`, and answers how many still hold one."""
        while self.running() > 0:
            if not self._cell[].idle.wait_until(clock, deadline_ns):
                break
        return self.running()
