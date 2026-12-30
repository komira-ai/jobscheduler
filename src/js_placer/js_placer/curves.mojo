# =============================================================================
# curves.mojo: the settings and the view of the live curve mode,
# `--placement-curves on`: which hosts book by curve, which of them book memory
# by the sum of each job's memory curve at its age, and what `/metrics` reads
# of it and of the memory shadow.
#
# The port of crates/js-sched-placer/src/curves.rs (the whole file).
#
# Differences from Rust:
#   - `BTreeSet<HostId>` is a sorted `List[HostId]` kept by `set_of` and
#     `set_contains`; `BTreeMap` is `js_sched.ordered.OrderedMap`.
#   - `TERM_OFFSETS_MS`, `RECORD_OFFSETS_MS`, `RecordResource::ALL` and
#     `RecordDefinition::ALL` are functions that build the list.
#   - `TermTotals`' value, Rust's `[u64; 2]`, is a `List[UInt64]` of two
#     numbers; `HostErrors`' `[Errors; 16]` is a `List[Errors]` of sixteen.
#   - `Errors.signed` and `Errors.absolute` are `Int128` and `UInt128`, summed
#     with `sat_add_i128` and `sat_add_u128`.
#   - `HostErrors.add` takes `resource`, `offset`, `definition`, `observed` and
#     `predicted` as five arguments, where Rust takes two tuples, and
#     `HostErrors.index` answers an `Optional[Int]`.
#   - `CurveHosts.new` and `MemoryCurveHosts.new` take a `List[HostId]` and
#     keep it as a set; the plain constructor keeps the list it is given.
#   - The enums are structs of a byte with `comptime` variants, ordered by the
#     byte, which is Rust's declaration order.
#   - `CurveView`, `MemoryShadowView` and `HostMemoryShadow` hold ordered maps
#     or optional sums, which have no equality here, so they carry none.
#   - Rust's `Default` of each struct is a constructor with no argument.
# =============================================================================

from js_sched.ordered import OrderedMap, set_contains, set_of
from js_types import HostId

from ._arith import sat_add, sat_add_i128, sat_add_u128
from .sizes_kind import KindCurves


