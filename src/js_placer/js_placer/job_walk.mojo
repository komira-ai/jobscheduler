# =============================================================================
# job_walk.mojo: the backfill of the walk over the queued jobs: the hosts a waiting job holds, and the engine's side of the queue's walk.
#
# The port of crates/js-sched-placer/src/jobs_backfill.rs.
#
# What a job that waits holds (`reservation`): of the hosts it could run on that
# no job ahead of it holds, the one where it fits first, by its CPU curve and,
# on a host whose memory the walk judges by curve, its memory curve too; of the
# hosts with that start, the one it would fill least. It holds that host alone,
# at that start, in milliseconds from now, unless a host it could use is held
# already for a job ahead of it, when it holds nothing and waits its turn. A job
# with no such host but some curve host it could run on holds the one of those
# it would fill least, at start 0; a job with no curve host it could run on
# holds every host it could run on at start 0.
#
# A job behind it on a held host (`hold_for`, `JobWalk.takes_held`): the job a
# host is held for joins the host's sums from its start, so a job behind it is
# offered the host and placed there when it fits those sums. On a held host the
# walk does not judge by its sums, only a job all of whose use ends by the
# start held takes it (`job_end`).
#
# Two jobs are the same size (`same_size`) when they ask the same of a host and
# the walk would offer and judge them alike.
#
# Differences from Rust:
#
#   - Free functions that take the engine first (`mut engine: Engine`).
#   - `JobWalk` owns the engine for the walk (Rust borrows it) and gives it back
#     with `take_engine`; it holds the walkers and the hosts each could run on by
#     value. `tainted` and `holders` are a sorted list and an ordered map. The
#     entries are the indices of the walkers.
#   - `reservation` takes the hosts as a list and answers a list of (host,
#     start); `Holders` is an `OrderedMap[HostId, Walker]`.
#   - `JobWalk.place` always notes the backfill (Rust gates the note by
#     `cfg(test)`).
# =============================================================================

from js_jobs import Booked
from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_sched.queue import HostStart, QueueBackfill, Walked
from js_types import HostId, JobId
from js_types.sched import FarmTime

from .engine import Engine
from .engine_curve import fill_of, start_on
from .engine_memory import judges_memory
from .engine_memory_shadow import mean_keys_of
from .engine_predict import note_backfilled
from .engine_try import shadowed_try
from .curve_room_book import Fill
from .sizes_class import Curves
from .sizes_profile_ahead import Resource
from .sizes_profile_ahead_on import ahead_of
from .walker import Walker


struct WalkParts(Movable):
    """What a finished `JobWalk` gives back."""

    var engine: Engine
    """The engine the walk placed in."""
    var walkers: List[Walker]
    """The walkers, in queue order, the jobs that waited in an earlier walk first."""
    var usable: List[List[HostId]]
    """For each walker, the hosts it could run on with room."""
    var ends: List[Optional[UInt64]]
    """For each walker, when it expects to end."""
    var holders: OrderedMap[HostId, Walker]
    """The job each held host is held for."""

    def __init__(out self, var engine: Engine, var walkers: List[Walker], var usable: List[List[HostId]], var ends: List[Optional[UInt64]], var holders: OrderedMap[HostId, Walker]):
        """The parts of a walk."""
        self.engine = engine^
        self.walkers = walkers^
        self.usable = usable^
        self.ends = ends^
        self.holders = holders^


