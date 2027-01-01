# =============================================================================
# js_server/poller.mojo -- the placement poller: the pass over the queued jobs
# each time it is poked
# =============================================================================
#
# The port of crates/js-lease-server/src/poller.rs: `BEAT_PASS_GAP`, `Poller`
# (`poke`, `poke_after_beat`, `answer_owed`, `take_poke`, `beat_wait`), `run`,
# `run_put_off`, `place`, `poked_pass` and `poll`, with the part of
# crates/js-lease-server/src/ticker.rs and server_tasks.rs that stops the
# poller between two passes (`Polling`'s stop signal).
#
# The poller is the only place an event asks for placement: a submit commits
# its job as queued and pokes it (`Poller.poke`), a notice of another server's
# commit to the queue pokes it the same way, and a heartbeat of a host that
# lists its jobs pokes it after the listing's commit (`Poller.poke_after_beat`).
# Either poke brings the same pass (`Placing.place_jobs_if_changed`): skipped
# when nothing it depends on changed since the last pass that ran.
#
# The passes heartbeats bring are spaced: one begins at least `BEAT_PASS_GAP_MS`
# after the last one began, on the server's clock. A heartbeat's poke that
# comes sooner is answered when the gap is over (`run` says how long that is;
# `PollerLoop` waits for it, or for the next poke, whichever comes first), so
# the beats of a busy fleet bring at most one pass a gap. A pass that begins
# before the wait is over, a submit's or the tick's, reads what those beats
# committed and answers the put-off pass (`Poller.answer_owed`), which then
# does not run. A submit's poke is not spaced: its pass runs at once, and
# answers every poke it found.
#
# A poke is one permit: pokes that arrive while a pass runs, or before the
# poller first waits, are kept as one, so one more pass follows the last poke,
# and it reads every commit made before it.
#
# The pass runs one at a time on the server's Pass lane (`PASS_LANE`, one
# thread): `PassWork` is the part of a pass that runs there, `place_on_lane`
# queues it and waits for it, and then writes the taints the pass returned
# (`Placing.keep_taints`) outside the lane, before the poller waits again.
#
# Differences from the Rust code:
# - Rust's poller is an async task that waits on `tokio::sync::Notify` and a
#   tokio sleep inside `select!`. Mojo has no such wait, so the select is a
#   state machine, `PollerLoop`, whose `turn` takes the same three branches in
#   the same order (stop, then a poke, then the put-off pass's wait over) and
#   answers which it took; `poll` is the blocking driver that takes turns on
#   the calling thread and parks on the poller's `Condvar` when a turn is
#   `Turn.IDLE`. Stop is heeded only between turns, as in Rust, where it is
#   heeded only between passes.
# - Rust measures the put-off wait on tokio's clock and the gap on the server's
#   clock (`Agents.clock`); here both are read from `Placing.now_ms`, the
#   server's clock. A put-off pass still runs once its wait is over whatever
#   `beat_wait` would say: `run_put_off` does not ask it again.
# - Times are `UInt64` milliseconds (`Timestamp::millis`, `Duration` of whole
#   milliseconds). `Placing` is a trait the server's agents implement: Rust
#   passes `&Arc<Agents>`. `place_jobs_if_changed` returns the tainted hosts
#   and does not raise (Rust logs the failures it meets).
# - `poked_pass` (cfg(test) or the in-process feature in Rust) is public here:
#   it is the synchronous turn a caller that has no task runs after each
#   request. Rust's test helper `pass` (wait for a poke, then `run`) is the
#   tests' own.
# - A pass queued on a full Pass lane is refused: `place_on_lane` answers
#   False and the poke is put back, so the pass is not lost.
# =============================================================================

from std.memory import ArcPointer

from async_rt.runtime.fixed_lane import FixedLane
from async_rt.runtime.io_lane import IoWork
from atomic_alias import AtomicI32
from clock import Clock
from js_types import HostId, JobId
from sync import Condvar, SpinMutex

comptime BEAT_PASS_GAP_MS: UInt64 = 250
"""The least time, in milliseconds, from the start of one pass a heartbeat's
poke brings to the start of the next."""

comptime _NS_PER_MS: UInt64 = 1_000_000


@fieldwise_init
struct Tainted(Copyable, Movable):
    """A host a host job tainted, and the job."""

    var host: HostId
    """The host."""
    var job: JobId
    """The host job that tainted it."""


