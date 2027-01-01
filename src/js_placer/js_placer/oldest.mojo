# =============================================================================
# oldest.mojo: the oldest queued job a pass watches, what the walk found of its
# CPU room on the curve hosts' tables, and how long it had waited.
#
# The port of the data and the pure functions of
# crates/js-sched-placer/src/curve_oldest.rs (`OldestRoom`, `OldestWatch`) and
# crates/js-sched-placer/src/jobs_oldest.rs (`OldestQueued`, `Oldest`, `read`,
# `oldest_of`).
#
# The watched job is tested against the table of each curve host of the walk,
# as the walk built it and before it placed anything: it fits when its CPU curve
# fits some host's table. The pass tells `/metrics` the job's wait, by the
# store's clock read before the pass places anything, and whether an open host
# had room on its CPU for it: on a host the walk judges by its sum, whether the
# job's CPU curve fits the sum as the walk found it; on any other, whether its
# booked CPU leaves room (`Room.cpu_free_among`). The oldest job is the one
# submitted first, whatever its place in the queue order. Nothing here places or
# refuses a job.
#
# Differences from Rust:
#
#   - `Engine.watch_oldest`, `Engine.note_oldest` and `Engine.take_oldest_room`
#     read the `Engine`; they are not here.
#   - `waited` is in nanoseconds (`waited_ns`), the store's unit.
#   - `Oldest.told` answers the `OldestQueued` it tells where Rust hands it to
#     `PassMetrics.oldest_queued`: the pass that holds a `PassMetrics` makes the
#     call.
#   - `oldest_of` and `read` take the queued jobs of the pass's tables
#     (`Tables.queued` in Rust) as a `List[JobRecord]`.
#   - `read` answers an `OldestRead`, where Rust answers a pair. A failed read
#     of the store's clock is no clock (`now` empty).
#   - `Oldest` is `Copyable` so a pass can hold it in an `Optional`.
# =============================================================================

from js_jobs import AllocationRecord, IdSource, JobId, JobRecord, JobStore, Needs
from js_sched.ordered import OrderedMap
from js_state import Store, StoreTime
from js_types import HostId

from .room import OpenHost, Room


struct OldestRoom(Copyable, Equatable, Movable):
    """What the walk found of the oldest queued job's CPU on the curve hosts."""

    var fits: Bool
    """Whether the job's CPU curve fits the table of some curve host."""
    var hosts: List[HostId]
    """The hosts the walk judged by their tables, whatever their room (a sorted
    set)."""

    def __init__(out self, fits: Bool, var hosts: List[HostId]):
        """What was found: `fits`, over the judged `hosts`."""
        self.fits = fits
        self.hosts = hosts^

    def __eq__(self, other: Self) -> Bool:
        if self.fits != other.fits or len(self.hosts) != len(other.hosts):
            return False
        for i in range(len(self.hosts)):
            if self.hosts[i] != other.hosts[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct OldestWatch(Copyable, Movable):
    """The oldest queued job a pass watches, and what the walk found of it.
    `OldestWatch()` is the Rust `Default`: no job, no room."""

    var job: Optional[JobId]
    """The job the next walk tests against the curve hosts' tables."""
    var room: Optional[OldestRoom]
    """What the walk found, once it has tested the job."""

    def __init__(out self):
        """No job watched, nothing found."""
        self.job = Optional[JobId]()
        self.room = Optional[OldestRoom]()

    def __init__(out self, var job: Optional[JobId], var room: Optional[OldestRoom]):
        """The watch of `job` with `room` found of it."""
        self.job = job^
        self.room = room^


@fieldwise_init
struct OldestQueued(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a pass found of the oldest job of the queue it read."""

    var waited_ns: UInt64
    """How long it had waited since its submit, by the store's clock, in
    nanoseconds."""
    var cpu_room: Bool
    """Whether a host open to it had room on its booked CPU for what it asks of
    the CPU (for a job of the whole host, a host that books nothing), the other
    axes left out: a wait with room is not a wait for capacity. On a curve host
    the room is the host's sum: the job's own CPU curve fits it from now, as the
    walk tests a placement."""

    def __eq__(self, other: Self) -> Bool:
        return self.waited_ns == other.waited_ns and self.cpu_room == other.cpu_room

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Oldest(Copyable, Movable):
    """The oldest job of the queue a pass read, before the pass placed anything:
    how long it had waited and what it asks for."""

    var _waited_ns: UInt64
    var _job: JobId
    var _needs: Needs

    def __init__(out self, waited_ns: UInt64, var job: JobId, var needs: Needs):
        """The oldest job `job`, which asks for `needs` and had waited
        `waited_ns` nanoseconds."""
        self._waited_ns = waited_ns
        self._job = job^
        self._needs = needs^

    def job(self) -> JobId:
        """The job."""
        return self._job.copy()

    def waited_ns(self) -> UInt64:
        """How long the job had waited, in nanoseconds."""
        return self._waited_ns

    def told(
        self,
        open_hosts: OrderedMap[HostId, OpenHost],
        live: List[AllocationRecord],
        curved: Optional[OldestRoom],
    ) -> OldestQueued:
        """What the pass tells `/metrics` of the job: how long it had waited and
        whether an open host had room on its booked CPU for it, as the live
        allocations `live` book the hosts of `open_hosts`. `curved` is what the walk
        found of the hosts it judges by their sums, when it tested the job
        against them: room on one of them is the job's curve fitting its sum,
        and the booked CPU of those hosts says nothing of it; without it, the
        booked CPU of every host decides."""
        var room = Room.of(open_hosts, live)
        var cpu_room = False
        if curved:
            var found = curved.value().copy()
            var beside = room.cpu_free_among(self._needs, found.hosts)
            cpu_room = found.fits or beside
        else:
            cpu_room = room.cpu_free_for(self._needs)
        return OldestQueued(self._waited_ns, cpu_room)


struct OldestRead(Movable):
    """The store's clock read for a pass and the oldest job of the queue by it."""

    var now: Optional[StoreTime]
    """The store's clock; none when the read failed."""
    var oldest: Optional[Oldest]
    """The oldest job of the queue; none for an empty queue or no clock."""

    def __init__(out self, var now: Optional[StoreTime], var oldest: Optional[Oldest]):
        """The reading `now` and the `oldest` job by it."""
        self.now = now^
        self.oldest = oldest^


def oldest_of(queued: List[JobRecord], now: Optional[StoreTime]) -> Optional[Oldest]:
    """The oldest job of `queued`, the one submitted first (the first of those
    submitted together), with how long it had waited at the store's clock `now`;
    none for an empty queue, or for no reading of the clock."""
    if not now:
        return Optional[Oldest]()
    if len(queued) == 0:
        return Optional[Oldest]()
    var first = 0
    for i in range(1, len(queued)):
        if queued[i].submitted_at < queued[first].submitted_at:
            first = i
    return Optional[Oldest](
        Oldest(
            now.value().since(queued[first].submitted_at),
            queued[first].id.copy(),
            queued[first].spec.needs.copy(),
        )
    )


def read[S: Store, I: IdSource](jobs: JobStore[S, I], queued: List[JobRecord]) -> OldestRead:
    """The store's clock read for a pass, none when the read failed, and the
    oldest job of `queued` by it (`oldest_of`). The pass reads the clock once,
    here, and tells the metrics of the oldest job once the walk has tested it
    (`Oldest.told`)."""
    var now = Optional[StoreTime]()
    try:
        now = Optional[StoreTime](jobs.now())
    except e:
        now = Optional[StoreTime]()
    var oldest = oldest_of(queued, now)
    return OldestRead(now^, oldest^)
