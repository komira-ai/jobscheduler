# =============================================================================
# pool.mojo: a small pool of sessions, each with its statements prepared once.
#
# The port of `Pool`, `Pooled` and `PoolState` of
# crates/js-state/src/postgres/session.rs, with the counters of mod.rs
# (`txns`, `syncs`, `retries`) and `sent`, `reconnects`.
#
# The pool has a fixed number of slots, set when the store opens: at most `max`
# sessions exist at once (idle, on loan, or being connected). A caller that
# finds no idle session and no free slot waits for one to come back, for the
# configuration's checkout limit at most, and fails with `Fail.busy` past it,
# which says the store is busy, not broken. A slot whose connect failed is
# freed. Every wait is bounded: by the checkout limit, and in slices of
# `_SLICE_NS` so that no wake-up lost to the signal's coalescing can stall a
# waiter past the moment a session is idle.
#
# Differences from the Rust code:
# - The state is a komira `SpinMutex` and `Condvar` in a struct that the store
#   and every loan share behind an `ArcPointer`. komira's `Condvar` is a signal
#   (one flag, one waiter takes it) and not a condition variable on the
#   mutex: a waiter locks, finds nothing, unlocks and waits for the signal, and
#   looks again on each wake-up and at the end of each slice.
# - A loan (`Pooled`) goes back to the pool when it is destroyed. Rust reads
#   `Conn::is_closed`; here the session says whether its connection is closed.
# - The counters of the store live here, since a transaction held at its commit
#   (`Pending`) outlives no store but counts into it: `retries`, `reconnects`,
#   the transactions and syncs of `commit_stats`, and the statement messages
#   sent (`sent`: each session's own count is added when the session comes back
#   to the pool, so the count lags the statements of a session on loan).
# - Rust's `checkout_waits` tally (a lease-server metric) and the thread count
#   (`moved`, a tokio artefact) are not ported.
# =============================================================================

from std.builtin.swap import swap
from std.memory import ArcPointer

from clock import MonotonicClock
from sync import Condvar, SpinMutex

from .config import PostgresConfig
from .fail import Fail, duration_text
from .session import Session, connect

# The longest a waiter sleeps before it looks at the pool again.
comptime _SLICE_NS: UInt64 = 20_000_000


