# =============================================================================
# room.mojo: what each open host has room for in a pass, held to the rule the
# store holds a placement to (`JobStore.place_claimed`): the engine never
# chooses a host whose capacity the store would find full.
#
# The port of crates/js-sched-placer/src/room.rs, and of `ProviderRank` of
# crates/js-sched/src/provider_rank.rs.
#
# A host's capacity is the bound its agent enforces (the summed bookings of its
# jobs against what its hello offers) or, for a host that reports load
# admission, the slacked capacity the store holds it to. A job that names no
# disk books the disk its host's agent books for it, the scratch quota's
# default (`OpenHost.quota_disk_bytes`). A host that books by CPU curve is held
# to every axis but its CPU (`Room.fits_without_cpu`); the memory shadow reads
# the room too: every axis but memory (`Room.fits_without_memory`), the memory
# a host can book (`Room.memory_capacity`) and whether its flat bookings refuse
# a job (`Room.booked_memory_refusal`). A host that reports an open-file table
# (`OpenHost.open_files`, a Mac) books each job a charge of it
# (`HostOpenFiles.charge`, `on_host`); the charges of its live allocations and
# the pass's placements together are held to its budget
# (`Capacity.open_files`), and a host they fill is refused as
# `booked-open-files` (`Room.open_files_refusal`). A host whose memory the walk
# judges is held to every axis but its memory (`Room.judge_memory`).
# `Pictured` carries each host's live allocations a pass decided on, which a
# placement hands to the store.
#
# Differences from Rust:
#
#   - `ProviderRank` is defined here: the Mojo `js_sched` has no
#     `provider_rank` module. When it gains one, its struct replaces this one.
#   - `BTreeMap`/`BTreeSet` are `js_sched.ordered.OrderedMap` and sorted
#     `List`s (`set_insert`, `set_contains`); the map has no `get_mut`, so a
#     line is read, changed and put back.
#   - `Room.cpu_free_among` takes the hosts it leaves out as a sorted `List`
#     of `HostId` (a set), not a closure; its one Rust caller names the hosts
#     of a set.
#   - `Option<&HostOpenFiles>`-style copies are `.copy()`s; `OpenHost` has no
#     `PartialEq`.
# =============================================================================

from js_caps import HostOpenFiles
from js_jobs import (
    AllocationId,
    AllocationRecord,
    AllocationStep,
    Booked,
    Capacity,
    HostBooking,
    Needs,
)
from js_sched import Refusal, RefusalKind
from js_sched.ordered import OrderedMap, set_contains, set_insert
from js_types import HostId, ProviderId
from js_wire import NetworkCeiling


struct ProviderRank(Comparable, Copyable, Equatable, Movable):
    """A machine provider and its position in the order its platform lists the
    providers, 0 first. Ranks order by position, then by provider."""

    # Where the platform lists the provider, 0 first.
    var _position: UInt32
    # The provider.
    var _provider: ProviderId

    def __init__(out self, var provider: ProviderId, position: UInt32):
        """The rank of `provider`, listed at `position` (0 first)."""
        self._position = position
        self._provider = provider^

    @staticmethod
    def new(var provider: ProviderId, position: UInt32) -> Self:
        """The rank of `provider`, listed at `position` (0 first)."""
        return Self(provider^, position)

    def position(self) -> UInt32:
        """Where the platform lists the provider, 0 first."""
        return self._position

    def provider(self) -> ProviderId:
        """The provider."""
        return self._provider.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._position == other._position and self._provider == other._provider

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self._position != other._position:
            return self._position < other._position
        return self._provider < other._provider

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


