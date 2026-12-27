# =============================================================================
# admission/head.mojo: the head-of-queue headroom reservation: when a blocked
# request could start on a worker.
#
# The port of crates/js-sched/src/admission/head.rs. `Ratio`, `binding` and
# `start_time`, crate-private in Rust, are public here: Mojo has no crate
# privacy, and the scheduler of a later step calls them.
#
# Departures from Rust, none of them in behaviour:
#   - The tuples of the signatures are named arguments and structs: `binding`
#     takes the four numbers, `start_time` the two caps and the two needs, and
#     the leases are `LeaseCharge`s.
#   - The map `ends: BTreeMap<LeaseId, Option<u64>>` is a list of `LeaseEnd`s;
#     a lease missing from the list has no entry, and the first entry of a
#     lease wins.
#   - The saturating 128-bit product of Rust's `Ord for Ratio` is a plain
#     product: both operands come from a `UInt64`, so it is below 2^128 and
#     never saturates.
# =============================================================================

from js_types.sched import LeaseId

from .ledger import LeaseCharge
from .totals import Left


struct Ratio(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable):
    """`num / den`, compared exactly."""

    var _num: UInt128
    var _den: UInt128

    def __init__(out self, *, _num: UInt128, _den: UInt128):
        self._num = _num
        self._den = _den

    @staticmethod
    def new(num: UInt64, den: UInt64) -> Self:
        """`num / den`; a resource the worker has none of (`den` 0) is one it
        cannot be short of, so its ratio is 0."""
        if den == 0:
            return Self(_num=0, _den=1)
        return Self(_num=UInt128(num), _den=UInt128(den))

    def _left_side(self, other: Self) -> UInt128:
        return self._num * other._den

    def _right_side(self, other: Self) -> UInt128:
        return other._num * self._den

    def __eq__(self, other: Self) -> Bool:
        return self._left_side(other) == self._right_side(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        return self._left_side(other) < self._right_side(other)

    def __le__(self, other: Self) -> Bool:
        return self._left_side(other) <= self._right_side(other)

    def __gt__(self, other: Self) -> Bool:
        return self._left_side(other) > self._right_side(other)

    def __ge__(self, other: Self) -> Bool:
        return self._left_side(other) >= self._right_side(other)


def binding(
    cpu_num: UInt64, cpu_den: UInt64, mem_num: UInt64, mem_den: UInt64
) -> Ratio:
    """The binding ratio of a worker for a request: `max((L_cpu + p) / C_cpu,
    (L_mem + m) / C_mem)`, the larger of the shares of CPU and of memory the
    worker would be at with the request on it."""
    var cpu = Ratio.new(cpu_num, cpu_den)
    var mem = Ratio.new(mem_num, mem_den)
    if cpu > mem:
        return cpu
    return mem


@fieldwise_init
struct LeaseEnd(Copyable, Movable, Equatable):
    """The end of one lease, in farm milliseconds, or none when it is not
    known. One entry of the map from lease to end that `start_time` reads; a
    lease missing from the list has no entry, and the first entry of a lease
    wins."""

    var lease: LeaseId
    var end: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return self.lease == other.lease and self.end == other.end

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def _sat_add(a: UInt64, b: UInt64) -> UInt64:
    if b <= UInt64.MAX - a:
        return a + b
    return UInt64.MAX


def _sat_sub(a: UInt64, b: UInt64) -> UInt64:
    if a >= b:
        return a - b
    return 0


# One lease's charge and the instant it is released.
struct _Release(Copyable, Movable):
    var end: UInt64
    var cpu: UInt64
    var mem: UInt64

    def __init__(out self, end: UInt64, cpu: UInt64, mem: UInt64):
        self.end = end
        self.cpu = cpu
        self.mem = mem

    # Rust sorts the tuple `(end, cpu, mem)` ascending.
    def before(self, other: Self) -> Bool:
        if self.end != other.end:
            return self.end < other.end
        if self.cpu != other.cpu:
            return self.cpu < other.cpu
        return self.mem < other.mem


# The index of the first entry of `lease` in `ends`, or -1 when it has none.
def _entry_of(lease: LeaseId, ends: List[LeaseEnd]) -> Int:
    for i in range(len(ends)):
        if ends[i].lease == lease:
            return i
    return -1


def start_time(
    left: Left,
    leases: List[LeaseCharge],
    ends: List[LeaseEnd],
    cpu_cap: UInt64,
    mem_cap: UInt64,
    need_cpu: UInt64,
    need_mem: UInt64,
    now: UInt64,
) -> Optional[UInt64]:
    """The first instant (farm milliseconds, no earlier than `now`) at which a
    lease that needs `need_cpu` (cores, in millicores) and `need_mem` (bytes)
    fits on a worker, against the caps `cpu_cap` and `mem_cap`: the left side
    `left` with the charge of each lease in `leases` taken off at that lease's
    end in `ends`. The measured load and working set of `left` stay as they
    are. A lease whose end is in the past is released at `now` (the
    scheduler's own lease ends never are: it reads such a lease as ending a
    minute from now); a lease with no end in `ends` is never released. Empty
    when the lease does not fit even after every lease with an end is
    released.

    The fit is the flat predicate: the CPU and memory caps against the left
    side. It does not model the horizon curves, the flat-memory guard or the
    cold cap. Those limits can only make the real start later, so in the cap
    dimension the start time here is a lower bound of the start the full
    predicate allows. It is a lower bound in that dimension only: the measured
    load and working set are held constant, so if the real measured load
    falls, the real start can come earlier than projected. Backfill that fits
    the projected tail (`fits_in_tail`: end no later than the start) can then
    delay the head by up to that gap. The delay is bounded by the gap and is
    not starvation: the work admitted ends by the projected start.

    Among heads whose start time is unknown or equal, the caller ranks by the
    binding ratio, which keeps the order the hold had before start times."""
    var releases = List[_Release]()
    for charge in leases:
        var index = _entry_of(charge.lease, ends)
        if index < 0:
            continue
        var end = ends[index].end
        if not end:
            continue
        var at_end = end.value()
        if at_end < now:
            at_end = now
        var release = _Release(at_end, charge.cpu_millis, charge.memory_bytes)
        # Insert after every release that is not after it: sorted ascending.
        var place = len(releases)
        while place > 0 and release.before(releases[place - 1]):
            place -= 1
        releases.insert(place, release^)
    var freed_cpu = UInt64(0)
    var freed_mem = UInt64(0)
    var next = 0
    var at = now
    while True:
        while next < len(releases) and releases[next].end <= at:
            freed_cpu = _sat_add(freed_cpu, releases[next].cpu)
            freed_mem = _sat_add(freed_mem, releases[next].mem)
            next += 1
        # What stays when the leases are gone is the measured load and working
        # set.
        var cpu = max(_sat_sub(left.cpu, freed_cpu), left.measured)
        var mem = max(_sat_sub(left.mem, freed_mem), left.working_set)
        var cpu_fits = _sat_add(cpu, need_cpu) <= cpu_cap
        var mem_fits = _sat_add(mem, need_mem) <= mem_cap
        if cpu_fits and mem_fits:
            return Optional[UInt64](at)
        if next >= len(releases):
            return Optional[UInt64]()
        at = releases[next].end
