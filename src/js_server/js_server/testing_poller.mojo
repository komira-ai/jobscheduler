# =============================================================================
# js_server/testing_poller.mojo -- a stand-in for the server's agents, for the
# poller's tests
# =============================================================================
#
# `FakePlacing` is a `Placing` that models the pass over the queued jobs and
# nothing else: hosts are jobs' room, so a pass places every job queued when
# it runs; a pass is skipped, and counted as skipped, when nothing was queued
# and no host came since the last pass that ran; a server that drains runs no
# pass. It stands where the Rust tests use the job rig's agents
# (crates/js-lease-server/src/agent_api/job_rig.rs), whose placer, store and
# registry are other steps' ports. Public here: Mojo has no crate privacy.
#
# Its clock is a `ManualClock` the test moves; a pass can be held until the
# test lets it go (`hold`, `release`), and it can tell the poller to stop while
# it runs (`stop_in_pass`).
# =============================================================================

from std.memory import ArcPointer

from async_rt.runtime.wake_primitives import cpu_pause
from atomic_alias import AtomicI32
from clock import ManualClock
from js_server.poller import Placing, Poller, Tainted
from js_types import HostId, JobId
from sync import SpinMutex

comptime _START_NS: UInt64 = 1_000_000_000
comptime _NS_PER_MS: UInt64 = 1_000_000


struct _FakeCell(Movable):
    """What a fake's copies share."""

    var lock: SpinMutex
    var queued: List[String]
    var placed: List[String]
    var changed: Bool
    var draining: Bool
    var passes: Int
    var skipped: Int
    var taints: List[Tainted]
    var kept: List[Tainted]
    var keeps: Int
    var held: AtomicI32
    var entered: AtomicI32
    var stopper: Optional[Poller]

    def __init__(out self):
        self.lock = SpinMutex()
        self.queued = List[String]()
        self.placed = List[String]()
        self.changed = False
        self.draining = False
        self.passes = 0
        self.skipped = 0
        self.taints = List[Tainted]()
        self.kept = List[Tainted]()
        self.keeps = 0
        self.held = AtomicI32(Int32(0))
        self.entered = AtomicI32(Int32(0))
        self.stopper = Optional[Poller]()


struct FakePlacing(Placing):
    """The agents of the poller's tests: a queue of jobs, the jobs placed, the
    passes run and skipped, the taints kept, and a clock the test moves."""

    var _cell: ArcPointer[_FakeCell]
    var _clock: ManualClock

    def __init__(out self):
        self._cell = ArcPointer[_FakeCell](_FakeCell())
        self._clock = ManualClock(_START_NS)

    def now_ms(self) -> UInt64:
        """The fake's clock, in milliseconds."""
        return self._clock.now_ns() // _NS_PER_MS

    def advance_ms(self, ms: UInt64):
        """Moves the fake's clock on by `ms` milliseconds."""
        self._clock.advance_ns(ms * _NS_PER_MS)

    def queue(self, job: String):
        """Queues `job`: the next pass that runs places it."""
        self._cell[].lock.lock()
        self._cell[].queued.append(job.copy())
        self._cell[].changed = True
        self._cell[].lock.unlock()

    def host_came(self):
        """A host registered: what a pass depends on changed."""
        self._cell[].lock.lock()
        self._cell[].changed = True
        self._cell[].lock.unlock()

    def state_of(self, job: String) -> String:
        """`placed` for a job a pass placed, `queued` for one still queued,
        else `unknown`."""
        var out = String("unknown")
        self._cell[].lock.lock()
        for name in self._cell[].placed:
            if name == job:
                out = String("placed")
        for name in self._cell[].queued:
            if name == job:
                out = String("queued")
        self._cell[].lock.unlock()
        return out

    def passes(self) -> Int:
        """How many passes ran (not counting the skipped ones)."""
        self._cell[].lock.lock()
        var out = self._cell[].passes
        self._cell[].lock.unlock()
        return out

    def passes_skipped(self) -> Int:
        """How many passes found nothing changed."""
        self._cell[].lock.lock()
        var out = self._cell[].skipped
        self._cell[].lock.unlock()
        return out

    def keeps(self) -> Int:
        """How many times `keep_taints` was called."""
        self._cell[].lock.lock()
        var out = self._cell[].keeps
        self._cell[].lock.unlock()
        return out

    def kept(self) -> List[Tainted]:
        """Every taint `keep_taints` was given, in order."""
        self._cell[].lock.lock()
        var out = self._cell[].kept.copy()
        self._cell[].lock.unlock()
        return out^

    def taint_next(self, host: HostId, job: JobId):
        """The next pass that runs taints `host`, for `job`."""
        self._cell[].lock.lock()
        self._cell[].taints.append(Tainted(host.copy(), job.copy()))
        self._cell[].lock.unlock()

    def begin_drain(self):
        """The server begins to drain: it runs no pass."""
        self._cell[].lock.lock()
        self._cell[].draining = True
        self._cell[].lock.unlock()

    def stop_in_pass(self, poller: Poller):
        """From now on each pass that runs tells `poller` to stop."""
        self._cell[].lock.lock()
        self._cell[].stopper = Optional[Poller](poller.copy())
        self._cell[].lock.unlock()

    def hold(self):
        """From now on a pass that runs waits until `release`."""
        self._cell[].held.store(Int32(1))

    def entered(self) -> Int:
        """How many passes began, held ones included."""
        return Int(self._cell[].entered.load())

    def release(self):
        """Lets the passes held by `hold` go on, and holds none after."""
        self._cell[].held.store(Int32(0))

    def tick_pass(self, poller: Poller):
        """The tick's pass over the whole queue: it answers a heartbeat's pass
        put off before it, and places what is queued whatever changed."""
        poller.answer_owed()
        self._cell[].lock.lock()
        var tainted = self._pass(False)
        self._cell[].lock.unlock()
        _ = tainted

    def place_jobs_if_changed(self) -> List[Tainted]:
        """The pass over the queued jobs: it waits while held, tells a poller
        to stop if asked to, and runs unless the server drains or nothing
        changed since the last pass."""
        _ = self._cell[].entered.fetch_add(Int32(1))
        while self._cell[].held.load() != 0:
            cpu_pause()
        self._cell[].lock.lock()
        if self._cell[].stopper:
            self._cell[].stopper.value().stop()
        var out = self._pass(True)
        self._cell[].lock.unlock()
        return out^

    def keep_taints(self, hosts: List[Tainted]):
        """Remembers the taints it is given."""
        self._cell[].lock.lock()
        self._cell[].keeps += 1
        for host in hosts:
            self._cell[].kept.append(host.copy())
        self._cell[].lock.unlock()

    def _pass(self, skip_if_unchanged: Bool) -> List[Tainted]:
        """One pass, with the cell's lock held."""
        if self._cell[].draining:
            return List[Tainted]()
        if skip_if_unchanged and not self._cell[].changed:
            self._cell[].skipped += 1
            return List[Tainted]()
        self._cell[].passes += 1
        for name in self._cell[].queued:
            self._cell[].placed.append(name.copy())
        self._cell[].queued = List[String]()
        self._cell[].changed = False
        var out = self._cell[].taints.copy()
        self._cell[].taints = List[Tainted]()
        return out^