struct Pool(Movable):
    """At most `max` sessions; a caller past that waits for one to come back,
    for the checkout limit at most."""

    var _config: PostgresConfig
    var _max: Int
    var _wait_ns: UInt64
    # Guards every field below.
    var _lock: SpinMutex
    var _ready: Condvar
    var _idle: List[Session]
    # Sessions that exist: idle, checked out, or being connected.
    var _open: Int
    var _txns: UInt64
    var _syncs: UInt64
    var _retries: UInt64
    var _reconnects: UInt64
    var _sent: UInt64

    def __init__(out self, var config: PostgresConfig, var first: Session):
        self._max = config.max_connections()
        self._wait_ns = config.timeouts().checkout
        self._config = config^
        self._lock = SpinMutex()
        self._ready = Condvar()
        self._idle = List[Session]()
        self._open = 1
        self._txns = 0
        self._syncs = 0
        self._retries = 0
        self._reconnects = 0
        self._sent = first.conn.sent()
        first.reported = first.conn.sent()
        self._idle.append(first^)

    @staticmethod
    def open(config: PostgresConfig) raises Fail -> Pool:
        """Connects once, refusing a server that does not make commits durable
        and a schema outside what `config` supports. It creates nothing: the
        installer owns the schema."""
        var first = connect(config, True)
        return Pool(config.copy(), first^)

    def lend(mut self) raises Fail -> Session:
        """A session: an idle one, or a new connection while there are fewer
        than `max`, or else the first to come back within the checkout limit.
        Past it the call fails with `Fail.busy`."""
        var clock = MonotonicClock()
        var started = clock.now_ns()
        var deadline = started + self._wait_ns
        if deadline < started:
            deadline = UInt64.MAX
        while True:
            self._lock.lock()
            if len(self._idle) > 0:
                var session = self._idle.pop()
                self._lock.unlock()
                return session^
            if self._open < self._max:
                self._open += 1
                self._lock.unlock()
                try:
                    var session = connect(self._config, False)
                    self._count(session)
                    return session^
                except failure:
                    self._forget_one()
                    raise failure.copy()
            self._lock.unlock()
            var now = clock.now_ns()
            if now >= deadline:
                raise Fail.busy(
                    String("every one of the store's ")
                    + String(self._max)
                    + " connections stayed in use for "
                    + duration_text(self._wait_ns)
                )
            var until = deadline
            if until - now > _SLICE_NS:
                until = now + _SLICE_NS
            _ = self._ready.wait_until(clock, until)

    def discard_idle(mut self):
        """Drops every idle session. The sessions on loan are judged when they
        come back."""
        var taken = List[Session]()
        self._lock.lock()
        self._open -= len(self._idle)
        swap(taken, self._idle)
        self._lock.unlock()
        self._ready.notify()
        # `taken` goes here: its connections close.

    def give_back(mut self, var session: Session):
        """Takes a session back from a loan: idle again, or, when it is broken
        or its connection is closed, forgotten."""
        self._count(session)
        if session.broken or session.conn.closed():
            self._forget_one()
            return
        self._lock.lock()
        self._idle.append(session^)
        self._lock.unlock()
        self._ready.notify()

    def _forget_one(mut self):
        """A session is gone: its slot is free."""
        self._lock.lock()
        self._open -= 1
        self._lock.unlock()
        self._ready.notify()

    def _count(mut self, mut session: Session):
        """Adds the messages `session` has sent since it was last counted to
        the store's count of statements."""
        var sent = session.conn.sent()
        self._lock.lock()
        self._sent += sent - session.reported
        self._lock.unlock()
        session.reported = sent

    def note_commit(mut self, applied: Int, wrote: Bool):
        """A transaction committed: `applied` transactions of it, and one sync
        when it made anything durable."""
        self._lock.lock()
        self._txns += UInt64(applied)
        if wrote:
            self._syncs += 1
        self._lock.unlock()

    def note_retry(mut self):
        """A batch is run again after a serialization failure or a deadlock."""
        self._lock.lock()
        self._retries += 1
        self._lock.unlock()

    def note_reconnect(mut self):
        """A call is run again on a new connection."""
        self._lock.lock()
        self._reconnects += 1
        self._lock.unlock()

    def retries(mut self) -> UInt64:
        """How many times a call has been run again after the server rolled it
        back."""
        self._lock.lock()
        var out = self._retries
        self._lock.unlock()
        return out

    def reconnects(mut self) -> UInt64:
        """How many calls were run again on a new connection."""
        self._lock.lock()
        var out = self._reconnects
        self._lock.unlock()
        return out

    def sent(mut self) -> UInt64:
        """How many messages carrying statements the pool's connections have
        sent, the sessions on loan not counted until they come back."""
        self._lock.lock()
        var out = self._sent
        self._lock.unlock()
        return out

    def txns(mut self) -> UInt64:
        """The transactions committed."""
        self._lock.lock()
        var out = self._txns
        self._lock.unlock()
        return out

    def syncs(mut self) -> UInt64:
        """The commits that made something durable."""
        self._lock.lock()
        var out = self._syncs
        self._lock.unlock()
        return out


struct Pooled(Movable):
    """A session on loan from the pool; it goes back when the loan is
    destroyed, unless it is broken."""

    var _pool: ArcPointer[Pool]
    # Present for the whole loan.
    var session: Optional[Session]

    def __init__(out self, var pool: ArcPointer[Pool], var session: Session):
        self._pool = pool^
        self.session = Optional[Session](session^)

    def __deinit__(deinit self):
        if self.session:
            var session = self.session.take()
            ref pool = self._pool[]
            pool.give_back(session^)


def checkout(pool: ArcPointer[Pool]) raises Fail -> Pooled:
    """A session of `pool` on loan."""
    ref shared = pool[]
    var session = shared.lend()
    return Pooled(pool.copy(), session^)


def reconnect(pool: ArcPointer[Pool]) raises Fail -> Pooled:
    """A session on a new connection, for a call run again: the idle sessions
    are dropped first, since what ended one connection (a server restart, a
    failover, an administrator) most likely ended them all."""
    ref shared = pool[]
    shared.note_reconnect()
    shared.discard_idle()
    var session = shared.lend()
    return Pooled(pool.copy(), session^)
