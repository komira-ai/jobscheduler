# =============================================================================
# curve_room_book.mojo: what the live curve mode keeps beside the scheduler:
# the live jobs as the host tables charge them, how each ended, the CPU curve of
# a queued job, the curve host's table and fill, and where a job's CPU fits.
#
# The port of the types of crates/js-sched-placer/src/curve_room.rs (`LiveJob`,
# `Ended`, `Shaped`, `KindCurve`, `CurveBook`, `Curved`, `Granted`, `CpuStart`,
# `leaves_cpu`, `leaves_memory`, `scale`) and of `Fill` and its `HostTable.fill`
# of crates/js-sched-placer/src/curve_fill.rs.
#
# A host the settings book by curve has, for each walk, a table over
# `js_sizing.HostSum`: the exact sum, to the millisecond, of its jobs' step
# functions. The book holds the live allocations of the job table with what the
# engine read of their jobs, the tables of the walk under way and the tables
# held for a job that waits, the curves the walk has read, the hosts the walk
# was offered, each curve host's sum as the last walk ended, what the live
# jobs' terms added up to, the queued jobs logged under shadow, the oldest
# queued job's watch and what each job placed in the walk was predicted.
#
# A job's fill of a host is the larger of the share of the host's CPU limit its
# sum would take at its fullest with the job and the share of its schedulable
# memory its memory sum would take; a fill is compared exactly, as a fraction.
#
# Differences from Rust:
#
#   - Public here: Mojo has no crate privacy, so the fields of `CurveBook` and
#     `Fill` are public. `Fitted`, the private result of one Rust method of
#     `impl Engine`, is not here.
#   - `BTreeMap` is `js_sched.ordered.OrderedMap`; `BTreeSet<JobId>` is a sorted
#     `List[JobId]` kept by `set_insert` and `set_contains`; the walked hosts
#     (a `BTreeSet<HostId>` with a time, a pair in Rust) are `walked_hosts` and
#     `walked_at`.
#   - `Ended` is a struct with a tag and the payload of `ByHost`; `Ended.of`
#     answers an `Optional[Ended]`.
#   - `Curved.hosts` and `Curved.rest` hold owned host ids, where Rust borrows
#     them; `Granted` is a struct of the lease and its worker, where Rust has a
#     pair; `CpuStart` is a struct with a tag and the `At` start.
#   - `scale` is `_arith.scale`: the product is worked in 128 bits and held at
#     `UInt64.MAX`; `Ended.of` never divides by 0 (the ran time is at least 1).
#   - `Fill` is ordered by the cross products of its fields as `u128` values; its
#     `HostTable.fill` is the free function `fill_of_table`.
# =============================================================================

from js_jobs import AllocationId, JobRecord, JobState
from js_sched.ordered import OrderedMap
from js_sizing import JobCurve, Key
from js_types import HostId, JobId, Prediction, Slots
from js_types.sched import FarmTime, LeaseId, WorkerId

from ._arith import sat_sub, scale
from .curve_table import HostTable
from .curves import SumView, TermTotals
from .oldest import OldestWatch
from .sizes_base import millis
from .sizes_mean import MeanKeys
from .sizes_profile_ahead import CurveCache