struct JobWalk(QueueBackfill, Movable):
    """The walk of the queued jobs, as the queue's backfill: it owns the engine for the walk and gives it back with `take_engine` or `into_parts`."""

    comptime Entry = Int
    comptime Host = HostId
    comptime Start = UInt64

    var engine: Engine
    """The engine the walk places in."""
    var walkers: List[Walker]
    """The queued jobs as the walk offers them, in queue order."""
    var usable: List[List[HostId]]
    """For each walker, the hosts it can run on with room (a sorted set)."""
    var ends: List[Optional[UInt64]]
    """For each walker, when it expects to end."""
    var tainted: List[HostId]
    """The hosts a host-isolation job was placed on in this walk (a sorted set): tainted from its commit on, so open to no job behind it."""
    var holders: OrderedMap[HostId, Walker]
    """The job each held host is held for, kept with where the walk ends so that a walk resumed from there holds the host for it again (`hold_again`)."""
    var settled: Bool
    """Whether the scheduler was ticked at `now` after the last change the walk made to it: a round with no host to try changes nothing a tick would not, so it is left out (`try_job`)."""
    var now: FarmTime
    """When the walk runs."""

    def __init__(out self, var engine: Engine, var walkers: List[Walker], var usable: List[List[HostId]], var ends: List[Optional[UInt64]], var holders: OrderedMap[HostId, Walker], now: FarmTime):
        """The walk of `walkers` at `now`, placing in `engine`, with the hosts `holders` hold from the walk it resumes."""
        self.engine = engine^
        self.walkers = walkers^
        self.usable = usable^
        self.ends = ends^
        self.tainted = List[HostId]()
        self.holders = holders^
        self.settled = False
        self.now = now

    def take_engine(deinit self) -> Engine:
        """The engine, once the walk is done."""
        return self.engine^

    def into_parts(deinit self) -> WalkParts:
        """The engine and what the walk leaves, once the walk is done: the walkers, the hosts each could run on, when each ends and the job each held host is held for."""
        return WalkParts(self.engine^, self.walkers^, self.usable^, self.ends^, self.holders^)

    def finish(
        deinit self,
        mut walkers: List[Walker],
        mut usable: List[List[HostId]],
        mut ends: List[Optional[UInt64]],
        mut holders: OrderedMap[HostId, Walker],
    ) -> Engine:
        """`into_parts` for a caller that cannot split a `WalkParts`: what the walk leaves is moved into `walkers`, `usable`, `ends` and `holders`, and the engine is answered."""
        walkers = self.walkers^
        usable = self.usable^
        ends = self.ends^
        holders = self.holders^
        return self.engine^

    def can_use(self, entry: Int, host: HostId) -> Bool:
        """Whether entry `entry` can run on `host`."""
        return set_contains(self.usable[entry], host)

    def same_size(self, entry: Int, other: Int) -> Bool:
        """Whether entries `entry` and `other` ask for the same."""
        # The ends are compared first: they tell most jobs apart, and the rest
        # compares whole curves, for each job that waits against each that waited
        # before it.
        if not _same_end(self.ends[entry], self.ends[other]):
            return False
        return same_size(self.walkers[entry], self.walkers[other])

    def takes_held(self, entry: Int, host: HostId, start: UInt64) -> Bool:
        """Whether `host`, held for another job until `start`, takes entry `entry`: on a host the walk judges with its held job in its sums, every job (the placement's own fit decides); on any other, a job all it uses ends by `start`."""
        var ends_by = False
        if self.ends[entry]:
            ends_by = self.ends[entry].value() <= start
        return judges_held(self.engine, host) or ends_by

    def place(mut self, entry: Int, offered: List[HostId]) -> Optional[HostId]:
        """Places entry `entry` on one of `offered`."""
        var room = List[HostId]()
        for host in offered:
            if not set_contains(self.tainted, host):
                room.append(host.copy())
        var host = shadowed_try(self.engine, self.walkers[entry], room, self.usable[entry], self.now, self.settled)
        var held = Optional[Tuple[HostId, JobId]]()
        if host:
            var at = self.holders.index_of(host.value())
            if at >= 0:
                held = Optional[Tuple[HostId, JobId]](Tuple[HostId, JobId](host.value().copy(), self.holders.value_ref(at).job.copy()))
        note_backfilled(self.engine, self.walkers[entry].job, held)
        if host and self.walkers[entry].host_isolation:
            _ = set_insert(self.tainted, host.value().copy())
        return host^

    def reserve(mut self, entry: Int, open: List[HostId], behind: Bool) -> List[HostStart[HostId, UInt64]]:
        """The hosts entry `entry`, which waits, holds among `open` and its start on each."""
        var hosts = List[HostId]()
        for host in open:
            if set_contains(self.usable[entry], host) and not set_contains(self.tainted, host):
                hosts.append(host.copy())
        var walker = self.walkers[entry].copy()
        var held = reservation(self.engine, walker, hosts, behind)
        var out = List[HostStart[HostId, UInt64]]()
        for pair in held:
            hold_for(self.engine, walker, pair[0], pair[1])
            self.holders.insert(pair[0].copy(), walker.copy())
            out.append(HostStart[HostId, UInt64](pair[0].copy(), pair[1]))
        return out^


