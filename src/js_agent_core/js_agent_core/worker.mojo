# =============================================================================
# worker.mojo: the lifecycle's own thread. It owns the `Lifecycle`, takes the
# session's orders from a bounded queue, takes one step after each batch, and
# publishes what a heartbeat reads. Nothing on it waits on the network: the
# session hands a reply over and returns at once, and reads the published
# snapshot without waiting for the lifecycle.
#
# The port of crates/js-agent/src/worker.rs and worker/delivery.rs:
#
# - The queue holds `QUEUE` orders. A delivery that finds it full is refused
#   at once (`Handoff.Full`); the session's next beat sends again, as Rust's
#   `try_send` does. A worker that has ended refuses with `Handoff.Gone`.
# - The thread takes the first order and every order waiting behind it, then
#   takes one step (`Lifecycle.step`), then publishes the snapshot and the log
#   lines, then answers every `settle` that was in the batch. With no order it
#   steps once per `step_every_ns` of the clock it is given.
# - A closed worker (the agent is draining) takes no start: each `JobStart` of
#   a reply is replaced with an unknown command and a line says so; stops,
#   verdicts and acknowledgements are still taken.
# - `stop_all` stops every job for the agent's own end (`host-stop`).
# - The whole node's readiness is asked with `ask_prepare`: an answer is given
#   only for the lease the published snapshot names, the question is queued at
#   most once at a time (recorded before its order is sent, and the record
#   dropped when the queue refuses it), and the answer is published for that
#   lease. A busy answer is not final: the next question is queued again. An
#   answer is dropped once the lifecycle no longer holds its lease (Rust's
#   `LeaseAnswers::follow`).
# - The log lines are kept up to `LINES_CAP`; past it they are counted, and
#   the count is the first line taken.
# - A `WorkerHandle` is the side of the worker that another thread holds: the
#   session's and the dispatch poller's (step J15). It delivers replies and
#   the poller's commands (`try_deliver_commands`, which applies them as
#   Rust's `apply_commands` does: a lease is not followed), closes the worker,
#   stops every job, and reads the snapshot and the lines, never waiting. It
#   counts the orders the thread has taken off the queue (`taken`), as they
#   leave it and before the lifecycle acts on them, with a signal then, and
#   `wait_room` waits until that count moves, so a caller whose delivery found
#   the queue full knows when to try again.
#
# Built on komira's `async_rt` (step K29): the thread is a `NamedThread`
# (`js-lifecycle`), the queue an `mpsc` channel with a timed receive on the
# given clock, and a `settle` waits on a `Condvar` the thread notifies after
# each batch.
#
# Differences from Rust: the log lines are kept for the caller to take (the
# agent's logger is the session's, step J15); the timeline marks and the
# telemetry published beside the snapshot arrive with their collectors. A
# `settle` that the thread never answers gives up after `HANG_GUARD_NS` of the
# machine's monotonic clock and returns false, so a broken worker fails a test
# rather than hanging it; no answer depends on that bound.
# =============================================================================

from std.memory import ArcPointer

from async_rt.channel.mpsc import MpscReceiver, MpscSender, channel
from async_rt.channel.spsc import TRY_RECV_CLOSED, TRY_RECV_OK, TRY_SEND_CLOSED, TRY_SEND_OK
from async_rt.runtime.named_thread import NamedThread, ThreadBody
from clock import Clock, MonotonicClock
from sync import Condvar, SpinMutex

from js_wire import Command, HeartbeatReply, HeldJob, Taint

from .checks import CheckHook
from .event import Event
from .exclusive import Quiet
from .lifecycle import Lifecycle
from .runtime import Runtime


comptime QUEUE: Int = 16
"""The orders the queue holds."""
comptime LINES_CAP: Int = 256
"""The log lines kept between two takes; past it they are counted."""
comptime HANG_GUARD_NS: UInt64 = 600_000_000_000
"""How long a `settle` waits on the machine's clock before it gives up."""
comptime THREAD_NAME: StaticString = "js-lifecycle"
"""The lifecycle thread's name."""