trait Placing(Copyable, Movable, Deinitable):
    """What the server's agents give the poller: the clock, the pass over the
    queued jobs, and the write of the taints its host jobs left."""

    def now_ms(self) -> UInt64:
        """The server's clock, in milliseconds."""
        ...

    def place_jobs_if_changed(self) -> List[Tainted]:
        """The pass over the queued jobs, skipped when nothing it depends on
        changed since the last pass that ran: blocking, and run on the Pass
        lane. Answers the hosts its host jobs tainted; none from a server that
        drains, which runs no pass."""
        ...

    def keep_taints(self, hosts: List[Tainted]):
        """Writes the bindings of the hosts a pass tainted. Nothing for no
        hosts."""
        ...


struct _PollerCell(Movable):
    """What a poller and its callers share."""

    var poked: AtomicI32  # 1: a poke the poller has not taken yet (one permit)
    var submitted: AtomicI32  # 1: a poke the poller has not answered is a submit's
    var owed: AtomicI32  # 1: a heartbeat's pass was put off, and no pass began since
    var stopped: AtomicI32  # 1 once the poller was told to stop
    var lock: SpinMutex  # guards beat_set and beat_ms
    var beat_set: Bool  # a pass a heartbeat brought has begun
    var beat_ms: UInt64  # when the last such pass began, on the server's clock
    var wake: Condvar  # given by each poke and by stop; the driver parks on it

    def __init__(out self):
        self.poked = AtomicI32(Int32(0))
        self.submitted = AtomicI32(Int32(0))
        self.owed = AtomicI32(Int32(0))
        self.stopped = AtomicI32(Int32(0))
        self.lock = SpinMutex()
        self.beat_set = False
        self.beat_ms = 0
        self.wake = Condvar()


def _swap(mut flag: AtomicI32, value: Int32) -> Int32:
    """Stores `value` in `flag` and answers what it held."""
    while True:
        var seen = flag.load()
        var expected = seen
        if flag.compare_exchange(expected, value):
            return seen


struct Poller(Copyable, Movable):
    """The wake signal of the placement poller. Copies share one signal: the
    routes, the listener and the poller's own turns hold copies."""

    var _cell: ArcPointer[_PollerCell]

    def __init__(out self):
        self._cell = ArcPointer[_PollerCell](_PollerCell())

    def poke(self):
        """Asks the poller for a pass over the queued jobs at once, as a
        submit does. Returns at once: the pass runs on a turn of the
        poller."""
        self._cell[].submitted.store(Int32(1))
        self._cell[].poked.store(Int32(1))
        self._cell[].wake.notify()

    def poke_after_beat(self):
        """Asks the poller for a pass over the queued jobs, as a heartbeat
        does: it runs once `BEAT_PASS_GAP_MS` has passed since the last pass a
        heartbeat brought began. Returns at once."""
        self._cell[].poked.store(Int32(1))
        self._cell[].wake.notify()

    def answer_owed(self):
        """Answers the heartbeat's pass put off before now, if one was: a pass
        that begins now, the tick's or the poller's, reads every commit the
        beats that poked it made, so the put-off pass is not run after it."""
        self._cell[].owed.store(Int32(0))

    def is_owed(self) -> Bool:
        """Whether a heartbeat's pass was put off and no pass has begun
        since."""
        return self._cell[].owed.load() != 0

    def take_poke(self) -> Bool:
        """Whether a poke is waiting, taking it if so: what the poller's next
        wait would see at once."""
        return _swap(self._cell[].poked, Int32(0)) != 0

    def beat_wait(self, now_ms: UInt64) -> Optional[UInt64]:
        """How long, in milliseconds, a pass a heartbeat's poke brings waits
        at `now_ms`: none when `BEAT_PASS_GAP_MS` has passed since the last
        one began (or none did), and `now_ms` is kept as this one's start."""
        self._cell[].lock.lock()
        var due = UInt64(0)
        if self._cell[].beat_set:
            due = self._cell[].beat_ms + BEAT_PASS_GAP_MS
            if due < self._cell[].beat_ms:
                due = UInt64.MAX
        var wait = UInt64(0)
        if due > now_ms:
            wait = due - now_ms
        if wait == 0:
            self._cell[].beat_set = True
            self._cell[].beat_ms = now_ms
            self._cell[].lock.unlock()
            return None
        self._cell[].lock.unlock()
        return Optional[UInt64](wait)

    def beat_pass_started(self) -> Optional[UInt64]:
        """When the last pass a heartbeat's poke brought began, on the
        server's clock; none when none did."""
        self._cell[].lock.lock()
        var out = Optional[UInt64]()
        if self._cell[].beat_set:
            out = Optional[UInt64](self._cell[].beat_ms)
        self._cell[].lock.unlock()
        return out

    def stop(self):
        """Tells the poller to stop: it heeds the signal between two passes,
        so a pass under way ends first."""
        self._cell[].stopped.store(Int32(1))
        self._cell[].wake.notify()

    def is_stopped(self) -> Bool:
        """Whether the poller was told to stop."""
        return self._cell[].stopped.load() != 0

    def _begin_beat_pass(self, now_ms: UInt64):
        """Keeps `now_ms` as the start of the last pass a heartbeat brought."""
        self._cell[].lock.lock()
        self._cell[].beat_set = True
        self._cell[].beat_ms = now_ms
        self._cell[].lock.unlock()

    def _take_submitted(self) -> Bool:
        """Whether a poke the poller has not answered was a submit's, clearing
        the mark."""
        return _swap(self._cell[].submitted, Int32(0)) != 0

    def _clear_submitted(self):
        self._cell[].submitted.store(Int32(0))

    def _repoke(self):
        """Puts a poke back that no pass answered."""
        self._cell[].poked.store(Int32(1))

    def _set_owed(self):
        self._cell[].owed.store(Int32(1))

    def _park(self, deadline_ns: UInt64, clock: Some[Clock]):
        """Waits for a signal of a poke or of stop, or until `clock` reaches
        `deadline_ns`."""
        _ = self._cell[].wake.wait_until(clock, deadline_ns)


