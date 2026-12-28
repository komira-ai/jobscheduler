# =============================================================================
# notifier.mojo: the dedupe and a bounded queue between the passes and the
# sink, so a sink that refuses or hangs never delays the caller's pass.
#
# The port of crates/js-alert/src/notifier.rs. What differs from the Rust
# crate: the Rust `Notifier` starts a detached thread that lives for the
# process. komira has no detached thread (`fork_join` joins before it
# returns), so the library starts none: `Notifier` is the dedupe plus the
# queue, and the CALLER runs the delivery, either on its own thread
# (`deliver_one`, `deliver_all`: a program that ticks by hand, a test) or on a
# thread of a `fork_join` duet (`run_delivery`, ended by `close`). The sink is
# an argument of the delivery, not of the notifier. A pass never waits on the
# sink: `observe` only touches the queue, under a short lock. A sink that
# panics is not modelled (Mojo has no `catch_unwind`): a sink fails by raising
# `SinkError`, which is the refusal.
#
# `Notifier` is a handle: a copy shares the state, so a `ForkJoinBody` holds a
# handle and each thread makes its own copy. Waiting does not depend on time
# passing: a waiter re-reads its condition at least once per `_RECHECK_NS`, so
# a wake-up that was lost costs one interval at most.
# =============================================================================

from std.memory import ArcPointer

from clock import MonotonicClock
from js_types import TextMap
from sync import Condvar, SpinMutex

from .said import Said
from .sink import Alert, AlertSink, SinkError

# The longest a waiter sleeps before it reads its condition again.
comptime _RECHECK_NS: UInt64 = 1_000_000


struct _Answer(Copyable, Movable):
    """How a send went: `taken` is whether the sink took the alert."""

    var key: String
    var taken: Bool

    def __init__(out self, key: String, taken: Bool):
        self.key = key.copy()
        self.taken = taken


struct _State(Movable):
    """What the handles of one notifier share, under `mutex`."""

    var mutex: SpinMutex
    # Signalled when an alert is queued or the notifier is closed.
    var work: Condvar
    # Signalled when an answer is given.
    var idle: Condvar
    var said: Said
    var waiting: List[Alert]
    var pending: Int
    var answers: List[_Answer]
    var dropped: Int
    var closed: Bool
    var capacity: Int

    def __init__(out self, repeat_after_ns: UInt64, capacity: Int):
        self.mutex = SpinMutex()
        self.work = Condvar()
        self.idle = Condvar()
        self.said = Said(repeat_after_ns)
        self.waiting = List[Alert]()
        self.pending = 0
        self.answers = List[_Answer]()
        self.dropped = 0
        self.closed = False
        self.capacity = capacity if capacity > 1 else 1


struct Notifier(Copyable, Movable):
    """The dedupe (`Said`) and a bounded queue. `observe` reads the answers of
    the sends so far, asks the dedupe what is due and queues it, dropping the
    oldest waiting alert when the queue is full; the caller delivers what is
    queued with `deliver_one`, `deliver_all` or `run_delivery`. A copy is a
    handle on the same state."""

    var _state: ArcPointer[_State]

    def __init__(out self, repeat_after_ns: UInt64, capacity: Int):
        """A notifier that says a held alert again after `repeat_after_ns`
        and queues at most `capacity` alerts (a capacity below 1 reads as 1)."""
        self._state = ArcPointer[_State](_State(repeat_after_ns, capacity))

    def __init__(out self, *, copy: Self):
        """A handle on the same state."""
        self._state = copy._state

    def observe(mut self, now: UInt64, found: TextMap):
        """One pass at `now` over what holds (key to text). First the answers
        of the sends since the last pass are read (a delivery as delivered at
        `now`, a refusal or a drop as refused at `now`); then the alerts that
        are due are queued. A full queue drops its oldest waiting alert, counts
        it and answers it as refused. It never waits on the sink."""
        ref state = self._state[]
        state.mutex.lock()
        var answers = state.answers.copy()
        state.answers.clear()
        for ref answer in answers:
            if answer.taken:
                state.said.delivered(answer.key, now)
            else:
                state.said.refused(answer.key, now)
        var due = state.said.consider(now, found)
        for ref alert in due:
            if len(state.waiting) >= state.capacity:
                var old = state.waiting.pop(0)
                state.dropped += 1
                state.answers.append(_Answer(old.key, False))
                state.pending -= 1
            state.waiting.append(alert.copy())
            state.pending += 1
        state.mutex.unlock()
        state.work.notify()

    def deliver_one[K: AlertSink](mut self, mut sink: K) -> Bool:
        """Sends the oldest waiting alert through `sink` and records the
        answer (a `SinkError` is a refusal). Returns False when nothing was
        waiting."""
        ref state = self._state[]
        state.mutex.lock()
        if len(state.waiting) == 0:
            state.mutex.unlock()
            return False
        var alert = state.waiting.pop(0)
        state.mutex.unlock()
        var taken = True
        try:
            sink.send(alert)
        except _:
            taken = False
        state.mutex.lock()
        state.answers.append(_Answer(alert.key, taken))
        state.pending -= 1
        state.mutex.unlock()
        state.idle.notify()
        return True

    def deliver_all[K: AlertSink](mut self, mut sink: K) -> Int:
        """Calls `deliver_one` until nothing is waiting; returns how many
        alerts were sent."""
        var count = 0
        while self.deliver_one(sink):
            count += 1
        return count

    def run_delivery[K: AlertSink](mut self, mut sink: K):
        """The delivery loop, for a thread of its own: sends what is queued,
        waits for more, and returns once the notifier is closed and the queue
        is empty."""
        ref state = self._state[]
        var clock = MonotonicClock()
        while True:
            if self.deliver_one(sink):
                continue
            state.mutex.lock()
            var done = state.closed and len(state.waiting) == 0
            state.mutex.unlock()
            if done:
                return
            _ = state.work.wait_until(clock, clock.now_ns() + _RECHECK_NS)

    def close(mut self):
        """Ends `run_delivery` once it has sent what is queued."""
        ref state = self._state[]
        state.mutex.lock()
        state.closed = True
        state.mutex.unlock()
        state.work.notify()

    def wait_idle(self):
        """Returns when everything queued has been answered by the sink. For a
        program about to exit and for tests; a caller on a tick never calls
        it. Something must be delivering, on another thread."""
        ref state = self._state[]
        var clock = MonotonicClock()
        while True:
            state.mutex.lock()
            var pending = state.pending
            state.mutex.unlock()
            if pending == 0:
                return
            _ = state.idle.wait_until(clock, clock.now_ns() + _RECHECK_NS)

    def pending(self) -> Int:
        """How many alerts are queued or being sent."""
        ref state = self._state[]
        state.mutex.lock()
        var pending = state.pending
        state.mutex.unlock()
        return pending

    def dropped(self) -> Int:
        """How many alerts the full queue has dropped."""
        ref state = self._state[]
        state.mutex.lock()
        var dropped = state.dropped
        state.mutex.unlock()
        return dropped
