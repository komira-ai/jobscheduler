# =============================================================================
# agents.mojo: the agent side of a server holding the job tables, shared by
# the tick, the placement poller and the agent routes.
#
# The port of the part of `Agents` (crates/js-lease-server/src/agents.rs) the
# program reaches, of `Shared::tick` (crates/js-lease-server/src/api.rs) and of
# the `Placing` the poller runs (crates/js-lease-server/src/poller.rs):
#
#   * `Parts` holds the server's pass over the queued jobs (`PlaceServer`: the
#     job tables, the registry, the placer, the clock, the limits), the
#     bindings the server keeps (`BindingStore`, in the state store or in the
#     `.agents` file) behind a lock, and the cordon desk. One `Parts` is
#     shared, behind an `ArcPointer`, by every thread that reads it.
#   * `tick` is one tick, in Rust's order: the job pass (expiries, retention,
#     loss), the registry's advance, the refresh (the job store's cordons put
#     on the registry, the bindings saved), the pass over the queued jobs and
#     the taints its host jobs left.
#   * `Agents` is the poller's `Placing`: the pass run when the queue changed,
#     and the taints it left written.
#   * `TickCall` runs a tick on a session thread of the store lane, and
#     `PollWork` runs the poller on the Pass lane until it is told to stop.
#
# Differences from the Rust code: the refresh does not mirror the hosts'
# scale marks, reload the clients' tokens or tick the log grants, and keeps no
# usage (none of them is served by this program); the pass's one lock is the
# `PlaceServer`'s own, which the tick and the poller share, as Rust's
# `placing` lock is.
# =============================================================================

from std.memory import ArcPointer

from async_rt.runtime.io_lane import IoWork
from clock import Clock
from js_jobs import JobId, RandomIds
from js_jobs._log import LogSink
from js_registry import OsSessions
from js_server.poller import Placing, Poller, Tainted, poll
from js_server_passes.binding_store import BindingStore
from js_server_passes.cordons import CordonDesk, mirror_cordons
from js_server_passes.place import PlaceServer, place_jobs, place_jobs_if_changed
from js_server_passes.taints import keep_taints, save_bindings
from js_placer.placer import SchedPlacer
from js_state import Store
from js_store.lane import StoreCall
from js_types import HostId
from sync import SpinMutex

comptime _NS_PER_MS: UInt64 = 1_000_000


comptime Place[S: Store, C: Clock & Copyable] = PlaceServer[S, RandomIds, OsSessions, C]
"""The server's pass over the queued jobs, over the store `S` on the clock `C`."""

comptime Desk[S: Store, C: Clock & Copyable] = CordonDesk[S, RandomIds, SchedPlacer[C], OsSessions, C]
"""The cordon desk of a server over the store `S` on the clock `C`."""


struct Parts[S: Store, C: Clock & Copyable](Movable):
    """What the tick, the poller and the agent routes share: the pass over the
    queued jobs (with the job tables and the registry it reads), the bindings
    the server keeps and the cordon desk."""

    var place: Place[Self.S, Self.C]
    """The pass over the queued jobs; `place.server` is what a heartbeat and a
    tick pass over."""
    var keeper: BindingStore[Self.S, Self.C]
    """The bindings the server keeps, written under `keep_lock`."""
    var keep_lock: SpinMutex
    """Held while `keeper` is read or written: the tick and the poller write
    it from two threads."""
    var desk: Desk[Self.S, Self.C]
    """The cordons of the job store, put on the registry at each tick."""
    var log: LogSink
    """Where the passes say what they did."""

    def __init__(
        out self,
        var place: Place[Self.S, Self.C],
        var keeper: BindingStore[Self.S, Self.C],
        var desk: Desk[Self.S, Self.C],
        log: LogSink,
    ):
        """The parts of a server."""
        self.place = place^
        self.keeper = keeper^
        self.keep_lock = SpinMutex()
        self.desk = desk^
        self.log = log.copy()