def _same_end(a: Optional[UInt64], b: Optional[UInt64]) -> Bool:
    # Whether two ends are the same: both none, or both the same time.
    if a and b:
        return a.value() == b.value()
    return not a and not b


def reservation(mut engine: Engine, walker: Walker, hosts: List[HostId], behind: Bool) -> List[Tuple[HostId, UInt64]]:
    """The hosts the waiting `walker` holds among `hosts` and its start on each (`Engine::reservation`): of the hosts with the earliest start, and of the curve hosts when none has a start it can tell, the one it would fill least, the first of `hosts` on a tie. A job behind another with a curve host among `hosts` holds nothing, so none is searched for."""
    if behind:
        for host in hosts:
            if engine.curves == Curves.On and engine.has_cpu_table(host):
                return List[Tuple[HostId, UInt64]]()
    var starts = List[_Searched]()
    for host in hosts:
        engine.start_searches += 1
        var told = told_start(engine, walker, host)
        starts.append(_Searched(host.copy(), told[1].copy(), told[0], fill_of(engine, walker, host)))
    # The earliest start by (start, fill), the first host on a tie.
    var earliest = -1
    for i in range(len(starts)):
        if not starts[i].start:
            continue
        if earliest < 0:
            earliest = i
            continue
        var start = starts[i].start.value()
        var best = starts[earliest].start.value()
        if start < best or (start == best and starts[i].fill < starts[earliest].fill):
            earliest = i
    # The curve host it would fill least, the first on a tie.
    var fewest = -1
    for i in range(len(starts)):
        if not starts[i].curved:
            continue
        if fewest < 0 or starts[i].fill < starts[fewest].fill:
            fewest = i
    var held = List[Tuple[HostId, UInt64]]()
    if earliest >= 0:
        held.append(Tuple[HostId, UInt64](starts[earliest].host.copy(), starts[earliest].start.value()))
    elif fewest >= 0:
        held.append(Tuple[HostId, UInt64](starts[fewest].host.copy(), UInt64(0)))
    else:
        for i in range(len(starts)):
            held.append(Tuple[HostId, UInt64](starts[i].host.copy(), UInt64(0)))
    return held^


struct _Searched(Copyable, Movable):
    # A host a waiting job searched for a start on.
    var host: HostId
    var start: Optional[UInt64]
    var curved: Bool
    var fill: Fill

    def __init__(out self, var host: HostId, var start: Optional[UInt64], curved: Bool, fill: Fill):
        self.host = host^
        self.start = start^
        self.curved = curved
        self.fill = fill


def told_start(engine: Engine, walker: Walker, host: HostId) -> Tuple[Bool, Optional[UInt64]]:
    """Whether `host` books by curve and the start `walker` is told there (`Engine::told_start`): the start `start_on` finds when the host has room for the job now on every other axis and holds no host port it declares; none otherwise."""
    var found = start_on(engine, walker, host)
    var room = engine.room_fits(host, walker.booked) and not engine.port_held_on(host, walker.host_ports)
    if not room:
        return Tuple[Bool, Optional[UInt64]](found[0], Optional[UInt64]())
    return Tuple[Bool, Optional[UInt64]](found[0], found[1].copy())