struct Ended(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How a job whose allocation is not freed yet ended: `Ended.ByHost`, its
    host reported that its process ended (it uses no CPU any more, and is no
    term of its host's CPU sum), or `Ended.Unconfirmed`, any other end
    (cancelled, lost, its host silent, not started): its container may still
    run, and it stays charged until its allocation is freed."""

    var _by_host: Bool
    var at_ms: UInt64
    """`ByHost`: when the store recorded the end, in milliseconds since the
    epoch; 0 for `Unconfirmed`."""
    var mean_millis: UInt64
    """`ByHost`: the mean CPU of its run in millicores, its measured CPU time
    over the time from its start to its end; 0 when its host reported no usage
    or its start is not known, and for `Unconfirmed`."""

    def __init__(out self, *, by_host: Bool, at_ms: UInt64, mean_millis: UInt64):
        """The end of kind `by_host` (use `ByHost` or `Unconfirmed`)."""
        self._by_host = by_host
        self.at_ms = at_ms
        self.mean_millis = mean_millis

    @staticmethod
    def ByHost(at_ms: UInt64, mean_millis: UInt64) -> Self:
        """Its host reported that its process ended at `at_ms`, after a run of
        mean CPU `mean_millis`."""
        return Self(by_host=True, at_ms=at_ms, mean_millis=mean_millis)

    @staticmethod
    def Unconfirmed() -> Self:
        """Any other end."""
        return Self(by_host=False, at_ms=0, mean_millis=0)

    def is_by_host(self) -> Bool:
        """Whether this is `ByHost`."""
        return self._by_host

    @staticmethod
    def of(job: JobRecord) -> Optional[Self]:
        """How `job` ended, by its record; none while it has not."""
        if not job.state.is_ended():
            return Optional[Self]()
        # These two states are only ever an end the host reported.
        var reported = job.state == JobState.Succeeded or job.state == JobState.Failed
        if not (reported and Bool(job.ended_at)):
            return Optional[Self](Self.Unconfirmed())
        var at_ms = millis(job.ended_at.value().ns)
        var mean = UInt64(0)
        if job.result and job.started_at:
            ref result = job.result.value()
            if result.usage:
                var started = millis(job.started_at.value().ns)
                var ran = sat_sub(at_ms, started)
                if ran < 1:
                    ran = 1
                mean = scale(millis(result.usage.value().cpu_time_ns), 1000, ran)
        return Optional[Self](Self.ByHost(at_ms, mean))

    def __eq__(self, other: Self) -> Bool:
        return (
            self._by_host == other._by_host
            and self.at_ms == other.at_ms
            and self.mean_millis == other.mean_millis
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct LiveJob(Copyable, Movable):
    """A live allocation on a host, as the host's table charges it, and as the
    memory shadow projects it."""

    var allocation: AllocationId
    """The allocation, so a job placed again is read again."""
    var host: HostId
    """Its host."""
    var flat_millis: UInt64
    """What its allocation books, in millicores: its flat number."""
    var memory_bytes: UInt64
    """What its allocation books of memory, in bytes: its flat memory booking."""
    var cpu_keys: Optional[MeanKeys]
    """The keys of its class, target class and kind, once its record is read,
    when it left its CPU at 0 (`leaves_cpu`): it is read by its class's curve
    at its age, its target class's while its class has none, or under
    `--placement-kind-curves on` its kind's while neither has one. A job that
    named its CPU, or whose record is unread, is charged its flat number for its
    life (`FOR_LIFE_MS`), as it was booked."""
    var memory_key: Optional[Key]
    """Its class, once its record is read, when it left its memory at 0
    (`leaves_memory`): the memory shadow projects it by its class's memory
    curve. A job that named its memory is projected at its flat memory
    booking."""
    var mean_keys: Optional[MeanKeys]
    """What its memory curve and its flat memory figure are read from, once its
    record is read, when it left its memory at 0: its host's memory sum reads
    it."""
    var started_ms: Optional[UInt64]
    """When it started, in milliseconds since the epoch, once it has."""
    var ended: Optional[Ended]
    """How it ended, once its record is read to have, while its allocation is
    not freed yet."""

    def __init__(
        out self,
        var allocation: AllocationId,
        var host: HostId,
        flat_millis: UInt64,
        memory_bytes: UInt64,
        var cpu_keys: Optional[MeanKeys],
        var memory_key: Optional[Key],
        var mean_keys: Optional[MeanKeys],
        started_ms: Optional[UInt64],
        ended: Optional[Ended],
    ):
        """A live allocation `allocation` on `host`, booking `flat_millis` and
        `memory_bytes`, with what the engine read of its job."""
        self.allocation = allocation^
        self.host = host^
        self.flat_millis = flat_millis
        self.memory_bytes = memory_bytes
        self.cpu_keys = cpu_keys^
        self.memory_key = memory_key^
        self.mean_keys = mean_keys^
        self.started_ms = started_ms
        self.ended = ended


struct Shaped(Copyable, Movable):
    """The CPU curve of a queued job whose class has one, or whose kind has one
    under `--placement-kind-curves on`."""

    var curve: JobCurve
    """What the job is predicted to use from its start, in millicores, from the
    curve of its class at age 0; not yet held to a host's cores."""

    def __init__(out self, var curve: JobCurve):
        """The shape of a job read by `curve`."""
        self.curve = curve^


struct KindCurve(Copyable, Movable):
    """The curve of a queued job's kind, when its class and target class have no
    curve and its kind has one, for the prediction its placement keeps."""

    var name: String
    """The kind's name, its `size-fallback` label."""
    var slots: Slots
    """What the kind's curve predicts at each slot, in millicores, in the slots
    of a prediction."""

    def __init__(out self, var name: String, var slots: Slots):
        """The kind `name` whose curve predicts `slots`."""
        self.name = name^
        self.slots = slots^


struct CurveBook(Movable):
    """What the live curve mode keeps beside the scheduler. `CurveBook()` is the
    Rust `Default`: nothing live, no table."""

    var live: OrderedMap[JobId, LiveJob]
    """The live allocations of the job table on hosts, as of the last pass, with
    what the engine read of their jobs."""
    var tables: OrderedMap[HostId, HostTable]
    """The table of each curve host of the walk under way, or of the last walk."""
    var held: OrderedMap[HostId, HostTable]
    """Each curve host of the walk under way held for a job that waits, its
    table with that job's CPU curve in it from its expected start: what a job
    behind it is judged by there. `/metrics` and the predictions read
    `tables`."""
    var curves: CurveCache
    """The curves the walk under way has read, so a class's runs are weighed
    once at its time."""
    var walked_hosts: List[HostId]
    """The hosts the walk under way, or the last walk, was offered (a sorted
    set)."""
    var walked_at: FarmTime
    """When the walk under way, or the last walk, ran."""
    var sums: OrderedMap[HostId, SumView]
    """Each curve host's sum as the last walk ended: its total now, the largest
    total it reaches ahead and where."""
    var terms: OrderedMap[HostId, TermTotals]
    """What each curve host's live jobs' terms added up to as the last walk
    began, by the history each is read from."""
    var shadowed: List[JobId]
    """Under `Curves.Shadow`, the queued jobs logged as placed by their curve
    while the flat placement placed them nowhere: logged once while they wait,
    until placed or gone from the queue (a sorted set)."""
    var oldest: OldestWatch
    """The oldest queued job of the pass and what the walk found of its CPU room
    on the tables."""
    var predictions: OrderedMap[JobId, Prediction]
    """What each job placed in the walk under way was predicted, kept until the
    walk hands the placements to their commits."""

    def __init__(out self):
        """Nothing live, no table."""
        self.live = OrderedMap[JobId, LiveJob]()
        self.tables = OrderedMap[HostId, HostTable]()
        self.held = OrderedMap[HostId, HostTable]()
        self.curves = CurveCache()
        self.walked_hosts = List[HostId]()
        self.walked_at = FarmTime.default()
        self.sums = OrderedMap[HostId, SumView]()
        self.terms = OrderedMap[HostId, TermTotals]()
        self.shadowed = List[JobId]()
        self.oldest = OldestWatch()
        self.predictions = OrderedMap[JobId, Prediction]()


def leaves_cpu(job: JobRecord) -> Bool:
    """Whether the queued `job` leaves its CPU at 0, to be sized from its
    class's history: a job that names its CPU books it flat, and one that books
    the whole host books none."""
    if job.spec.needs.is_shape():
        return job.spec.needs.resources().cpu_millis() == 0
    return False


def leaves_memory(job: JobRecord) -> Bool:
    """Whether the queued `job` leaves its memory at 0, to be sized from its
    class's history: a job that names its memory is projected at it, and one
    that books the whole host is not projected."""
    if job.spec.needs.is_shape():
        return job.spec.needs.resources().memory_bytes() == 0
    return False


struct Curved(Movable):
    """The hosts of a round that the curve rule leaves, and the booked CPU the
    pack limit reads on each curve host among them."""

    var hosts: List[HostId]
    """The hosts to place on first: the plain hosts and the curve host the job
    fits best; only that curve host when it books a curve and its curve fits
    one."""
    var rest: List[HostId]
    """The hosts held back from `hosts`: the plain hosts when the job's curve
    fits a curve host, and the curve hosts it fits other than its best fit; tried
    with them when none of those takes the job. Empty when nothing was held
    back."""
    var judged: OrderedMap[WorkerId, UInt64]
    """For each curve host the job fits, the fullest the host's sum gets with
    the job added (`HostTable.fullest`)."""

    def __init__(out self, var hosts: List[HostId], var rest: List[HostId], var judged: OrderedMap[WorkerId, UInt64]):
        """The round's `hosts`, the `rest` held back and the `judged` fullest
        sums."""
        self.hosts = hosts^
        self.rest = rest^
        self.judged = judged^


@fieldwise_init
struct Granted(Copyable, Equatable, Movable):
    """A lease the scheduler granted, and the worker it is on."""

    var lease: LeaseId
    """The lease."""
    var worker: WorkerId
    """The worker it is on."""

    def __eq__(self, other: Self) -> Bool:
        return self.lease == other.lease and self.worker == other.worker

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct CpuStart(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """Where a job's CPU fits a host: `CpuStart.NotCurved`, the host is no curve
    host of the walk and nothing tells when its CPU has room; `CpuStart.Never`,
    a curve host whose sum has no start from which the job fits, even with every
    job ended; `CpuStart.At`, the first start, in milliseconds from now, from
    which the job fits."""

    var _v: UInt8
    var start_ms: UInt64
    """`At`: the first start, in milliseconds from now; 0 for the others."""

    @staticmethod
    def NotCurved() -> Self:
        """The host is no curve host of the walk."""
        return Self(_v=0, start_ms=0)

    @staticmethod
    def Never() -> Self:
        """A curve host whose sum has no start from which the job fits."""
        return Self(_v=1, start_ms=0)

    @staticmethod
    def At(start_ms: UInt64) -> Self:
        """The job fits from `start_ms` from now."""
        return Self(_v=2, start_ms=start_ms)

    def is_not_curved(self) -> Bool:
        """Whether this is `NotCurved`."""
        return self._v == 0

    def is_never(self) -> Bool:
        """Whether this is `Never`."""
        return self._v == 1

    def is_at(self) -> Bool:
        """Whether this is `At`."""
        return self._v == 2

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v and self.start_ms == other.start_ms

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Fill(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable):
    """`used / limit`, compared exactly; a limit of 0 is taken as 1."""

    var used: UInt64
    """The part of the limit taken."""
    var limit: UInt64
    """The limit, at least 1."""

    def __init__(out self, used: UInt64, limit: UInt64):
        """`used` of `limit`; a limit of 0 is taken as 1."""
        self.used = used
        self.limit = limit if limit > 1 else UInt64(1)

    @staticmethod
    def new(used: UInt64, limit: UInt64) -> Self:
        """`used` of `limit`; a limit of 0 is taken as 1."""
        return Self(used, limit)

    def _cmp(self, other: Self) -> Int:
        # `a / b` against `c / d`, with `b` and `d` above 0, is `a * d` against
        # `c * b`; a product of two `UInt64`s fits a `UInt128`.
        var left = UInt128(self.used) * UInt128(other.limit)
        var right = UInt128(other.used) * UInt128(self.limit)
        if left < right:
            return -1
        if left > right:
            return 1
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0


def fill_of_table(table: HostTable, term: JobCurve) -> Fill:
    """The share of the host's limit its sum takes at its fullest with `term`
    added (`HostTable.fullest`)."""
    return Fill(table.fullest(term), table.limit())
