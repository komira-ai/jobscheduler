# =============================================================================
# js_job_service/gate.mojo -- the places of the calls on the job tables
# =============================================================================
#
# The port of the `Gate` of crates/js-lease-server/src/job_api/mod.rs and the
# waiting half of `JobApi::on_tables`: at most `STORE_CALLS` calls on the job
# tables run at once (four times the Postgres store's default pool of 8
# connections: more would only wait for a connection inside the store), and a
# call waits at most `STORE_CALL_WAIT_NS` for one of them. Past the wait it
# runs nothing; its caller answers as a store too busy to take it.
#
# Differences from the Rust code:
#
#   - The gate is a count of the places taken and a `sync.Condvar` the places
#     given back signal, waited on with `wait_until` on the service's clock
#     (as js_server's drain waits), not a tokio semaphore and timer.
#   - The call runs on the calling thread (decision D-g of step J28: the job
#     store is shared by threads and its calls wait for a session of the store
#     lane themselves), so the place is held for as long as the caller keeps
#     the `Place` it was given, and given back when that is dropped.
#   - A signal of the condition is kept for one wait only, so a waiter that
#     takes a place while another is free signals again, and a second waiter
#     does not sleep to its deadline through a place given back meanwhile.
# =============================================================================

from std.memory import ArcPointer

from clock import Clock
from sync import Condvar, SpinMutex

comptime STORE_CALLS: Int = 32
"""The most calls on the job tables that run at once."""

comptime STORE_CALL_WAIT_NS: UInt64 = 10_000_000_000
"""How long a call on the job tables waits for a place: 10 s."""


struct _GateCell(Movable):
    """What a gate and its places share."""

    var mutex: SpinMutex
    var taken: Int  # the places in use
    var freed: Condvar  # signalled each time a place is given back

    def __init__(out self):
        self.mutex = SpinMutex()
        self.taken = 0
        self.freed = Condvar()


struct Place(Movable):
    """One place of the gate: held while the call on the job tables runs,
    given back when it is dropped."""

    var _cell: ArcPointer[_GateCell]

    def __init__(out self, cell: ArcPointer[_GateCell]):
        self._cell = cell

    def held(self):
        """Marks the end of the call the place was held for: the place is
        kept at least until this call."""
        pass

    def __deinit__(deinit self):
        self._cell[].mutex.lock()
        self._cell[].taken -= 1
        self._cell[].mutex.unlock()
        self._cell[].freed.notify()


struct Gate(Copyable, Movable):
    """The places of the calls on the job tables, and how long a call waits
    for one. Copies share the places."""

    var _cell: ArcPointer[_GateCell]
    var size: Int
    """How many places there are."""
    var wait_ns: UInt64
    """How long a call waits for a place, in nanoseconds."""

    def __init__(out self, size: Int, wait_ns: UInt64):
        """A gate of `size` places whose calls wait `wait_ns` for one."""
        self._cell = ArcPointer[_GateCell](_GateCell())
        self.size = size
        self.wait_ns = wait_ns

    def in_use(self) -> Int:
        """How many places are held now."""
        self._cell[].mutex.lock()
        var taken = self._cell[].taken
        self._cell[].mutex.unlock()
        return taken

    def _try(self) -> Bool:
        """Takes a place if one is free."""
        self._cell[].mutex.lock()
        var got = self._cell[].taken < self.size
        if got:
            self._cell[].taken += 1
        self._cell[].mutex.unlock()
        return got

    def take[C: Clock](self, clock: C) -> Optional[Place]:
        """A place, waiting for one until `wait_ns` have passed on `clock`;
        none when the wait is up with every place held."""
        var now = clock.now_ns()
        var deadline = UInt64.MAX
        if self.wait_ns <= UInt64.MAX - now:
            deadline = now + self.wait_ns
        while True:
            if self._try():
                if self.in_use() < self.size:
                    # Another waiter may sleep on a signal this one took.
                    self._cell[].freed.notify()
                return Optional[Place](Place(self._cell))
            if not self._cell[].freed.wait_until(clock, deadline):
                return None
