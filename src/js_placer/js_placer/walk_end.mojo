# =============================================================================
# walk_end.mojo: where the walk of the last pass over the queued jobs ended
# (`WalkEnd`), and the last walk with the jobs it was given and the hosts it
# was offered (`Resume`), so that a pass that finds only jobs newly queued
# since walks those alone, from there.
#
# The port of crates/js-sched-placer/src/jobs_resume.rs: `WINDOW_MS`,
# `WalkEnd` (`start`, `began`, `within_window`, `behind`, `of`) and `Resume`
# (`new`, `matching`).
#
# A walk is a prefix computation: what it decides for an entry depends on the
# entries before it alone. So when the jobs it walked are still the first of
# the queue, in the same order, on the same hosts, every job behind them books
# a shape and the pass runs within `WINDOW_MS` of the walk of the whole queue
# the last walk resumed from, the jobs behind are walked from where the last
# walk ended.
#
# Differences from Rust:
#
#   - `WalkEnd` and `Resume` are generic over the walker type `W` (Rust's
#     `Walker`, which jobs_walker defines above this module): `waiters` and
#     `holders` hold `W`s. The walk's state (Rust's `Walked<usize, HostId,
#     u64>`) is held as its three parts, `open`, `held` and `waited` (indices
#     into `waiters`), because a `Walked` is typed by the walk that produces
#     it; the module that runs the walk copies the parts in and out.
#   - `WalkEnd.start` takes the hosts as a list. `behind` answers a `Behind`
#     where Rust answers a triple; the hosts each walker could run on are
#     sorted lists of `HostId`. `of` takes the parts of the walk in place of
#     `Walked`.
#   - A `Resume` owns copies of the jobs' ids and of the hosts it was offered.
#     `Resume.matching` answers a `Matched` (how many jobs were walked and the
#     end); it takes the `Resume` by value, as Rust's does, and `new` takes the
#     `ready` jobs as a list.
# =============================================================================

from js_jobs import JobRecord
from js_sched.ordered import OrderedMap, set_of
from js_types import HostId, JobId
from js_types.sched import FarmTime

from .pass_sinks import open_hosts_eq
from .room import OpenHost

# How long after a walk of the whole queue a walk may resume from where it
# ended, in milliseconds: the most a held host's start, counted from that walk,
# is taken to be off by.
comptime WINDOW_MS: UInt64 = 2_000


struct Waiter[W: Copyable & Movable & Deinitable](Copyable, Movable):
    """A job that waited, as the walk offered it, with when it ends
    (`Engine.job_end`)."""

    var walker: Self.W
    """The job as the walk offered it."""
    var end: Optional[UInt64]
    """When it ends."""

    def __init__(out self, var walker: Self.W, end: Optional[UInt64]):
        """A waiter that ends at `end`."""
        self.walker = walker^
        self.end = end


struct Behind[W: Copyable & Movable & Deinitable](Copyable, Movable):
    """The state a walk of the jobs behind those a walk walked goes on from:
    the walk's parts, the job each held host is held for, and the walkers, the
    hosts each could run on and the ends of the jobs that waited in the walk
    first. Indices from the number of waiters on are the new jobs'."""

    var open: List[HostId]
    """The hosts no entry holds, sorted."""
    var held: OrderedMap[HostId, UInt64]
    """The hosts held, each with its start in milliseconds from the walk."""
    var waited: List[Int]
    """The jobs that waited, each the index of its own in `walkers`."""
    var holders: OrderedMap[HostId, Self.W]
    """The job each held host is held for."""
    var walkers: List[Self.W]
    """The waiters first, then the new jobs."""
    var usable: List[List[HostId]]
    """The hosts each walker could run on: none for a waiter."""
    var ends: List[Optional[UInt64]]
    """When each walker ends."""

    def __init__(
        out self,
        var open: List[HostId],
        var held: OrderedMap[HostId, UInt64],
        var waited: List[Int],
        var holders: OrderedMap[HostId, Self.W],
        var walkers: List[Self.W],
        var usable: List[List[HostId]],
        var ends: List[Optional[UInt64]],
    ):
        """The state."""
        self.open = open^
        self.held = held^
        self.waited = waited^
        self.holders = holders^
        self.walkers = walkers^
        self.usable = usable^
        self.ends = ends^