struct OpenHost(Copyable, Movable):
    """A host a pass may place on: the network ceiling its hello advertises,
    whether it reported that it runs host jobs, and the machine provider it is
    of. `OpenHost()` is the Rust `Default`: the default ceiling, every flag
    false and every option empty."""

    # The most network the host's agent gives a job.
    var ceiling: NetworkCeiling
    # Whether the host's hello reported `host-jobs`.
    var host_jobs: Bool
    # Whether the host's hello reported `load-admission`. False: the host is
    # packed by the summed bookings of its jobs, as its agent counts them.
    var load_admission: Bool
    # The machine provider the host is of, and where the Default platform
    # lists it. None: of no provider the platform lists, ranked after every
    # host that is.
    var rank: Optional[ProviderRank]
    # What the host can book, which a placement is held to in its own
    # transaction and the walk holds its choice of host to. None: the engine's
    # picture alone decides.
    var capacity: Optional[Capacity]
    # The disk the host's agent books for a job that names none: its scratch
    # quota's default. None: such a job books no disk there.
    var quota_disk_bytes: Optional[UInt64]
    # Whether the host's hello reported `start-fence`: its agent tells two
    # placements of one job apart, so it may take a later attempt of a job it
    # held an earlier one of.
    var start_fence: Bool
    # The mount providers the host's agent reports down, a sorted set: a job
    # that books a share of a host and whose layers or mounts name one is not
    # placed on the host.
    var providers_down: List[String]
    # The most jobs a pass may place on the host. None: as many as its room
    # takes.
    var start_limit: Optional[UInt32]
    # The open-file table the host's agent reports (a Mac). None: the host
    # books no open files.
    var open_files: Optional[HostOpenFiles]

    def __init__(out self):
        """The default offer: no capacity, no rank, no limit, no table."""
        self.ceiling = NetworkCeiling()
        self.host_jobs = False
        self.load_admission = False
        self.rank = None
        self.capacity = None
        self.quota_disk_bytes = None
        self.start_fence = False
        self.providers_down = List[String]()
        self.start_limit = None
        self.open_files = None

    def takes_open_files(self, booked: Booked) -> Bool:
        """Whether one job that books `booked` can ever run here by its open
        files: a host with no open-file table, a whole host and a share whose
        charge here is at most the most one job may be charged."""
        var charge = on_host(booked, None, self.open_files)
        if self.open_files and charge.is_shape():
            return self.open_files.value().takes(charge.open_files)
        return True


def on_host(
    booked: Booked, quota_disk_bytes: Optional[UInt64], open_files: Optional[HostOpenFiles]
) -> Booked:
    """What a job of `booked` books on a host whose agent books
    `quota_disk_bytes` for a job that names no disk and reports the open-file
    table `open_files`: a share with no disk named books that quota (when the
    host has one), and a share books its charge of the table (`HostOpenFiles.charge`
    of the open files it asks for, zero for none) on a host with one and no
    open files on a host without; a share that names its disk keeps it, and a
    whole host books as it is. Booking a booking again on the same host books
    the same."""
    if booked.is_whole_host():
        return Booked.whole_host()
    var disk = booked.disk_bytes
    if disk == 0:
        if quota_disk_bytes:
            disk = quota_disk_bytes.value()
    var files = UInt64(0)
    if open_files:
        files = open_files.value().charge(booked.open_files)
    return Booked.shape(booked.cpu_millis, booked.memory_bytes, disk, booked.accelerators, files)


def booked_on(open: OrderedMap[HostId, OpenHost], host: HostId, booked: Booked) -> Booked:
    """What `booked` books on `host` of `open` (`on_host` with the host's quota
    and open-file table); `booked` itself for a host `open` does not list."""
    var offer = open.get(host)
    if offer:
        return on_host(booked, offer.value().quota_disk_bytes, offer.value().open_files)
    return booked


