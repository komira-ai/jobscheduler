# =============================================================================
# poller.mojo: the agent's side of the dispatch long poll: one poll and what
# its answer does (`Poller`), and the poller's loop (`serve`).
#
# The port of crates/js-agent/src/dispatch/poller.rs and dispatch/serve.rs.
# A poll posts the acknowledgements the poller holds to `DISPATCH_PATH` and
# reads the answer:
#
# - 200: the answer is decoded and checked as a whole (`DispatchReply.validate`);
#   one that fails is a failure, below. The acknowledgements sent are dropped
#   (a poll that was answered carried them). Each message that passes
#   `Dispatched.validate` becomes a job start or a job stop, and the valid ones
#   are handed to the worker in one delivery (`try_deliver_commands`); when the
#   worker took them, each message's acknowledgement goes into the next poll
#   and the poller polls again at once. A message that fails its check is
#   neither acted on nor acknowledged.
# - A worker with no room: the poller holds the messages (`Next.room`) and
#   posts no poll until the worker has taken an order, then hands them over and
#   polls at once with their acknowledgements. Messages for a worker that is
#   gone, or that ended while they were held, are dropped and not
#   acknowledged.
# - Anything else (a transport error, any status but 200, an answer that is
#   not usable): wait as the session does after a failure (`Backoff`: at least
#   the `Retry-After` the server gave, up to its bound), then poll again with
#   the same route and the same acknowledgements, so a poll whose answer was
#   lost is sent again whole.
#
# The acknowledgements are kept in the order of Rust's `BTreeSet`: by kind
# (start, stop, unknown), then by allocation id, each pair once.
#
# A poll's answer is not contact for the silence bound: only the answers to
# the hello and the heartbeat are.
# =============================================================================

from clock import Clock
from json import JsonValue

from js_wire import Command, DispatchAck, DispatchKind, DispatchPoll, DispatchReply, Dispatched
from js_wire.dispatch import DISPATCH_PATH

from .backoff import Backoff, Jitter
from .dispatch import Cell, Route
from .transport import HttpTransport, REQUEST_LIMIT_MS, Transport
from .worker import Handoff, WorkerHandle


comptime ROOM_WAIT_NS: UInt64 = 1_000_000_000
"""The longest the poller's thread waits for the worker's room before it looks
at the cell again (a close, a new welcome)."""