def place[A: Placing](poller: Poller, agents: A):
    """The pass over the queued jobs, then the taints of the hosts its host
    jobs were placed on. It answers the heartbeat's pass put off before it."""
    poller.answer_owed()
    var tainted = agents.place_jobs_if_changed()
    agents.keep_taints(tainted)


def run[A: Placing](poller: Poller, agents: A) -> Optional[UInt64]:
    """The poller's answer to a poke: the pass over the queued jobs, then the
    taints; none then. When no poke it answers was a submit's and
    `BEAT_PASS_GAP_MS` has not passed since the last pass a heartbeat brought
    began, no pass runs, and the answer is how many milliseconds until it has:
    `PollerLoop` runs `run_put_off` then, unless a poke comes first."""
    # Taken after the wake: a submit's poke that comes after this read brings a
    # permit of its own, so its pass follows this one.
    var submitted = poller._take_submitted()
    if not submitted:
        var wait = poller.beat_wait(agents.now_ms())
        if wait:
            poller._set_owed()
            return wait
    place(poller, agents)
    return None


def run_put_off[A: Placing](poller: Poller, agents: A):
    """The pass a heartbeat's poke brought that `run` put off, once its wait is
    over: it runs whatever the clock reads, and begins the next gap; nothing
    when a pass began since the poke (`Poller.answer_owed`), such as the
    tick's."""
    if not poller.is_owed():
        return
    poller._begin_beat_pass(agents.now_ms())
    place(poller, agents)


def poked_pass[A: Placing](poller: Poller, agents: A) -> Bool:
    """The poller's turn when a poke is waiting: takes it and runs the pass
    over the queued jobs, whichever poke it was and not spaced, and says
    whether it did; nothing when no poke is waiting. What a caller with no
    task of its own runs after each request."""
    var poked = poller.take_poke()
    if poked:
        poller._clear_submitted()
        place(poller, agents)
    return poked