# One host's line of the ledger.
struct _Line(Copyable, Movable):
    # What the host can book.
    var capacity: Capacity
    # The disk its agent books for a job that names none.
    var quota_disk_bytes: Optional[UInt64]
    # Its open-file table.
    var open_files: Optional[HostOpenFiles]
    # What its live allocations book, and what the pass's placements on it have
    # added.
    var booking: HostBooking
    # Whether the walk judges the host's memory itself, by the sum of its jobs'
    # memory curves.
    var judged: Bool

    def __init__(
        out self,
        var capacity: Capacity,
        quota_disk_bytes: Optional[UInt64],
        var open_files: Optional[HostOpenFiles],
    ):
        self.capacity = capacity^
        self.quota_disk_bytes = quota_disk_bytes
        self.open_files = open_files^
        self.booking = HostBooking.default()
        self.judged = False

    def booked(self, booked: Booked) -> Booked:
        """What `booked` books on this line's host (`on_host`)."""
        return on_host(booked, self.quota_disk_bytes, self.open_files)

    def held_to(self) -> Capacity:
        """The capacity the line holds a placement to: its own, with the memory
        of a judged host lifted (the walk judges it)."""
        var out = self.capacity.copy()
        if self.judged:
            out.memory_bytes = UInt64.MAX
        return out^


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    """`a + b`, stopping at the top."""
    if b > UInt64.MAX - a:
        return UInt64.MAX
    return a + b


def _plus(booking: HostBooking, booked: Booked) -> HostBooking:
    """`booking` with `booked` added (a count that would overflow stays at the
    top)."""
    var out = booking
    out.allocations = _sat_add(booking.allocations, 1)
    if booked.is_whole_host():
        out.whole_host = True
        return out
    out.cpu_millis = _sat_add(booking.cpu_millis, booked.cpu_millis)
    out.memory_bytes = _sat_add(booking.memory_bytes, booked.memory_bytes)
    out.disk_bytes = _sat_add(booking.disk_bytes, booked.disk_bytes)
    out.accelerators = _sat_add(booking.accelerators, booked.accelerators)
    out.open_files = _sat_add(booking.open_files, booked.open_files)
    return out


