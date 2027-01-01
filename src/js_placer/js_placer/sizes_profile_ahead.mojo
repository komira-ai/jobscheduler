# =============================================================================
# sizes_profile_ahead.mojo: what a job's class says of the job, the types and
# the pure functions: the constants, `Resource`, `Ahead`, the `CurveCache` a
# walk reads its curves into, `followed_by`, `source_of` and `prediction_slots`.
#
# The port of `crates/js-sched-placer/src/sizes_profile_ahead.rs`: the types and
# the three free functions (lines 49-110 and 295-345). The `impl JobSizes`
# block of that file (`ahead_of`, `kind_curve_of`, `curve_key`, `load`,
# `class_curve_of`, `flat_cpu_of`) is `sizes_profile_ahead_on.mojo`; this module
# never imports `JobSizes`.
#
# The term of a job is its class's curve read from the job's age
# (`js_sizing.ClassCurve.at`): at each moment, over the kept runs still running
# then, weighted by how recently each ended, their mean for CPU and, for memory,
# the largest mean over the runs at least as long as one of them. A job with no curve is
# charged its flat figure for `FLAT_TERM_MS` (`Ahead.term`).
#
# A class whose profile keeps no memory run but whose runs measured a memory
# figure (`measured_memory`) ends the memory chain where it stands: no class
# after it is read, and a job with no curve before it is charged, as its flat
# figure, the most that class's last 32 runs measured, held at the most memory a
# host has, with no margin.
#
# Differences from Rust:
# - `Resource` is a struct of one byte with the constants `Resource.Cpu` and
#   `Resource.Memory` (it orders Cpu before Memory, as the derived `Ord` does).
# - The `BTreeMap<(Key, Resource), Option<ClassCurve>>` of `CurveCache` is an
#   `OrderedMap[CurveKey, Optional[ClassCurve]]`; `CurveKey` is the tuple.
#   `CurveCache.get` answers a copy of the curve, not a borrow, and the Rust
#   field `ended0` is `_ended0` beside the method `ended0` (read by
#   `is_ended0`). `holds` and `put` are the `contains_key` and `entry` the
#   Rust `JobSizes::load` calls on the map.
# - `followed_by` takes its curves by borrow and answers a new curve; Rust took
#   `near` by value.
# - `prediction_slots` takes `curve` by borrow and answers an `Optional[Slots]`.
# =============================================================================

from js_sizing import ClassCurve, HostSum, JobCurve, JobTerm, Key, Step
from js_types import PREDICTION_SLOTS, Slots

from js_placer.curves import TermSource
from js_placer.sizes_mean import MeanKeys
from js_sched.ordered import OrderedMap

comptime FLAT_TERM_MS: UInt64 = 62_000
"""How long a job with no CPU curve is charged its flat CPU, in milliseconds:
as long as a reading of the host carries what its jobs do not account for (the
span of the fade, 62 s). A job with no memory curve is charged its flat memory
for as long as it runs."""

comptime PREDICTION_SLOT_MS: UInt64 = 2_000
"""The milliseconds one of the first 64 slots of a stored prediction covers."""