@fieldwise_init
struct Turn(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """What one turn of the poller did."""

    var _v: UInt8
    comptime STOPPED = Turn(_v=0)
    """The poller was told to stop, and a turn returned without a pass."""
    comptime RAN = Turn(_v=1)
    """A poke was taken and `run` answered it."""
    comptime RAN_PUT_OFF = Turn(_v=2)
    """The wait of a put-off pass was over and `run_put_off` answered it."""
    comptime IDLE = Turn(_v=3)
    """Nothing to do: the driver waits for a poke, a stop or the deadline."""

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the name of the turn."""
        if self._v == 0:
            writer.write("stopped")
        elif self._v == 1:
            writer.write("ran")
        elif self._v == 2:
            writer.write("ran-put-off")
        else:
            writer.write("idle")


struct PollerLoop(Movable):
    """The poller's select loop, one turn at a time: the pass a heartbeat's
    poke put off, and when its wait is over."""

    var _due_ms: Optional[UInt64]

    def __init__(out self):
        self._due_ms = Optional[UInt64]()

    def put_off_until(self) -> Optional[UInt64]:
        """When, on the server's clock in milliseconds, the put-off pass's wait
        is over; none when nothing is put off."""
        return self._due_ms.copy()

    def turn[A: Placing](mut self, poller: Poller, agents: A) -> Turn:
        """One turn, taking the first of these that holds: the poller was told
        to stop (heeded here only, between passes); a poke is waiting (`run`
        answers it, and what it put off replaces what was put off before); the
        put-off pass's wait is over (`run_put_off`); else idle."""
        if poller.is_stopped():
            return Turn.STOPPED
        if poller.take_poke():
            var wait = run(poller, agents)
            self._due_ms = Optional[UInt64]()
            if wait:
                var now = agents.now_ms()
                var due = now + wait.value()
                if due < now:
                    due = UInt64.MAX
                self._due_ms = Optional[UInt64](due)
            return Turn.RAN
        if self._due_ms and agents.now_ms() >= self._due_ms.value():
            self._due_ms = Optional[UInt64]()
            run_put_off(poller, agents)
            return Turn.RAN_PUT_OFF
        return Turn.IDLE

    def park[A: Placing](self, poller: Poller, agents: A, clock: Some[Clock]):
        """Waits, after an idle turn, for a poke or a stop, or until the
        put-off pass's wait is over: `clock` is the clock of the wait, in
        nanoseconds; the wait left is read off the server's clock."""
        var deadline = UInt64.MAX
        if self._due_ms:
            var now = agents.now_ms()
            var left = UInt64(0)
            if self._due_ms.value() > now:
                left = self._due_ms.value() - now
            var start = clock.now_ns()
            if left <= (UInt64.MAX - start) // _NS_PER_MS:
                deadline = start + left * _NS_PER_MS
        poller._park(deadline, clock)


def poll[A: Placing](poller: Poller, agents: A, clock: Some[Clock]):
    """The server's placement poller over `agents`: one pass over the queued
    jobs after each poke, and a heartbeat's pass the gap put off once its wait
    is over, unless a poke comes first, until `poller` is told to stop, which
    it heeds only between passes. Runs on the calling thread."""
    var loop = PollerLoop()
    while True:
        var turn = loop.turn(poller, agents)
        if turn == Turn.STOPPED:
            return
        if turn == Turn.IDLE:
            loop.park(poller, agents, clock)


struct PassWork[A: Placing](IoWork):
    """The part of a pass that runs on the Pass lane: the pass over the queued
    jobs, and the hosts it tainted."""

    var poller: Poller
    var agents: Self.A
    var tainted: List[Tainted]
    """The hosts the pass tainted, once it ran."""

    def __init__(out self, poller: Poller, agents: Self.A):
        self.poller = poller.copy()
        self.agents = agents.copy()
        self.tainted = List[Tainted]()

    def run(mut self) raises:
        """Answers the heartbeat's pass put off before it, and runs the
        pass."""
        self.poller.answer_owed()
        self.tainted = self.agents.place_jobs_if_changed()


def place_on_lane[A: Placing](
    mut lane: FixedLane[PassWork[A]], poller: Poller, agents: A, clock: Some[Clock]
) raises -> Bool:
    """`place`, with the pass on `lane` (the Pass lane): queues the pass, waits
    for it on `clock`, then writes the taints it returned, here and not on the
    lane. A pass that finds the lane's queue full is not run: the answer is
    False and the poke is put back, so a pass follows. Raises when the pass
    failed."""
    var sent = lane.submit(PassWork[A](poller, agents), UInt64.MAX)
    if not sent.accepted():
        poller._repoke()
        return False
    var call = sent.take_call()
    _ = call.wait(clock)
    # A pass that failed raises here, with the lane's name and the reason.
    var work = call.take_work()
    agents.keep_taints(work.tainted)
    return True