def hold_for(mut engine: Engine, walker: Walker, host: HostId, start_ms: UInt64):
    """Holds `host` for `walker` from `start_ms`, to the walk's end: its CPU curve, held to the host's cores, joins the host's CPU sum when the host books by curve under `Curves.On`, and its memory curve the host's memory sum when the walk judges the host's memory; nothing on any other host (`Engine::hold_for`)."""
    var on = engine.curves == Curves.On
    if on:
        var table = engine.book.tables.get(host)
        if table:
            engine.book.held.insert(host.copy(), table.value().with_waiter(walker.cpu_term(), start_ms))
    if judges_memory(engine, host):
        var charge = engine.remaining.charges.get(host)
        if charge:
            engine.remaining.held.insert(host.copy(), charge.value().with_waiter(walker.job, walker.memory.copy(), start_ms))


def judges_held(engine: Engine, host: HostId) -> Bool:
    """Whether `host`, held, is judged by its sums: its CPU sum has the held job, and its memory sum has it too, unless the room holds the host to no memory capacity (`Engine::judges_held`)."""
    var cpu = engine.book.held.contains(host)
    var unheld = not engine.room.memory_capacity(host)
    var memory = engine.remaining.held.contains(host) or unheld
    return cpu and memory


def hold_again(mut engine: Engine, mut walked: Walked[JobWalk], holders: OrderedMap[HostId, Walker]):
    """Holds again the hosts a resumed walk held: from the start the sums this walk built tell for its job there (`told_start`, start 0 on a curve host where it has none), which `walked` then holds, with the job's terms in those sums (`hold_for`). A host that books no CPU by curve keeps the start it was held at (`Engine::hold_again`)."""
    for i in range(len(holders)):
        var host = holders.key_at(i)
        var holder = holders.value_at(i)
        var told = told_start(engine, holder, host)
        if told[0]:
            var start = UInt64(0)
            if told[1]:
                start = told[1].value()
            walked.held.insert(host.copy(), start)
            hold_for(engine, holder, host, start)


def job_end(mut engine: Engine, walker: Walker, now: FarmTime) -> Optional[UInt64]:
    """When all that `walker` uses ends if it starts now, in milliseconds from now, under `Curves.On`: the later of the end of its CPU curve and of its memory curve; none when the walk cannot tell, and under any other mode (`Engine::job_end`)."""
    if engine.curves != Curves.On or not walker.curve:
        return Optional[UInt64]()
    var cpu = walker.curve.value().curve.end_ms()
    var keys = mean_keys_of(engine, walker.job)
    if not keys:
        return Optional[UInt64]()
    var ahead = ahead_of(engine.sizes, keys.value(), Resource.Memory, 0, now, engine.book.curves)
    if not ahead or not ahead.value().has_run:
        return Optional[UInt64]()
    var memory = walker.memory.end_ms()
    return Optional[UInt64](cpu if cpu > memory else memory)


def same_size(a: Walker, b: Walker) -> Bool:
    """Whether `a` and `b` ask the same of a host and the walk would offer and judge them alike: the same request but for its key, booking, network, host ports, isolation, bars, wall limit, CPU curve and memory curve."""
    var request = (
        a.request.qos == b.request.qos
        and a.request.kind == b.request.kind
        and a.request.resources == b.request.resources
        and a.request.needs == b.request.needs
        and a.request.hermetic == b.request.hermetic
        and a.request.do_not_cache == b.request.do_not_cache
        and a.request.whole_worker == b.request.whole_worker
        and a.request.pin == b.request.pin
    )
    if not request:
        return False
    var curve = a.cpu_term() == b.cpu_term() and a.memory == b.memory
    return (
        a.booked == b.booked
        and a.network == b.network
        and a.host_ports == b.host_ports
        and a.host_isolation == b.host_isolation
        and a.barred == b.barred
        and a.wall_ns == b.wall_ns
        and curve
    )