def _tuples(hosts: List[Tainted]) -> List[Tuple[HostId, JobId]]:
    var out = List[Tuple[HostId, JobId]]()
    for one in hosts:
        out.append((one.host.copy(), one.job.copy()))
    return out^


def _tainted(hosts: List[Tuple[HostId, JobId]]) -> List[Tainted]:
    var out = List[Tainted]()
    for one in hosts:
        out.append(Tainted(one[0].copy(), one[1].copy()))
    return out^


def keep[S: Store, C: Clock & Copyable](parts: ArcPointer[Parts[S, C]], hosts: List[Tuple[HostId, JobId]]):
    """Writes the taints a pass's host jobs left on the bindings of their
    hosts, under the bindings' lock."""
    if len(hosts) == 0:
        return
    ref held = parts[]
    held.keep_lock.lock()
    keep_taints(held.keeper, held.place.server.registry, held.place.server.jobs[], hosts, held.log)
    held.keep_lock.unlock()


def tick[S: Store, C: Clock & Copyable](parts: ArcPointer[Parts[S, C]]):
    """One tick of the server, in Rust's order: the job pass, the registry's
    advance, the refresh (the job store's cordons on the registry, the bindings
    saved), the pass over the queued jobs and the taints it left. A failure of
    a step is logged by the step and does not stop the ones after it."""
    ref held = parts[]
    _ = held.place.server.job_pass()
    held.place.server.registry.advance()
    mirror_cordons(held.desk)
    held.keep_lock.lock()
    _ = save_bindings(held.keeper, held.place.server.registry, held.log)
    held.keep_lock.unlock()
    var tainted = place_jobs(held.place)
    keep(parts, tainted)


struct Agents[S: Store, C: Clock & Copyable](Placing):
    """The poller's view of the server: its clock, the pass run when the queue
    changed, and the write of the taints it left. Copies share the parts."""

    var parts: ArcPointer[Parts[Self.S, Self.C]]
    """The shared parts."""

    def __init__(out self, parts: ArcPointer[Parts[Self.S, Self.C]]):
        """The poller's view of `parts`."""
        self.parts = parts.copy()

    def now_ms(self) -> UInt64:
        """The server's clock, in milliseconds."""
        return self.parts[].place.server.clock.now_ns() // _NS_PER_MS

    def place_jobs_if_changed(self) -> List[Tainted]:
        """The pass over the queued jobs when anything it reads changed."""
        return _tainted(place_jobs_if_changed(self.parts[].place))

    def keep_taints(self, hosts: List[Tainted]):
        """Writes the taints the pass left."""
        keep(self.parts, _tuples(hosts))


struct TickCall[S: Store, C: Clock & Copyable](StoreCall):
    """One tick, run on a session thread of the store lane: every store call
    of the tick is made there."""

    var parts: ArcPointer[Parts[Self.S, Self.C]]
    """The parts the tick passes over."""

    def __init__(out self, parts: ArcPointer[Parts[Self.S, Self.C]]):
        """A tick over `parts`."""
        self.parts = parts.copy()

    def call[T: Store](mut self, store: T) raises:
        """Runs the tick (its tables are those of `parts`, over the same
        store)."""
        tick(self.parts)


struct PollWork[S: Store, C: Clock & Copyable](IoWork):
    """The placement poller, run on the Pass lane's one thread until the
    poller is told to stop: one pass at a time."""

    var poller: Poller
    """The poller the routes and the job service poke."""
    var agents: Optional[Agents[Self.S, Self.C]]
    """The server's agents; none for a lane that is given no poller."""
    var clock: Self.C
    """The clock a put-off pass waits on."""

    def __init__(out self, poller: Poller, agents: Optional[Agents[Self.S, Self.C]], clock: Self.C):
        """The poller over `agents`."""
        self.poller = poller.copy()
        self.agents = agents.copy()
        self.clock = clock.copy()

    def run(mut self) raises:
        """Runs the poller until it is told to stop."""
        if self.agents:
            poll(self.poller, self.agents.value(), self.clock)