struct CurveHosts(Copyable, Equatable, Movable):
    """The hosts whose jobs are booked by curve under `Curves.On`: those named,
    or every host when none is named."""

    var hosts: List[HostId]
    """The hosts named, sorted, each once."""

    def __init__(out self):
        """No host named: every host books by curve."""
        self.hosts = List[HostId]()

    def __init__(out self, var hosts: List[HostId]):
        """The hosts `hosts`, which are already sorted and each once."""
        self.hosts = hosts^

    @staticmethod
    def new(named: List[HostId]) -> Self:
        """The hosts `named` names; every host when it names none."""
        return Self(set_of(named))

    def books(self, host: HostId) -> Bool:
        """Whether `host` books by curve: it is named, or no host is."""
        return len(self.hosts) == 0 or set_contains(self.hosts, host)

    def __eq__(self, other: Self) -> Bool:
        return self.hosts == other.hosts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct MemoryCurveHosts(Copyable, Equatable, Movable):
    """The hosts whose memory is booked by the sum of each job's memory curve at
    its age under `Curves.On`, among the hosts that book CPU by curve: those
    named, or every host when none is named."""

    var hosts: List[HostId]
    """The hosts named, sorted, each once."""

    def __init__(out self):
        """No host named: every host books memory by curve."""
        self.hosts = List[HostId]()

    def __init__(out self, var hosts: List[HostId]):
        """The hosts `hosts`, which are already sorted and each once."""
        self.hosts = hosts^

    @staticmethod
    def new(named: List[HostId]) -> Self:
        """The hosts `named` names; every host when it names none."""
        return Self(set_of(named))

    def books(self, host: HostId) -> Bool:
        """Whether `host` books memory by its jobs' memory curves: it is named,
        or no host is."""
        return len(self.hosts) == 0 or set_contains(self.hosts, host)

    def named(self) -> List[HostId]:
        """The hosts named, in id order."""
        return self.hosts.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.hosts == other.hosts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct CurveSettings(Copyable, Equatable, Movable):
    """The settings of the live curve mode, read once at the server's start; by
    default, every host books by curve, and a class with no curve books its
    target class's when that has one, else its target kind class's, else its
    kind's when the kind has one (`KindCurves.On`)."""

    var hosts: CurveHosts
    """The hosts that book by curve."""
    var kinds: KindCurves
    """Whether a class with no curve, whose target class and target kind class
    have none, falls back to its kind's."""
    var memory_hosts: MemoryCurveHosts
    """The hosts, among those that book CPU by curve, whose memory is booked by
    the sum of each job's memory curve at its age; every such host by default."""

    def __init__(out self):
        """The defaults: every host, kind curves on."""
        self.hosts = CurveHosts()
        self.kinds = KindCurves.On
        self.memory_hosts = MemoryCurveHosts()

    def __init__(out self, var hosts: CurveHosts, kinds: KindCurves, var memory_hosts: MemoryCurveHosts):
        """The settings named."""
        self.hosts = hosts^
        self.kinds = kinds
        self.memory_hosts = memory_hosts^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.hosts == other.hosts
            and self.kinds == other.kinds
            and self.memory_hosts == other.memory_hosts
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct MemoryClassChecks(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How many classes with a profile pass each of the six checks of their
    memory curve, and all six; they measure the curves and gate none."""

    var scored: UInt64
    """Check 1: the memory profile scored 16 runs."""
    var shaped: UInt64
    """Check 2: the curve's error is at most 80% of the flat line's."""
    var held_out: UInt64
    """Check 3: none of the last 16 runs held more than its remaining maximum."""
    var exact_peak: UInt64
    """Check 4: none of the last 16 runs' exact peak passed its age-0 charge."""
    var series_whole: UInt64
    """Check 5: at least 12 of the last 16 runs recorded a whole memory series."""
    var spread: UInt64
    """Check 6: the 95th percentile of the kept runs' peaks is at most twice
    their median."""
    var all: UInt64
    """All six, and no run its host's memory ended above its booking among the
    last 16."""

    def __init__(out self):
        """Every count at zero."""
        self.scored = 0
        self.shaped = 0
        self.held_out = 0
        self.exact_peak = 0
        self.series_whole = 0
        self.spread = 0
        self.all = 0

    def __eq__(self, other: Self) -> Bool:
        return (
            self.scored == other.scored
            and self.shaped == other.shaped
            and self.held_out == other.held_out
            and self.exact_peak == other.exact_peak
            and self.series_whole == other.series_whole
            and self.spread == other.spread
            and self.all == other.all
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct ClassChecks(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How many classes with a profile pass each of the four checks of their CPU
    curve, and all four."""

    var scored: UInt64
    """Check 1: the profile scored 16 runs."""
    var shaped: UInt64
    """Check 2: the curve's error is at most 80% of the flat line's."""
    var calibrated: UInt64
    """Check 3: at most 3 of the last 16 scored runs overran their predicted
    peak."""
    var usable: UInt64
    """Check 4: at least 12 of the last 16 runs carried a usable CPU series."""
    var all: UInt64
    """All four."""

    def __init__(out self):
        """Every count at zero."""
        self.scored = 0
        self.shaped = 0
        self.calibrated = 0
        self.usable = 0
        self.all = 0

    def __eq__(self, other: Self) -> Bool:
        return (
            self.scored == other.scored
            and self.shaped == other.shaped
            and self.calibrated == other.calibrated
            and self.usable == other.usable
            and self.all == other.all
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct SumView(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A host's sum as a walk ended: what it is now, its largest total and where
    that is first reached."""

    var now: UInt64
    """The total now, `s = 0`: what the host is booked, readings' correction
    included."""
    var max: UInt64
    """The largest total over every offset."""
    var max_offset_ms: UInt64
    """The first offset the total is `max` at, in milliseconds from the walk."""

    def __init__(out self):
        """A sum of nothing."""
        self.now = 0
        self.max = 0
        self.max_offset_ms = 0

    def __eq__(self, other: Self) -> Bool:
        return (
            self.now == other.now
            and self.max == other.max
            and self.max_offset_ms == other.max_offset_ms
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


@fieldwise_init
struct HostMemoryShadow(Copyable, Movable):
    """One host's last reading and memory sum."""

    var measured_bytes: Optional[UInt64]
    """The memory the host's last reading showed in use, in bytes; none before
    its first."""
    var remaining_bytes: Optional[UInt64]
    """The largest total of the host's memory sum, in bytes, as the last walk
    ended; none while the host has no sum."""
    var judged: Optional[SumView]
    """The host's sum as the last walk ended, when the walk judges the host's
    memory by it (`Curves.On`); none for a host whose memory is booked by its
    flat bookings."""
    var no_swap: Bool
    """Whether the last walk refused the host every queued job for want of swap
    (`memory-no-swap`)."""

    def __init__(out self):
        """A host with no reading and no sum."""
        self.measured_bytes = Optional[UInt64]()
        self.remaining_bytes = Optional[UInt64]()
        self.judged = Optional[SumView]()
        self.no_swap = False


struct MemoryShadowView(Copyable, Movable):
    """What `/metrics` reads of the memory shadow under `--placement-curves
    shadow` and `on`: how each placement compared with what the host's memory
    sum would have done, each host's last reading and its sum. Every count is
    since the server started; nothing in it places a job."""

    var remaining_same: UInt64
    """Placements the memory sum would have made at the same walk."""
    var remaining_sooner: UInt64
    """Placements the memory sum would have made sooner."""
    var remaining_later: UInt64
    """Placements the memory sum would not have made: the job's curve did not
    fit the sum of the host it was placed on."""
    var remaining_sooner_ms: UInt64
    """The sum, over the placements counted in `remaining_sooner`, of the time
    from the first walk the job's curve fitted a host to the placement, in
    milliseconds."""
    var hosts: OrderedMap[HostId, HostMemoryShadow]
    """Each host's last reading and charge."""

    def __init__(out self):
        """Nothing counted, no host."""
        self.remaining_same = 0
        self.remaining_sooner = 0
        self.remaining_later = 0
        self.remaining_sooner_ms = 0
        self.hosts = OrderedMap[HostId, HostMemoryShadow]()


# How many offsets `term_offsets_ms` holds.
comptime TERM_OFFSETS_MS_LEN = 2


def term_offsets_ms() -> List[UInt64]:
    """How far ahead, in milliseconds, the running jobs' CPU terms of a curve
    host are added up (`TermTotals`): now and 60 s ahead, when the reading's
    correction has all but faded."""
    var offsets = List[UInt64]()
    offsets.append(0)
    offsets.append(60_000)
    return offsets^


struct TermSource(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The history a running job's CPU term on a curve host is read from
    (`ahead_of`). The variants are in Rust's declaration order, which is their
    order."""

    var _v: UInt8

    # Its own class's curve at its age.
    comptime Class = TermSource(0)
    # Its target class's curve at its age (its sibling actions'), or, when that
    # has kept none, its target kind class's (its target's actions of its kind):
    # its own class has kept no CPU run.
    comptime Target = TermSource(1)
    # Its kind's curve at its age: none of its own class, its target class and
    # its target kind class has kept a CPU run.
    comptime Kind = TermSource(2)
    # Its flat figure for 62 s: none of its classes has kept a CPU run, or it
    # has outlived every run of the one it is read by.
    comptime Flat = TermSource(3)
    # Its flat booking for its life: it named its CPU, or its record has not
    # been read.
    comptime Named = TermSource(4)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    def label(self) -> String:
        """The name `/metrics` labels the source by."""
        if self._v == 0:
            return "class"
        if self._v == 1:
            return "target"
        if self._v == 2:
            return "kind"
        if self._v == 3:
            return "flat"
        return "named"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the source's label."""
        writer.write(self.label())


# What a curve host's running jobs' CPU terms add up to, in millicores, by the
# history each is read from, at each of `term_offsets_ms()`: each term held to
# the host's cores, before what the scheduler holds beyond the jobs and the
# reading's correction. The value of an entry is exactly two numbers. A source
# no job is read from has no entry.
comptime TermTotals = OrderedMap[TermSource, List[UInt64]]

# How many offsets `record_offsets_ms` holds.
comptime RECORD_OFFSETS_MS_LEN = 4


def record_offsets_ms() -> List[UInt64]:
    """How far ahead, in milliseconds, each host's sum is predicted and later
    compared with what its readings showed (`Predictions`): now, 60 s, 300 s and
    900 s."""
    var offsets = List[UInt64]()
    offsets.append(0)
    offsets.append(60_000)
    offsets.append(300_000)
    offsets.append(900_000)
    return offsets^


struct RecordResource(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The resource a host's sum is predicted for."""

    var _v: UInt8

    # CPU, in millicores, against the host's newest window.
    comptime Cpu = RecordResource(0)
    # Memory, in bytes, against the host's reading of its jobs' memory.
    comptime Memory = RecordResource(1)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    @staticmethod
    def all() -> List[Self]:
        """Both resources, in the order `HostErrors` keeps them."""
        var out = List[Self]()
        out.append(Self.Cpu)
        out.append(Self.Memory)
        return out^

    def label(self) -> String:
        """The name `/metrics` labels the resource by."""
        if self._v == 0:
            return "cpu"
        return "memory"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v


struct RecordDefinition(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How a prediction of a host's total at an offset is read from the jobs'
    classes."""

    var _v: UInt8

    # The sum as placement once read it, for measuring: each point the weighted
    # mean over every kept run of the class that lasted as long as the job has,
    # a run that ended counting 0.
    comptime Ended0 = RecordDefinition(0)
    # The sum placement reads (`js_sizing.ClassCurve.at`): each point read over
    # only the runs that reached it, which leaves out the runs that ended (for
    # memory, the largest mean over the runs at least as long as one of them).
    comptime Survivor = RecordDefinition(1)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    @staticmethod
    def all() -> List[Self]:
        """Both definitions, in the order `HostErrors` keeps them."""
        var out = List[Self]()
        out.append(Self.Ended0)
        out.append(Self.Survivor)
        return out^

    def label(self) -> String:
        """The name `/metrics` labels the definition by."""
        if self._v == 0:
            return "ended0"
        return "survivor"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v


@fieldwise_init
struct Errors(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What the predictions of one resource at one offset by one definition met:
    how much was read beyond what was predicted, summed with its sign, summed
    without it, and how many pairs."""

    var signed: Int128
    """The sum over the pairs of what was read less what was predicted."""
    var absolute: UInt128
    """The sum over the pairs of the distance between what was read and what was
    predicted."""
    var pairs: UInt64
    """The pairs."""

    def __init__(out self):
        """No pair counted."""
        self.signed = 0
        self.absolute = 0
        self.pairs = 0

    def add(mut self, observed: UInt64, predicted: UInt64):
        """Counts one pair: what was `observed` against what was `predicted`."""
        var error = Int128(observed) - Int128(predicted)
        var distance = UInt128(error) if error >= 0 else UInt128(-error)
        self.signed = sat_add_i128(self.signed, error)
        self.absolute = sat_add_u128(self.absolute, distance)
        self.pairs = sat_add(self.pairs, 1)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.signed == other.signed
            and self.absolute == other.absolute
            and self.pairs == other.pairs
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct HostErrors(Copyable, Movable):
    """One host's `Errors`, for each resource, offset of `record_offsets_ms()`
    and definition: sixteen of them."""

    var _errors: List[Errors]

    def __init__(out self):
        """No pair counted anywhere."""
        self._errors = List[Errors]()
        for _ in range(16):
            self._errors.append(Errors())

    @staticmethod
    def index(resource: RecordResource, offset: Int, definition: RecordDefinition) -> Optional[Int]:
        """Where the figures of `resource` at the offset numbered `offset` by
        `definition` are kept; none for an offset not in `record_offsets_ms()`."""
        if offset < 0 or offset >= RECORD_OFFSETS_MS_LEN:
            return None
        return Optional[Int](Int(resource._v) * 8 + offset * 2 + Int(definition._v))

    def of(self, resource: RecordResource, offset: Int, definition: RecordDefinition) -> Errors:
        """What the predictions of `resource` at the offset numbered `offset` in
        `record_offsets_ms()`, read by `definition`, met; nothing for an offset
        not in it."""
        var at = Self.index(resource, offset, definition)
        if not at:
            return Errors()
        return self._errors[at.value()]

    def add(
        mut self,
        resource: RecordResource,
        offset: Int,
        definition: RecordDefinition,
        observed: UInt64,
        predicted: UInt64,
    ):
        """Counts a pair, what was `observed` against what was `predicted`, in
        the figures of `resource` at the offset numbered `offset` by
        `definition`. A pair at an offset not in `record_offsets_ms()` is not
        counted."""
        var at = Self.index(resource, offset, definition)
        if at:
            self._errors[at.value()].add(observed, predicted)


# What each host's predictions of its sum later met, since the server started:
# at each walk, a host with a sum and a reading keeps what the sum says it holds
# now, 60 s, 300 s and 900 s ahead (`record_offsets_ms()`), by each
# `RecordDefinition`; the host's first reading at or after the moment, if it is
# at most 15 s after it, is compared with them. Nothing in it places, refuses or
# charges a job.
comptime Predictions = OrderedMap[HostId, HostErrors]


struct CurveView(Copyable, Movable):
    """What `/metrics` reads of the curve mode: how many classes book their curve
    and how many book flat, how many pass each of the four checks, each curve
    host's sum at the last walk, and what the predictions of each host's sums
    later met. Under `Curves.Shadow` the classes are counted and no host has a
    sum, as nothing is booked by curve; none is read under `Curves.Off`."""

    var curve_classes: UInt64
    """Classes whose CPU profile has kept a run, which book their curve under
    `Curves.On`; a kind's profile counts as the class it is keyed as."""
    var flat_classes: UInt64
    """Classes with a profile that has kept no CPU run, which book their flat
    number."""
    var checks: ClassChecks
    """How many classes with a profile pass each of the four checks, which
    measure their curves and gate none of them."""
    var host_peaks: OrderedMap[HostId, UInt64]
    """The largest total of each curve host's sum, in millicores, as the last
    walk found it; empty under `Curves.Shadow`. It is `SumView.max` of
    `host_sums`, kept as its own map for the metric
    `js_host_cpu_booked_peak_millicores`."""
    var host_sums: OrderedMap[HostId, SumView]
    """Each curve host's sum as the last walk ended; empty under
    `Curves.Shadow`."""
    var host_terms: OrderedMap[HostId, TermTotals]
    """What each curve host's running jobs' CPU terms add up to as the last walk
    began, by the history each is read from; empty under `Curves.Shadow`."""
    var predictions: Predictions
    """What each host's predictions of its CPU and memory sums met."""
    var memory_curve_classes: UInt64
    """Classes whose memory profile has kept a run, whose running jobs are read
    by their class's curve at their age on the hosts
    `CurveSettings.memory_hosts` books under `Curves.On`."""
    var memory_flat_classes: UInt64
    """Classes with a profile that has kept no memory run, whose jobs are
    charged their flat memory booking."""
    var memory_checks: MemoryClassChecks
    """How many classes with a profile pass each of the six memory checks, which
    measure their memory curves and gate none of them."""

    def __init__(out self):
        """Nothing counted, no host."""
        self.curve_classes = 0
        self.flat_classes = 0
        self.checks = ClassChecks()
        self.host_peaks = OrderedMap[HostId, UInt64]()
        self.host_sums = OrderedMap[HostId, SumView]()
        self.host_terms = OrderedMap[HostId, TermTotals]()
        self.predictions = Predictions()
        self.memory_curve_classes = 0
        self.memory_flat_classes = 0
        self.memory_checks = MemoryClassChecks()