struct Next(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What to do after a poll: poll again at once, wait `wait_ms` then poll
    again, or wait until the worker has taken more orders than `seen`."""

    var _v: UInt8
    var wait_ms: UInt64
    var seen: UInt64

    def __init__(out self, *, _v: UInt8, wait_ms: UInt64, seen: UInt64):
        """The next step of the given parts."""
        self._v = _v
        self.wait_ms = wait_ms
        self.seen = seen

    @staticmethod
    def again() -> Next:
        """Poll again at once: the poll was answered."""
        return Next(_v=0, wait_ms=0, seen=0)

    @staticmethod
    def after(wait_ms: UInt64) -> Next:
        """Wait this long, then poll again: the poll failed."""
        return Next(_v=1, wait_ms=wait_ms, seen=0)

    @staticmethod
    def room(seen: UInt64) -> Next:
        """The worker had no room for the messages the poller holds: wait
        until it has taken more orders than `seen`."""
        return Next(_v=2, wait_ms=0, seen=seen)

    def is_again(self) -> Bool:
        """Whether the poller polls again at once."""
        return self._v == 0

    def is_after(self) -> Bool:
        """Whether the poller waits `wait_ms` first."""
        return self._v == 1

    def is_room(self) -> Bool:
        """Whether the poller waits for the worker's room first."""
        return self._v == 2

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v and self.wait_ms == other.wait_ms and self.seen == other.seen

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `again`, `after <ms> ms` or `room <seen>`."""
        if self._v == 0:
            writer.write("again")
        elif self._v == 1:
            writer.write("after ", self.wait_ms, " ms")
        else:
            writer.write("room ", self.seen)


@fieldwise_init
struct Counts(ImplicitlyCopyable, Copyable, Movable):
    """What the poller counts from its start."""

    # The answers whose messages the worker could not queue when they arrived.
    var undelivered: UInt64
    # The polls that failed.
    var failed: UInt64


struct _Held(Copyable, Movable):
    """The messages of an answer the worker had no room for."""

    var commands: List[Command]
    var acks: List[DispatchAck]
    var received_ms: UInt64
    var seen: UInt64

    def __init__(out self, var commands: List[Command], var acks: List[DispatchAck], received_ms: UInt64):
        self.commands = commands^
        self.acks = acks^
        self.received_ms = received_ms
        self.seen = 0


def _rank(kind: DispatchKind) -> Int:
    if kind == DispatchKind.Start:
        return 0
    if kind == DispatchKind.Stop:
        return 1
    return 2


def _before(a: DispatchAck, b: DispatchAck) -> Bool:
    """Whether `a` sorts before `b` as Rust's derived order does."""
    var ra = _rank(a.kind)
    var rb = _rank(b.kind)
    if ra != rb:
        return ra < rb
    return a.allocation_id < b.allocation_id


def _insert(mut acks: List[DispatchAck], ack: DispatchAck):
    """Adds `ack` in its sorted place, once."""
    var at = 0
    while at < len(acks) and _before(acks[at], ack):
        at += 1
    if at < len(acks) and acks[at] == ack:
        return
    acks.insert(at, ack.copy())


struct Poller[J: Jitter, C: Clock & Copyable](Movable):
    """The state that outlives a poll: the acknowledgements not yet answered,
    the messages the worker had no room for, the run of failures and the
    counts."""

    var _worker: WorkerHandle
    var _jitter: Self.J
    var _clock: Self.C
    var _backoff: Backoff
    var _acks: List[DispatchAck]
    var _held: Optional[_Held]
    var _counts: Counts
    var _lines: List[String]

    def __init__(out self, var worker: WorkerHandle, var jitter: Self.J, clock: Self.C):
        """A poller that hands what it is dispatched to `worker`, waits after
        a failure as `jitter` says, and stamps an answer's arrival on
        `clock`."""
        self._worker = worker^
        self._jitter = jitter^
        self._clock = clock.copy()
        self._backoff = Backoff()
        self._acks = List[DispatchAck]()
        self._held = None
        self._counts = Counts(0, 0)
        self._lines = List[String]()

    def _now_ms(self) -> UInt64:
        return self._clock.now_ns() // 1_000_000

    def poll[T: Transport](mut self, mut transport: T, route: Route) -> Next:
        """Polls once on `transport` for the session of `route`, and acts on
        the answer. While it holds messages the worker had no room for it
        first hands them over, and posts nothing while the worker still has
        no room."""
        var handed = self.hand_over()
        if handed:
            return handed.value()
        var poll = DispatchPoll(route.host_id.copy(), route.epoch, route.session.copy(), self._acks.copy())
        try:
            var answer = transport.post(String(DISPATCH_PATH), poll.encode())
            if answer.status != 200:
                return self._fail("it was answered " + String(answer.status), answer.retry_after_ms)
            return self._answered(answer.body.copy())
        except:
            return self._fail(String("it got no answer"), None)

    def hand_over(mut self) -> Optional[Next]:
        """Hands the messages held for the worker's room to the worker again.
        None when the poller holds none any more: none was held, the worker
        took them (their acknowledgements go into the next poll) or it has
        ended (they are dropped). `Next.room` while the worker still has no
        room."""
        if not self._held:
            return None
        var held = self._held.take()
        var count = len(held.acks)
        var received_ms = held.received_ms
        if self._worker.ended():
            self._lines.append("dispatch: the job worker ended: " + String(count) + " held message(s) dropped")
            return None
        if self._offer(held^) == Handoff.Taken:
            var now = self._now_ms()
            var after = now - received_ms if now > received_ms else 0
            self._lines.append(
                "dispatch: the job worker took "
                + String(count)
                + " held message(s) "
                + String(after)
                + " ms after they arrived"
            )
        return self._room()

    def failed(mut self, retry_after_ms: Optional[UInt64]) -> Next:
        """The wait after one more failure, at least `retry_after_ms`: no poll
        could be made."""
        return self._fail(String("no transport could be made"), retry_after_ms)

    def counts(self) -> Counts:
        """What the poller has counted so far."""
        return self._counts

    def take_lines(mut self) -> List[String]:
        """The lines the poller wants logged since the last call."""
        var lines = self._lines.copy()
        self._lines = List[String]()
        return lines^

    def _fail(mut self, what: String, retry_after_ms: Optional[UInt64]) -> Next:
        var wait = self._backoff.next(self._jitter, retry_after_ms)
        self._counts.failed += 1
        self._lines.append(
            "dispatch: a poll failed ("
            + what
            + "); the next in "
            + String(wait)
            + " ms (failed polls: "
            + String(self._counts.failed)
            + ")"
        )
        return Next.after(wait)

    def _answered(mut self, var body: Optional[JsonValue]) -> Next:
        var received_ms = self._now_ms()
        var reply = Optional[DispatchReply]()
        if body:
            try:
                reply = DispatchReply.from_json(body.value())
            except:
                pass
        if reply:
            try:
                reply.value().validate()
            except:
                reply = None
        if not reply:
            return self._fail(String("its answer was not a usable reply"), None)
        self._acks = List[DispatchAck]()
        self._backoff.reset()
        var commands = List[Command]()
        var acks = List[DispatchAck]()
        for message in reply.value().messages:
            try:
                message.validate()
            except:
                continue
            acks.append(message.ack())
            if message.start:
                commands.append(Command.job_start(message.start.value().copy()))
            else:
                commands.append(Command.job_stop(message.job_id.copy()))
        if len(commands) == 0:
            return Next.again()
        var count = len(acks)
        var handoff = self._offer(_Held(commands^, acks^, received_ms))
        if handoff == Handoff.Taken:
            return Next.again()
        var why = String("has no room for") if handoff == Handoff.Full else String("is gone: dropped")
        self._counts.undelivered += 1
        self._lines.append(
            "dispatch: the job worker "
            + why
            + " "
            + String(count)
            + " message(s) (undelivered answers: "
            + String(self._counts.undelivered)
            + ")"
        )
        return self._room().or_else(Next.again())

    def _offer(mut self, var held: _Held) -> Handoff:
        """Tries `held` on the worker: its acknowledgements go into the next
        poll when it took them, and it is kept when the worker had no room."""
        held.seen = self._worker.taken()
        var handoff = self._worker.try_deliver_commands(held.commands.copy())
        if handoff == Handoff.Taken:
            for ack in held.acks:
                _insert(self._acks, ack)
        elif handoff == Handoff.Full:
            self._held = held^
        return handoff

    def _room(self) -> Optional[Next]:
        if self._held:
            return Next.room(self._held.value().seen)
        return None


struct Dial(Copyable, Movable):
    """How the poller makes the transport of a poll: as the session's was
    made, so it reaches the server the same way and authenticates as the same
    host."""

    # The `--server` the session's transport was made for.
    var server: String
    # The host's certificate file.
    var host_cert: String
    # The host's key file.
    var host_key: String
    # The `--ca-cert`, when one was given.
    var ca_cert: Optional[String]
    # The limit of one request.
    var limit_ms: UInt64

    def __init__(
        out self,
        var server: String,
        var host_cert: String,
        var host_key: String,
        var ca_cert: Optional[String],
        limit_ms: UInt64 = REQUEST_LIMIT_MS,
    ):
        """The dial of the given flags."""
        self.server = server^
        self.host_cert = host_cert^
        self.host_key = host_key^
        self.ca_cert = ca_cert^
        self.limit_ms = limit_ms

    def open(self) raises -> HttpTransport:
        """A transport that authenticates as the session's does. Raises the
        refused flag; the text never holds a secret."""
        try:
            return HttpTransport.connect(self.server, self.host_cert, self.host_key, self.ca_cert, self.limit_ms)
        except e:
            raise Error(String(e))


def serve[J: Jitter, C: Clock & Copyable](cell: Cell, dial: Dial, var worker: WorkerHandle, var jitter: J, clock: C):
    """Polls for the sessions `cell` is given until it is closed, the answers
    handed to `worker`, and a wait after a failure as `jitter` says, on
    `clock`. The polls share one transport, as the session's heartbeats do; a
    new one is made only after a poll for which none could be made. Messages
    the worker had no room for are held and handed over when it makes room,
    before the next poll is posted. The poller's lines go to the cell."""
    var room = worker.clone()
    var poller = Poller[J, C](worker^, jitter^, clock)
    var kept = Optional[HttpTransport]()
    while True:
        var due = cell.wait_route(clock)
        if not due:
            return
        var next = poller.hand_over()
        if not next:
            if not kept:
                try:
                    kept = dial.open()
                except:
                    next = poller.failed(None)
            if kept:
                next = poller.poll(kept.value(), due.value().route)
        cell.note(poller.take_lines())
        var step = next.value()
        if step.is_after():
            _ = cell.pause(step.wait_ms * 1_000_000, due.value().generation, clock)
        elif step.is_room():
            _ = room.wait_room(step.seen, ROOM_WAIT_NS, clock)