def _over(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Optional[Refusal]:
    """A refusal of `kind` when `counted + new` is above `limit` (or
    overflows); None when it fits."""
    if new <= UInt64.MAX - counted and counted + new <= limit:
        return None
    return Optional[Refusal](Refusal.of(kind, counted, new, limit))


struct Room(Copyable, Movable):
    """The ledger of a pass: for each open host that has a capacity, that
    capacity, its quota default and the sum of what it books, which each
    placement of the walk adds to. `Room()` is the empty ledger."""

    # Each open host's line.
    var lines: OrderedMap[HostId, _Line]
    # For each open host offered with a start limit, the jobs the pass may
    # still place on it.
    var starts_left: OrderedMap[HostId, UInt32]

    def __init__(out self):
        """The ledger of no host."""
        self.lines = OrderedMap[HostId, _Line]()
        self.starts_left = OrderedMap[HostId, UInt32]()

    @staticmethod
    def of(open: OrderedMap[HostId, OpenHost], live: List[AllocationRecord]) -> Self:
        """The ledger of the hosts `open`, each with the sum of the
        allocations of `live` that book on it (those whose step is booked or
        releasing, as the store sums them), and the jobs a host offered with a
        start limit may take."""
        var room = Self()
        for i in range(len(open)):
            var host = open.key_at(i)
            var offer = open.value_at(i)
            if offer.start_limit:
                room.starts_left.insert(host.copy(), offer.start_limit.value())
            if offer.capacity:
                var quota = offer.quota_disk_bytes
                var files = offer.open_files.copy()
                room.lines.insert(
                    host^,
                    _Line(offer.capacity.take(), quota, files^),
                )
        for allocation in live:
            if allocation.step == AllocationStep.Freed:
                continue
            var found = room.lines.get(allocation.host)
            if found:
                var line = found.take()
                line.booking = _plus(line.booking, allocation.booked)
                room.lines.insert(allocation.host.copy(), line^)
        return room^

    def may_start(self, host: HostId) -> Bool:
        """Whether the pass may place another job on `host` by its start
        limit: a host offered with none always may."""
        var left = self.starts_left.get(host)
        return not left or left.value() > 0

    def fits(self, host: HostId, booked: Booked) -> Bool:
        """Whether `host` has room for `booked`, as the store's capacity check
        reads it (with the memory capacity of a host whose memory the walk
        judges, `Room.judge_memory`), and may take another job by its start
        limit; a host with no capacity always has room."""
        if not self.may_start(host):
            return False
        var found = self.lines.get(host)
        if not found:
            return True
        var line = found.take()
        return line.held_to().has_room(line.booking, line.booked(booked))

    def fits_without_cpu(self, host: HostId, booked: Booked) -> Bool:
        """Whether `host` has room for `booked` on every axis but its CPU,
        which the caller judges (a host that books by CPU curve), and may take
        another job by its start limit; a host with no capacity always has
        room."""
        if not self.may_start(host):
            return False
        var found = self.lines.get(host)
        if not found:
            return True
        var line = found.take()
        var capacity = line.held_to()
        capacity.cpu_millis = UInt64.MAX
        return capacity.has_room(line.booking, line.booked(booked))

    def judge_memory(mut self, host: HostId):
        """Leaves `host`'s memory to the walk for the rest of the pass, which
        judges it by the sum of its jobs' memory curves, point by point: from
        here no memory test of this ledger is made on it (`Room.fits`,
        `Room.capacity`, `Room.memory_refusal`). A host with no capacity is
        not judged."""
        var found = self.lines.get(host)
        if found:
            var line = found.take()
            line.judged = True
            self.lines.insert(host.copy(), line^)

    def capacity(self, host: HostId) -> Optional[Capacity]:
        """The capacity the store holds a placement on `host` to, as this
        ledger holds it: the host's own, with the memory of a host the walk
        judges lifted (`Room.judge_memory`); None for a host with no
        capacity."""
        var found = self.lines.get(host)
        if not found:
            return None
        return Optional[Capacity](found.value().held_to())

    def fits_without_memory(self, host: HostId, booked: Booked) -> Bool:
        """Whether `host` has room for `booked` on every axis but its memory,
        which the memory shadow judges by its own projection, and may take
        another job by its start limit; a host with no capacity always has
        room."""
        if not self.may_start(host):
            return False
        var found = self.lines.get(host)
        if not found:
            return True
        var line = found.take()
        var capacity = line.capacity.copy()
        capacity.memory_bytes = UInt64.MAX
        return capacity.has_room(line.booking, line.booked(booked))

    def memory_capacity(self, host: HostId) -> Optional[UInt64]:
        """The memory `host` can book, which a placement on it is held to;
        None for a host with no capacity. A host whose memory the walk judges
        reads its own schedulable memory here."""
        var found = self.lines.get(host)
        if not found:
            return None
        return Optional[UInt64](found.value().capacity.memory_bytes)

    def booked_memory_refusal(self, host: HostId, booked: Booked) -> Optional[Refusal]:
        """Why `host` has no room for `booked` by its flat memory bookings,
        when that is why: the memory its allocations book, the memory `booked`
        adds and the memory it can book, as a booked-memory refusal, whether
        or not the walk judges the host's memory. None when the host has no
        capacity, `booked` is a whole host or its memory fits."""
        var found = self.lines.get(host)
        if not found:
            return None
        if not booked.is_shape():
            return None
        var line = found.take()
        return _over(
            RefusalKind.BookedMemory,
            line.booking.memory_bytes,
            booked.memory_bytes,
            line.capacity.memory_bytes,
        )

    def memory_refusal(self, host: HostId, booked: Booked) -> Optional[Refusal]:
        """Why `host` has no room for `booked` by memory, as this ledger holds
        it: the booked-memory refusal of `Room.booked_memory_refusal`. None
        when the host has no capacity, `booked` is a whole host, its memory
        fits, or the walk judges its memory (`Room.judge_memory`), which
        refuses it itself."""
        var found = self.lines.get(host)
        if not found:
            return None
        if found.value().judged:
            return None
        return self.booked_memory_refusal(host, booked)

    def open_files_refusal(self, host: HostId, booked: Booked) -> Optional[Refusal]:
        """Why `host` has no room for `booked` by the open files its
        allocations are charged: the open files they are charged, the job's
        charge there and the host's open-file budget, as a booked-open-files
        refusal. None when the host has no capacity or no open-file budget,
        `booked` is a whole host or its charge fits."""
        var found = self.lines.get(host)
        if not found:
            return None
        var line = found.take()
        if not line.capacity.open_files:
            return None
        var charged = line.booked(booked)
        if not charged.is_shape():
            return None
        return _over(
            RefusalKind.BookedOpenFiles,
            line.booking.open_files,
            charged.open_files,
            line.capacity.open_files.value(),
        )

    def full_refusal(self, host: HostId, booked: Booked) -> Optional[Refusal]:
        """Why `host` has no room for `booked`, as this ledger holds it, when
        the bookings it holds say why: by memory (`Room.memory_refusal`), else
        by open files (`Room.open_files_refusal`). None when neither does."""
        var memory = self.memory_refusal(host, booked)
        if memory:
            return memory
        return self.open_files_refusal(host, booked)

    def cpu_free_for(self, needs: Needs) -> Bool:
        """Whether a host of the ledger has room on its booked CPU for a job
        that needs `needs`, by the CPU alone: for a share, a host no allocation
        books whole whose bookings leave the CPU the share asks for; for the
        whole host, a host that books nothing. A host with no capacity is not
        in the ledger and never has."""
        return self.cpu_free_among(needs, List[HostId]())

    def cpu_free_among(self, needs: Needs, left_out: List[HostId]) -> Bool:
        """`Room.cpu_free_for` over the hosts of the ledger that `left_out`
        (a sorted set of hosts) does not name."""
        for i in range(len(self.lines)):
            if set_contains(left_out, self.lines.key_at(i)):
                continue
            var line = self.lines.value_at(i)
            if needs.is_whole_host():
                if line.booking.allocations == 0:
                    return True
            else:
                var asked = needs.resources().cpu_millis()
                if (
                    not line.booking.whole_host
                    and asked <= UInt64.MAX - line.booking.cpu_millis
                    and line.booking.cpu_millis + asked <= line.capacity.cpu_millis
                ):
                    return True
        return False

    def add(mut self, host: HostId, booked: Booked):
        """Adds a placement of `booked` on `host` to its sum, and takes one
        from its start limit."""
        var left = self.starts_left.get(host)
        if left:
            var count = left.value()
            if count > 0:
                count -= 1
            self.starts_left.insert(host.copy(), count)
        var found = self.lines.get(host)
        if found:
            var line = found.take()
            line.booking = _plus(line.booking, line.booked(booked))
            self.lines.insert(host.copy(), line^)


struct Pictured(Copyable, Movable):
    """The live allocations of each host as a pass decided from them: those of
    the job tables the pass read, and each one its own commits added since. A
    placement carries its host's to the store, which refuses it as `HostMoved`
    when the host holds an allocation not among them. `Pictured()` is the
    empty picture."""

    # Each host's live allocations, a sorted set.
    var hosts: OrderedMap[HostId, List[AllocationId]]

    def __init__(out self):
        """The picture of no host."""
        self.hosts = OrderedMap[HostId, List[AllocationId]]()

    @staticmethod
    def of(live: List[AllocationRecord]) -> Self:
        """The picture of `live`, the live allocations of the job tables a
        pass read."""
        var pictured = Self()
        for allocation in live:
            pictured.add(allocation)
        return pictured^

    def on(self, host: HostId) -> List[AllocationId]:
        """The live allocations of `host` in the picture: none for a host it
        holds none of."""
        var held = self.hosts.get(host)
        if held:
            return held.take()
        return List[AllocationId]()

    def add(mut self, allocation: AllocationRecord):
        """Adds `allocation`, which the pass committed, to its host's."""
        var held = self.on(allocation.host)
        _ = set_insert(held, allocation.allocation_id)
        self.hosts.insert(allocation.host.copy(), held^)