struct Handoff(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What became of a delivery: taken, refused because the queue is full, or
    refused because the worker ended."""

    var _v: UInt8

    comptime Taken = Handoff(_v=0)
    """The order is queued."""
    comptime Full = Handoff(_v=1)
    """The queue is full: the order is dropped and the caller sends again."""
    comptime Gone = Handoff(_v=2)
    """The worker ended."""

    def __init__(out self, *, _v: UInt8):
        """The handoff of the given byte."""
        self._v = _v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes `taken`, `full` or `gone`."""
        if self._v == 0:
            writer.write("taken")
        elif self._v == 1:
            writer.write("full")
        else:
            writer.write("gone")


struct Snapshot(Copyable, Movable):
    """What the lifecycle published after its last step: what a heartbeat
    reads."""

    # Every job a heartbeat lists.
    var jobs: List[HeldJob]
    # The stopped jobs the agent did not hold, until the server records them.
    var retired: List[String]
    # The taint a heartbeat reports.
    var taint: Optional[Taint]
    # Whether the host is tainted.
    var tainted: Bool
    # The whole-node lease the host is held for.
    var exclusive: Optional[String]
    # The runs a check blocked: their container and scratch are gone, and they
    # leave only when the taint clears.
    var blocked: List[String]

    def __init__(out self):
        """An empty snapshot."""
        self.jobs = List[HeldJob]()
        self.retired = List[String]()
        self.taint = None
        self.tainted = False
        self.exclusive = None
        self.blocked = List[String]()

    @staticmethod
    def of[R: Runtime, H: CheckHook, C: Clock](life: Lifecycle[R, H, C]) -> Self:
        """The snapshot of `life` as it is."""
        var snap = Self()
        snap.jobs = life.held_jobs()
        snap.retired = life.retired_jobs()
        snap.taint = life.pending_taint()
        snap.tainted = life.is_tainted()
        snap.exclusive = life.exclusive()
        snap.blocked = life.blocked()
        return snap^

    def is_empty(self) -> Bool:
        """Whether the agent holds nothing and owes nothing."""
        return len(self.jobs) == 0 and len(self.retired) == 0


comptime _REPLY: UInt8 = 0
comptime _SETTLE: UInt8 = 1
comptime _CLOSE: UInt8 = 2
comptime _STOP_ALL: UInt8 = 3
comptime _PREPARE: UInt8 = 4
comptime _COMMANDS: UInt8 = 5


struct Order(Movable):
    """One order for the lifecycle thread."""

    var kind: UInt8
    var reply: Optional[HeartbeatReply]
    var ticket: UInt64
    var lease: String

    def __init__(out self, kind: UInt8, var reply: Optional[HeartbeatReply], ticket: UInt64, var lease: String):
        """An order of the given parts."""
        self.kind = kind
        self.reply = reply^
        self.ticket = ticket
        self.lease = lease^


struct _Shared(Movable):
    """What the thread publishes and the handle reads, under one lock, and
    the signal of each batch."""

    var mutex: SpinMutex
    var signal: Condvar
    var snapshot: Snapshot
    var lines: List[String]
    var dropped: Int
    var settled: UInt64
    # The orders the thread has taken off its queue, counted as they leave it.
    var taken: UInt64
    var ended: Bool
    var asked: Optional[String]
    var answered_lease: Optional[String]
    var answer: Quiet

    def __init__(out self, var snapshot: Snapshot):
        self.mutex = SpinMutex()
        self.signal = Condvar()
        self.snapshot = snapshot^
        self.lines = List[String]()
        self.dropped = 0
        self.settled = 0
        self.taken = 0
        self.ended = False
        self.asked = None
        self.answered_lease = None
        self.answer = Quiet.busy()


def _say(mut cell: _Shared, var line: String):
    """Keeps `line` (the lock held), or counts it past the cap."""
    if len(cell.lines) >= LINES_CAP:
        cell.dropped += 1
    else:
        cell.lines.append(line^)


struct _Body[R: Runtime, H: CheckHook, C: Clock & Copyable](ThreadBody):
    """The lifecycle thread: its lifecycle, its end of the queue, and what it
    shares with the handle."""

    var life: Lifecycle[Self.R, Self.H, Self.C]
    var orders: MpscReceiver[Order]
    var shared: ArcPointer[_Shared]
    var clock: Self.C
    var step_every_ns: UInt64
    var closed: Bool
    # The lease of the last whole-node answer, and the answer.
    var quiet_lease: Optional[String]
    var quiet: Quiet

    def __init__(
        out self,
        var life: Lifecycle[Self.R, Self.H, Self.C],
        var orders: MpscReceiver[Order],
        shared: ArcPointer[_Shared],
        var clock: Self.C,
        step_every_ns: UInt64,
    ):
        self.life = life^
        self.orders = orders^
        self.shared = shared
        self.clock = clock^
        self.step_every_ns = step_every_ns
        self.closed = False
        self.quiet_lease = None
        self.quiet = Quiet.busy()

    def run(mut self) raises:
        """Takes orders until the queue is closed."""
        while True:
            var now = self.clock.now_ns()
            var deadline = now + self.step_every_ns if self.step_every_ns < UInt64.MAX - now else UInt64.MAX
            var first = self.orders.recv_until(self.clock, deadline)
            if first.status == TRY_RECV_CLOSED:
                break
            var batch = List[Order]()
            if first.status == TRY_RECV_OK:
                batch.append(first.take_value())
                while True:
                    var next = self.orders.try_recv()
                    if next.status != TRY_RECV_OK:
                        break
                    batch.append(next.take_value())
                self._count_taken(len(batch))
            self._take(batch^)
        ref cell = self.shared[]
        cell.mutex.lock()
        cell.ended = True
        cell.mutex.unlock()
        cell.signal.notify()

    def _count_taken(self, orders: Int):
        """Counts `orders` that left the queue, before the lifecycle acts on
        them, and gives the signal: a wait for room ends as soon as there is
        room."""
        ref cell = self.shared[]
        cell.mutex.lock()
        cell.taken += UInt64(orders)
        cell.mutex.unlock()
        cell.signal.notify()

    def _take(mut self, var batch: List[Order]):
        var events = List[Event]()
        var lines = List[String]()
        var ticket: UInt64 = 0
        var asked = List[String]()
        for i in range(len(batch)):
            ref order = batch[i]
            if order.kind == _REPLY or order.kind == _COMMANDS:
                var reply = order.reply.take()
                if self.closed:
                    reply = self._drained(reply^, lines)
                if order.kind == _REPLY:
                    events.extend(self.life.apply(reply))
                else:
                    events.extend(self.life.apply_commands(reply))
            elif order.kind == _SETTLE:
                ticket = max(ticket, order.ticket)
            elif order.kind == _CLOSE:
                self.closed = True
            elif order.kind == _STOP_ALL:
                events.extend(self.life.stop_for_host())
            else:
                self.quiet = self.life.prepare(order.lease, events)
                self.quiet_lease = order.lease.copy()
                asked.append(order.lease.copy())
        events.extend(self.life.step())
        var held = self.life.exclusive()
        if self.quiet_lease and (not held or held.value() != self.quiet_lease.value()):
            self.quiet_lease = None
        var snap = Snapshot.of(self.life)
        ref cell = self.shared[]
        cell.mutex.lock()
        cell.snapshot = snap^
        for line in lines:
            _say(cell, line.copy())
        for event in events:
            _say(cell, event.describe())
        cell.answered_lease = self.quiet_lease.copy()
        cell.answer = self.quiet.copy()
        for lease in asked:
            if cell.asked and cell.asked.value() == lease:
                cell.asked = None
        if ticket > cell.settled:
            cell.settled = ticket
        cell.mutex.unlock()
        cell.signal.notify()

    def _drained(self, var reply: HeartbeatReply, mut lines: List[String]) -> HeartbeatReply:
        """The reply with each start replaced by an unknown command, which the
        lifecycle skips; a line says so for each."""
        for i in range(len(reply.commands)):
            if reply.commands[i].is_job_start():
                var id = reply.commands[i].start.value().job_id.copy()
                lines.append("draining: the start of job " + id + " is not taken")
                reply.commands[i] = Command.unknown()
        return reply^


struct WorkerHandle(Movable):
    """A side of the lifecycle thread that delivers and reads without waiting:
    the session's and the dispatch poller's, each on its own thread. Every
    handle of one worker shares its queue and what it publishes."""

    var _orders: MpscSender[Order]
    var _shared: ArcPointer[_Shared]

    def __init__(out self, var orders: MpscSender[Order], shared: ArcPointer[_Shared]):
        """A handle of the given queue and published state."""
        self._orders = orders^
        self._shared = shared

    def clone(self) -> WorkerHandle:
        """Another handle of the same worker."""
        return WorkerHandle(self._orders.clone(), self._shared)

    def _send(mut self, var order: Order) -> Handoff:
        if self.ended():
            return Handoff.Gone
        var status = self._orders.try_send(order^)
        if status == TRY_SEND_OK:
            return Handoff.Taken
        if status == TRY_SEND_CLOSED:
            return Handoff.Gone
        return Handoff.Full

    def try_deliver(mut self, var reply: HeartbeatReply) -> Handoff:
        """Hands a heartbeat reply to the lifecycle without waiting."""
        return self._send(Order(_REPLY, reply^, 0, String()))

    def try_deliver_commands(mut self, var commands: List[Command]) -> Handoff:
        """Hands the commands of a dispatch poll's answer to the lifecycle
        without waiting: they are acted on as a heartbeat reply's are, and the
        whole-node lease and the acknowledgements stay as the last heartbeat's
        reply left them."""
        return self._send(Order(_COMMANDS, HeartbeatReply(commands=commands^), 0, String()))

    def close(mut self) -> Bool:
        """Takes no start from now on (the agent is draining): the order waits
        for room in the queue. False when the worker ended."""
        return self._send_waiting(_CLOSE, 0)

    def stop_all(mut self) -> Bool:
        """Stops every job for the agent's own end: the order waits for room
        in the queue. False when the worker ended."""
        return self._send_waiting(_STOP_ALL, 0)

    def _send_waiting(mut self, kind: UInt8, ticket: UInt64) -> Bool:
        """Queues an order without a reply, waiting for room after each batch;
        false when the worker ended or the hang guard passed."""
        var `guard` = MonotonicClock()
        var deadline = `guard`.now_ns() + HANG_GUARD_NS
        while True:
            var handoff = self._send(Order(kind, None, ticket, String()))
            if handoff == Handoff.Taken:
                return True
            if handoff == Handoff.Gone or not self._wait(`guard`, deadline):
                return False

    def _wait[C: Clock](self, clock: C, deadline: UInt64) -> Bool:
        """Waits for the next batch's signal; false past `deadline` on
        `clock`."""
        return self._shared[].signal.wait_until(clock, deadline)

    def snapshot(self) -> Snapshot:
        """What the lifecycle published after its last step."""
        ref cell = self._shared[]
        cell.mutex.lock()
        var snap = cell.snapshot.copy()
        cell.mutex.unlock()
        return snap^

    def take_lines(self) -> List[String]:
        """The log lines since the last take; when some were dropped, the
        first line counts them."""
        ref cell = self._shared[]
        cell.mutex.lock()
        var lines = List[String]()
        if cell.dropped > 0:
            lines.append(String(cell.dropped) + " log line(s) were dropped")
        lines.extend(cell.lines.copy())
        cell.lines = List[String]()
        cell.dropped = 0
        cell.mutex.unlock()
        return lines^

    def ended(self) -> Bool:
        """Whether the lifecycle thread ended."""
        ref cell = self._shared[]
        cell.mutex.lock()
        var ended = cell.ended
        cell.mutex.unlock()
        return ended

    def taken(self) -> UInt64:
        """How many orders the lifecycle has taken from its queue so far. Read
        it before a delivery, and give it to `wait_room` when the delivery
        found the queue full."""
        ref cell = self._shared[]
        cell.mutex.lock()
        var taken = cell.taken
        cell.mutex.unlock()
        return taken

    def wait_room[C: Clock](self, seen: UInt64, limit_ns: UInt64, clock: C) -> Bool:
        """Waits until the lifecycle has taken more orders than `seen`, and so
        made room, or has ended; at most `limit_ns` on `clock`, a bound for the
        caller to look at its own state again. True when the wait ended on
        room or the end.

        The look at the count and the wait on the signal are not one step,
        and no signal is lost between them: komira's `Condvar` keeps a signal
        given while nobody waits, and the next wait takes it at once. The kept
        signal is one for every waiter on the worker's signal: this wait,
        `close` and `stop_all` waiting for room, and `settle`. When one of
        them takes it first, this wait ends at the next batch or at its limit.
        `close` and `stop_all` send their order once they wake, so a batch
        follows; `settle` sends nothing more, but only the tests settle, and
        none of them while a wait for room is under way. The other way round,
        when this wait takes the signal a `close` or `stop_all` waited for,
        that one waits for the next batch: the poller that called this wait
        hands its held messages over next, and that batch gives it."""
        var now = clock.now_ns()
        var deadline = now + limit_ns if limit_ns < UInt64.MAX - now else UInt64.MAX
        while True:
            if self.taken() != seen or self.ended():
                return True
            if not self._wait(clock, deadline):
                return self.taken() != seen or self.ended()


struct Worker[R: Runtime, H: CheckHook, C: Clock & Copyable](Movable):
    """The owner of the lifecycle thread: it starts and joins it, and hands
    out `WorkerHandle`s for the session and the dispatch poller."""

    var _handle: WorkerHandle
    var _thread: Optional[NamedThread[_Body[Self.R, Self.H, Self.C]]]
    var _tickets: UInt64

    def __init__(
        out self,
        var orders: MpscSender[Order],
        shared: ArcPointer[_Shared],
        var thread: NamedThread[_Body[Self.R, Self.H, Self.C]],
    ):
        self._handle = WorkerHandle(orders^, shared)
        self._thread = thread^
        self._tickets = 0

    @staticmethod
    def start(var life: Lifecycle[Self.R, Self.H, Self.C], clock: Self.C, step_every_ns: UInt64) raises -> Self:
        """Starts the lifecycle thread over `life`, stepping once per
        `step_every_ns` of `clock` when no order comes (`UInt64.MAX`: only
        after orders). The snapshot of `life` is published before it returns."""
        var shared = ArcPointer[_Shared](_Shared(Snapshot.of(life)))
        var pair = channel[Order](UInt(QUEUE))
        var sender = pair.take_sender()
        var receiver = pair.take_receiver()
        var body = _Body[Self.R, Self.H, Self.C](life^, receiver^, shared, clock.copy(), step_every_ns)
        var thread = NamedThread[_Body[Self.R, Self.H, Self.C]](String(THREAD_NAME), body^)
        return Self(sender^, shared, thread^)

    def handle(self) -> WorkerHandle:
        """A handle of this worker for another thread."""
        return self._handle.clone()

    def try_deliver(mut self, var reply: HeartbeatReply) -> Handoff:
        """Hands a heartbeat reply to the lifecycle without waiting."""
        return self._handle.try_deliver(reply^)

    def close(mut self) -> Bool:
        """Takes no start from now on (see `WorkerHandle.close`)."""
        return self._handle.close()

    def stop_all(mut self) -> Bool:
        """Stops every job for the agent's own end (see
        `WorkerHandle.stop_all`)."""
        return self._handle.stop_all()

    def ask_prepare(mut self, lease: String) -> Quiet:
        """Whether the host is quiet for its whole-node lease `lease`, without
        waiting: busy for a lease the snapshot does not name, the published
        answer for this lease once it is final (not busy), and busy while the
        question is queued; a question with no final answer is queued again."""
        ref cell = self._handle._shared[]
        cell.mutex.lock()
        var held = cell.snapshot.exclusive.copy()
        var answer = Optional[Quiet]()
        if cell.answered_lease and cell.answered_lease.value() == lease and not cell.answer.is_busy():
            answer = cell.answer.copy()
        var queued = Bool(cell.asked) and cell.asked.value() == lease
        var ask = Bool(held) and held.value() == lease and not answer and not queued
        # The question is recorded before its order is sent: the thread can
        # take the order and clear the record before `_send` returns.
        if ask:
            cell.asked = lease.copy()
        cell.mutex.unlock()
        if not held or held.value() != lease:
            return Quiet.busy()
        if answer:
            return answer.value().copy()
        if ask and self._handle._send(Order(_PREPARE, None, 0, lease.copy())) != Handoff.Taken:
            cell.mutex.lock()
            cell.asked = None
            cell.mutex.unlock()
        return Quiet.busy()

    def snapshot(self) -> Snapshot:
        """What the lifecycle published after its last step."""
        return self._handle.snapshot()

    def take_lines(self) -> List[String]:
        """The log lines since the last take (see `WorkerHandle.take_lines`)."""
        return self._handle.take_lines()

    def ended(self) -> Bool:
        """Whether the lifecycle thread ended."""
        return self._handle.ended()

    def settle(mut self) -> Bool:
        """Waits until every order delivered before it is taken and a step ran
        after them; false when the worker ended."""
        self._tickets += 1
        var ticket = self._tickets
        if not self._handle._send_waiting(_SETTLE, ticket):
            return False
        var `guard` = MonotonicClock()
        var deadline = `guard`.now_ns() + HANG_GUARD_NS
        while True:
            ref cell = self._handle._shared[]
            cell.mutex.lock()
            var done = cell.settled >= ticket
            var ended = cell.ended
            cell.mutex.unlock()
            if done:
                return True
            if ended or not self._handle._wait(`guard`, deadline):
                return False

    def shutdown(mut self) raises:
        """Closes the queue and joins the thread; the jobs keep running."""
        self._handle._orders.close()
        if self._thread:
            var thread = self._thread.take()
            _ = thread.join()