struct WalkEnd[W: Copyable & Movable & Deinitable](Copyable, Movable):
    """Where one walk of the queued jobs ended: the walk's own state, with each
    job that waited (one of each size) as the walk offered it, its index
    there."""

    var at: FarmTime
    """When the walk of the whole queue this one began from ran (this one, when
    it walked the whole queue)."""
    var open: List[HostId]
    """The hosts no entry holds, sorted."""
    var held: OrderedMap[HostId, UInt64]
    """The hosts held, each with its start in milliseconds from `at`."""
    var waited: List[Int]
    """The jobs that waited, each the index of its own in `waiters`."""
    var waiters: List[Waiter[Self.W]]
    """Each job that waited, as the walk offered it, with when it ends."""
    var holders: OrderedMap[HostId, Self.W]
    """The job each host of `held` is held for, so that a walk resumed from here
    holds it again from the start its own sums tell (`Engine.hold_again`)."""

    def __init__(
        out self,
        at: FarmTime,
        var open: List[HostId],
        var held: OrderedMap[HostId, UInt64],
        var waited: List[Int],
        var waiters: List[Waiter[Self.W]],
        var holders: OrderedMap[HostId, Self.W],
    ):
        """An end made of its parts."""
        self.at = at
        self.open = open^
        self.held = held^
        self.waited = waited^
        self.waiters = waiters^
        self.holders = holders^

    @staticmethod
    def start(hosts: List[HostId], at: FarmTime) -> Self:
        """A walk of no job yet on `hosts` at `at`: every host open, none
        held."""
        return Self(
            at,
            set_of(hosts),
            OrderedMap[HostId, UInt64](),
            List[Int](),
            List[Waiter[Self.W]](),
            OrderedMap[HostId, Self.W](),
        )

    def began(self) -> FarmTime:
        """When the walk of the whole queue this one began from ran."""
        return self.at

    def within_window(self, now: FarmTime) -> Bool:
        """Whether a walk at `now` is within the window of the walk of the
        whole queue this one began from, where the starts it holds stand."""
        var since = UInt64(0)
        if now.as_millis() > self.at.as_millis():
            since = now.as_millis() - self.at.as_millis()
        return since < WINDOW_MS

    def behind(
        self,
        var walkers: List[Self.W],
        var usable: List[List[HostId]],
        var ends: List[Optional[UInt64]],
    ) -> Behind[Self.W]:
        """The state a walk of `walkers`, the jobs behind those this one walked,
        goes on from: the job that waited here come first (offered no host), so
        indices from the number of waiters on are `walkers`'."""
        var all = List[Self.W]()
        var all_ends = List[Optional[UInt64]]()
        var all_usable = List[List[HostId]]()
        for waiter in self.waiters:
            all.append(waiter.walker.copy())
            all_ends.append(waiter.end)
            # A job that waited ahead is only ever compared for its size: no host
            # is offered it.
            all_usable.append(List[HostId]())
        for walker in walkers:
            all.append(walker.copy())
        for end in ends:
            all_ends.append(end)
        for i in range(len(usable)):
            all_usable.append(usable[i].copy())
        return Behind[Self.W](
            self.open.copy(),
            self.held.copy(),
            self.waited.copy(),
            self.holders.copy(),
            all^,
            all_usable^,
            all_ends^,
        )

    @staticmethod
    def of(
        at: FarmTime,
        open: List[HostId],
        held: OrderedMap[HostId, UInt64],
        waited: List[Int],
        walkers: List[Self.W],
        ends: List[Optional[UInt64]],
        holders: OrderedMap[HostId, Self.W],
    ) -> Self:
        """Where a walk that began from the walk of the whole queue at `at` and
        stands at (`open`, `held`, `waited`) ended, the jobs it names by their
        index in `walkers`, each ending as `ends` says, and each host it holds
        held for its job of `holders`."""
        var waiters = List[Waiter[Self.W]]()
        var renumbered = List[Int]()
        for i in range(len(waited)):
            waiters.append(Waiter[Self.W](walkers[waited[i]].copy(), ends[waited[i]]))
            renumbered.append(i)
        var kept = OrderedMap[HostId, Self.W]()
        for i in range(len(holders)):
            var host = holders.key_at(i)
            if held.contains(host):
                kept.insert(host^, holders.value_at(i))
        return Self(at, open.copy(), held.copy(), renumbered^, waiters^, kept^)


struct Matched[W: Copyable & Movable & Deinitable](Copyable, Movable):
    """How many jobs the last walk was given, and where it ended."""

    var ahead: Int
    """How many of the ready jobs the last walk walked."""
    var end: WalkEnd[Self.W]
    """Where the last walk ended."""

    def __init__(out self, ahead: Int, var end: WalkEnd[Self.W]):
        """The match."""
        self.ahead = ahead
        self.end = end^


struct Resume[W: Copyable & Movable & Deinitable](Copyable, Movable):
    """Where the walk of the last pass ended, with the jobs it was given, in its
    order, and the hosts it was offered."""

    var ready: List[JobId]
    """The jobs the walk was given, in its order."""
    var open: OrderedMap[HostId, OpenHost]
    """The hosts open to jobs it was offered, cordoned hosts left out."""
    var end: WalkEnd[Self.W]
    """Where the walk ended."""

    def __init__(
        out self,
        ready: List[JobRecord],
        open: OrderedMap[HostId, OpenHost],
        var end: WalkEnd[Self.W],
    ):
        """The last walk, given `ready` on `open`, that ended at `end`."""
        self.ready = List[JobId]()
        for job in ready:
            self.ready.append(job.id.copy())
        self.open = open.copy()
        self.end = end^

    def matching(
        self,
        open: OrderedMap[HostId, OpenHost],
        now: FarmTime,
        ready: List[JobRecord],
    ) -> Optional[Matched[Self.W]]:
        """How many of `ready`, the jobs a walk on `open` at `now` would be
        given, are the jobs the last walk was given, with where it ended: when
        they are the first of `ready`, in its order, `open` is the hosts it was
        offered, every job behind them books a shape, and `now` is within the
        window of the walk of the whole queue it began from. Nothing otherwise:
        the whole queue is walked."""
        var ahead = len(self.ready)
        if len(ready) < ahead:
            return Optional[Matched[Self.W]]()
        for i in range(ahead):
            if ready[i].id != self.ready[i]:
                return Optional[Matched[Self.W]]()
        for i in range(ahead, len(ready)):
            if not ready[i].spec.needs.is_shape():
                return Optional[Matched[Self.W]]()
        if not open_hosts_eq(self.open, open) or not self.end.within_window(now):
            return Optional[Matched[Self.W]]()
        return Optional[Matched[Self.W]](Matched[Self.W](ahead, self.end.copy()))