struct Resource(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The resource a class's curve is read as."""

    var _v: UInt8

    comptime Cpu = Resource(0)
    """CPU, in millicores."""
    comptime Memory = Resource(1)
    """Memory, in bytes."""

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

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


def _same_curve(a: Optional[JobCurve], b: Optional[JobCurve]) -> Bool:
    """Whether two optional curves are both none or hold equal curves."""
    if Bool(a) != Bool(b):
        return False
    if not a:
        return True
    return a.value() == b.value()


struct Ahead(Copyable, Equatable, Movable):
    """What a job's class says of the job's term of one resource
    (`ahead_of`)."""

    var curve: Optional[JobCurve]
    """The job's curve from the class's: none when the class has no curve or
    the job has outlived every run it keeps; empty for a job as old as the
    longest of them (its term is 0)."""
    var has_run: Bool
    """Whether the class has a curve: a kept run of the resource, its own, its
    target class's, its target kind class's or (under `KindCurves.On`) its
    kind's."""
    var flat: UInt64
    """What the job is charged flat when it has no curve: in millicores for
    CPU, in bytes for memory."""
    var source: TermSource
    """The class `curve` is read from now, `TermSource.Flat` when the job has
    no curve."""

    def __init__(out self, var curve: Optional[JobCurve], has_run: Bool, flat: UInt64, source: TermSource):
        """An answer of these four parts."""
        self.curve = curve^
        self.has_run = has_run
        self.flat = flat
        self.source = source

    def term(self) -> JobCurve:
        """The job's term: its curve, or its flat figure for `FLAT_TERM_MS`
        when it has none."""
        if self.curve:
            return self.curve.value().copy()
        return JobCurve.held(self.flat, FLAT_TERM_MS)

    def __eq__(self, other: Self) -> Bool:
        return (
            _same_curve(self.curve, other.curve)
            and self.has_run == other.has_run
            and self.flat == other.flat
            and self.source == other.source
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other


@fieldwise_init
struct CurveKey(Comparable, Copyable, Equatable, Movable):
    """The key of a cached curve: a class and the resource it is read as."""

    var key: Key
    """The class."""
    var resource: Resource
    """The resource."""

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.resource == other.resource

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.key == other.key:
            return self.resource < other.resource
        return self.key < other.key

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


@fieldwise_init
struct _ReadKey(Comparable, Copyable, Equatable, Movable):
    """The key of a curve read from a cached class curve: the class and resource, the age it is read at and how it is read."""

    var curve: CurveKey
    var age_ms: UInt64
    var ended0: Bool

    def __eq__(self, other: Self) -> Bool:
        return self.curve == other.curve and self.age_ms == other.age_ms and self.ended0 == other.ended0

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self.curve != other.curve:
            return self.curve < other.curve
        if self.age_ms != other.age_ms:
            return self.age_ms < other.age_ms
        return (not self.ended0) and other.ended0

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other


struct CurveCache(Copyable, Movable):
    """The curves a walk has read, so that a class's runs are weighed once for
    all of its jobs at one farm time; a cache is emptied when the history or
    the farm time changes (a walk starts one)."""

    var _curves: OrderedMap[CurveKey, Optional[ClassCurve]]
    # The curves `read_at` has worked out from the cached ones, by class, resource, age and way of reading: a curve is read
    # from the same class curve alike each time, so the walk's jobs of one class share one reading.
    var _reads: OrderedMap[_ReadKey, Optional[JobCurve]]
    var _ended0: Bool

    def __init__(out self):
        """An empty cache that reads curves by the runs still running."""
        self._curves = OrderedMap[CurveKey, Optional[ClassCurve]]()
        self._reads = OrderedMap[_ReadKey, Optional[JobCurve]]()
        self._ended0 = False

    def clear(mut self):
        """Forgets every curve."""
        self._curves = OrderedMap[CurveKey, Optional[ClassCurve]]()
        self._reads = OrderedMap[_ReadKey, Optional[JobCurve]]()

    def ended0(mut self, on: Bool):
        """Reads the curves from now on as placement once read them when `on`,
        with a run that ended counting 0 (`ClassCurve.at_ended0`), and by the
        runs still running at each point otherwise (`ClassCurve.at`): the
        recorder measures the first against the second, and nothing is placed
        by the first. The curves read so far are kept."""
        self._ended0 = on

    def is_ended0(self) -> Bool:
        """Whether the curves are read as `ended0(True)` set."""
        return self._ended0

    def holds(self, key: Key, resource: Resource) -> Bool:
        """Whether the curve of `resource` of the class `key` was read, found
        or not."""
        return self._curves.contains(CurveKey(key.copy(), resource))

    def put(mut self, key: Key, resource: Resource, var curve: Optional[ClassCurve]):
        """Keeps what was read for the class `key` and `resource`: its curve,
        or none when it has none."""
        # A curve put may replace one a reading was made from.
        self._reads = OrderedMap[_ReadKey, Optional[JobCurve]]()
        self._curves.insert(CurveKey(key.copy(), resource), curve^)

    def has_curve(self, key: Key, resource: Resource) -> Bool:
        """Whether a curve of `resource` was read for the class `key` and the
        class has it."""
        var at = self._curves.index_of(CurveKey(key.copy(), resource))
        return at >= 0 and Bool(self._curves.value_ref(at))

    def read_at(mut self, key: Key, resource: Resource, age_ms: UInt64, ended0: Bool) -> Optional[JobCurve]:
        """The curve of a job `age_ms` old that the class `key`'s curve of
        `resource` gives (`ClassCurve.at_ended0` when `ended0`, `ClassCurve.at`
        otherwise); none when no curve was read for the class or it holds none
        that long. The cached curve is read where it is, not copied, and each reading is kept, so a class's jobs of one age share it."""
        var curve = CurveKey(key.copy(), resource)
        var read = _ReadKey(curve.copy(), age_ms, ended0)
        var seen = self._reads.index_of(read)
        if seen >= 0:
            return self._reads.value_ref(seen).copy()
        var at = self._curves.index_of(curve)
        if at < 0:
            return Optional[JobCurve]()
        ref found = self._curves.value_ref(at)
        var out = Optional[JobCurve]()
        if found:
            if ended0:
                out = found.value().at_ended0(age_ms)
            else:
                out = found.value().at(age_ms)
        self._reads.insert(read^, out.copy())
        return out^


def followed_by(near: JobCurve, far: JobCurve, age_ms: UInt64) -> JobCurve:
    """What a job `age_ms` old is read by when the curve `near` ends before
    `far` does, both read at its age: `near` to its end and `far` from there on;
    `near` alone when `far` ends no later. The points are of the longer of the
    two periods, counted from the job's start, each the largest figure of what
    it covers, as a run is brought to its class's period: the point `near` ends
    in may hold `far`'s figure for the whole of it."""
    var near_ends = near.end_ms()
    var ends = far.end_ms()
    if ends <= near_ends:
        return near.copy()
    var period = near.period_ms()
    if far.period_ms() > period:
        period = far.period_ms()
    var into_ms = age_ms % period
    var points = (ends + into_ms + period - 1) // period
    var values = List[UInt64](length=Int(points), fill=0)
    var steps = near.steps()
    for step in far.steps():
        if step.to_ms > near_ends:
            var from_ms = step.from_ms
            if near_ends > from_ms:
                from_ms = near_ends
            steps.append(Step(from_ms, step.to_ms, step.value))
    for step in steps:
        var first = (step.from_ms + into_ms) // period
        var last = (step.to_ms - 1 + into_ms) // period
        for point in range(Int(first), Int(last) + 1):
            if step.value > values[point]:
                values[point] = step.value
    return JobCurve(period, into_ms, values^)


def source_of(keys: MeanKeys, key: Key) -> TermSource:
    """Which of a job's classes, whose keys are `keys`, `key` is: its own, its
    target class (its target kind class counted as its target's: both are its
    target's runs) or (any other) its kind."""
    if key == keys.own:
        return TermSource.Class
    if keys.target and keys.target.value() == key:
        return TermSource.Target
    if keys.target_kind and keys.target_kind.value() == key:
        return TermSource.Target
    return TermSource.Kind


def prediction_slots(curve: JobCurve) -> Optional[Slots]:
    """What a stored prediction keeps of `curve`, a job's term from its start:
    its largest figure in each of the first 64 windows of 2 s and in the rest
    of its life (`Slots`, so a release that reads the 65 slots of a curve reads
    this). None for a term of fewer or more slots than a prediction holds, which
    no figure of this module makes."""
    var terms = List[JobTerm]()
    terms.append(JobTerm(curve.copy()))
    var sum = HostSum(terms^, 0, 0)
    return Slots.new(sum.peaks(PREDICTION_SLOT_MS, PREDICTION_SLOTS))
