# =============================================================================
# run_curves.mojo: the series of a class's kept runs, one resource at a time
# (`RunCurves`): what the agent sent for each run, kept beside the class's
# `Profile` so that a class's curve is read from the runs' own points and
# never from a re-bucketing of them.
#
# The port of `crates/js-sizing/src/run_curves.rs`.
#
# The agent records a run as at most `MAX_POINTS` points of `granularity_secs`
# seconds each, a power of two from one second: when the run outlasts its
# points, neighbouring points are combined in pairs and the granularity
# doubles. CPU points combine by their mean (the agent keeps sums, so a pair's
# mean is weighted by the time each point covers, and the last point of a run
# covers only the part of it the run lived) and memory points by their
# maximum; a lone last point stays as it is. A run is brought to a longer
# granularity by pairing too, repeated, and never by interpolation
# (`fold_points`): a class's period (`ClassCurve`) takes the larger point of
# each pair for CPU as for memory, so a burst the agent recorded in a point
# finer than the period is not averaged away.
#
# What the port does differently from Rust:
#
#   - `RunCurves.completed` is the free function `completed` of `curve_runs`,
#     which holds the conversion of a profile's kept runs it builds on: that
#     module reads `RunCurves`, so `RunCurves` cannot import it.
#   - `RunCurves.runs` and the pieces of `RunPoints` are public fields, and
#     `RunCurves.take` and `RunPoints.read` are public, because Mojo has no
#     crate-private visibility. A run's end time and its series are an
#     `EndedRun`, where Rust has a tuple; `RunCurves.take` answers a copy of
#     the series, not a borrow.
#   - `period_of` reads a list of `EndedRun`s, where Rust reads an iterator of
#     series. The value of a point to `fold_points` is a list, where Rust
#     passes a closure.
#   - `RunCurves.heap_bytes` counts what the series hold (a run's entry is 48
#     bytes in Rust, a point 4) and not the capacity of the lists, which Mojo
#     does not promise; the figure is the one Rust gives once the buffers have
#     grown to what the series keep.
# =============================================================================

from ._arith import div_ceil, max64, sat_add, sat_mul, sat_sub
from .profile import ratio
from .profile_base import Combine, MAX_RUNS, RunSeries
from .record import RecordReader, RecordWriter

# The most points a run's series holds.
comptime MAX_POINTS: Int = 128
# The longest a point of a run's series covers, in seconds: a class's period is
# a `UInt16`.
comptime MAX_GRANULARITY_SECS: UInt32 = 1 << 15
# The largest value of a CPU point (sixteenths of a core): the wire holds 16
# bits.
comptime MAX_CPU_POINT: UInt32 = 65535

# The bytes of a kept run's entry in Rust (its end time and its series), and of
# a point.
comptime _ENTRY_BYTES: Int = 48
comptime _POINT_BYTES: Int = 4


@fieldwise_init
struct Pt(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """A point of a run at some granularity: its value is `num / den`. A point
    folded by the mean (the agent's pairing, which the conversion of a run with
    no series repeats) holds the sum of its sixteenths over the milliseconds
    each covers and those milliseconds; a point folded to its largest (memory,
    and every run at a class's period) holds that point over 1."""

    var num: UInt128
    """The numerator."""
    var den: UInt128
    """The denominator."""

    def rounded(self) -> UInt32:
        """The point's value rounded half up, saturating."""
        var found = ratio(self.num, self.den)
        if found:
            return found.value()
        return 0

    def __eq__(self, other: Self) -> Bool:
        return self.num == other.num and self.den == other.den

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def fold_points(
    points: Int,
    granularity_secs: UInt32,
    run_ms: UInt64,
    fold: Int,
    combine: Combine,
    values: List[UInt32],
) -> List[Pt]:
    """`points` points of `granularity_secs` seconds (`values[i]` the value of
    point `i`), the last of them covering up to `run_ms` of the run, folded
    `fold` at a time into one point each (the last group may hold fewer): CPU
    by its total over the time covered, memory by its maximum. A run's point
    past its end does not exist; a group covers only the milliseconds of the
    run it holds."""
    var width = UInt64(granularity_secs) * 1000
    var out = List[Pt]()
    var groups = (points + fold - 1) // fold
    for group in range(groups):
        var first = group * fold
        var last = (group + 1) * fold
        if last > points:
            last = points
        if combine == Combine.Mean:
            var num = UInt128(0)
            var den = UInt128(0)
            for i in range(first, last):
                var ms = width
                if i + 1 == points:
                    ms = run_ms - width * UInt64(points - 1)
                var value = values[i]
                if value > MAX_CPU_POINT:
                    value = MAX_CPU_POINT
                num += UInt128(value) * UInt128(ms)
                den += UInt128(ms)
            out.append(Pt(num, den))
        else:
            var most = UInt128(0)
            for i in range(first, last):
                var value = UInt128(values[i])
                if value > most:
                    most = value
            out.append(Pt(most, 1))
    return out^


def _next_power_of_two(value: UInt64) -> UInt64:
    """The smallest power of two that is at least `value` (1 for 0)."""
    var power = UInt64(1)
    while power < value:
        power <<= 1
    return power


struct RunPoints(Copyable, Equatable, Movable):
    """One run's series: points in the resource's unit, `granularity_secs`
    seconds a point, the run lasting `run_ms` (so the last point covers only
    the part of its span the run lived)."""

    var granularity_secs: UInt32
    """Seconds a point covers: a power of two, at most `MAX_GRANULARITY_SECS`."""
    var run_ms: UInt64
    """The run's length in milliseconds: within the last point's span, and past
    the one before."""
    var points: List[UInt32]
    """The points, oldest first; at most `MAX_POINTS`, at least one."""

    def __init__(out self, granularity_secs: UInt32, run_ms: UInt64, var points: List[UInt32]):
        """A series of these points."""
        self.granularity_secs = granularity_secs
        self.run_ms = run_ms
        self.points = points^

    @staticmethod
    def of(run: RunSeries) -> Optional[Self]:
        """The series as the agent sent it, kept whole; None for one a class
        cannot keep: no point, more than `MAX_POINTS`, a granularity that is
        not a power of two (0 reads as 1) or is past `MAX_GRANULARITY_SECS`.
        The run's length is its wall time rounded up to a millisecond, within
        its last point's span: a CPU point is weighed by the milliseconds it
        covers, so a last point of a fraction of a millisecond weighs a whole
        one, and a memory series whose last sampled point ends before the run
        did (the agent samples at its own interval) gives a run as long as that
        point's span, so a job older than that is read as past the run."""
        if len(run.points) > MAX_POINTS:
            return None
        var granularity_secs = run.granularity_secs
        if granularity_secs < 1:
            granularity_secs = 1
        var points = UInt64(len(run.points))
        var width = UInt64(granularity_secs) * 1000
        var first_of_last = sat_add(sat_mul(width, sat_sub(points, 1)), 1)
        var longest = max64(sat_mul(width, points), 1)
        var run_ms = div_ceil(run.run_usec, 1000)
        if run_ms < first_of_last:
            run_ms = first_of_last
        elif run_ms > longest:
            run_ms = longest
        var whole = Self(granularity_secs, run_ms, run.points.copy())
        if whole.valid():
            return Optional[Self](whole^)
        return None

    def valid(self) -> Bool:
        """Whether this is a series a class keeps: `RunPoints.of`'s rules, and
        a length within the last point's span."""
        var points = UInt64(len(self.points))
        var granularity = UInt64(self.granularity_secs)
        var width = granularity * 1000
        return (
            points >= 1
            and points <= UInt64(MAX_POINTS)
            and granularity > 0
            and (granularity & (granularity - 1)) == 0
            and self.granularity_secs <= MAX_GRANULARITY_SECS
            and sat_mul(width, sat_sub(points, 1)) < self.run_ms
            and self.run_ms <= sat_mul(width, points)
        )

    def at_period(self, period_secs: UInt32) -> List[Pt]:
        """The series at a period of `period_secs` seconds, as a class's curve
        reads it: its points folded in pairs, each pair to its larger point
        whatever the resource, until each covers the period (a period under
        the series' granularity folds nothing). A CPU point the agent sent is
        the mean over its own span, so a burst it holds stays whole at the
        period. Points are taken as stored, with no cap: the agent's CPU
        points are 16 bits, and a job's term is capped at its host's cores."""
        var fold = Int(period_secs // self.granularity_secs)
        if fold < 1:
            fold = 1
        return fold_points(len(self.points), self.granularity_secs, self.run_ms, fold, Combine.Max, self.points)

    def write(self, mut out: RecordWriter):
        """Writes one run's series (after its end time)."""
        out.varint(UInt64(self.granularity_secs))
        out.varint(self.run_ms)
        out.list_len(len(self.points))
        for i in range(len(self.points)):
            out.varint(UInt64(self.points[i]))

    def __eq__(self, other: Self) -> Bool:
        if len(self.points) != len(other.points):
            return False
        for i in range(len(self.points)):
            if self.points[i] != other.points[i]:
                return False
        return self.granularity_secs == other.granularity_secs and self.run_ms == other.run_ms

    def __ne__(self, other: Self) -> Bool:
        return not self == other


struct EndedRun(Copyable, Equatable, Movable):
    """A kept run's end time and its series."""

    var ended_ms: UInt64
    """When the run ended, in milliseconds since the epoch."""
    var run: RunPoints
    """The run's series."""

    def __init__(out self, ended_ms: UInt64, var run: RunPoints):
        """A run of this end time and series."""
        self.ended_ms = ended_ms
        self.run = run^

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads one run: its end time and its series; None when the reader
        could not, or the series is not one a class keeps."""
        var ended_ms = input.varint()
        var granularity_secs = input.u32()
        var run_ms = input.varint()
        var count = input.list_len(MAX_POINTS)
        var points = List[UInt32]()
        for _ in range(count):
            points.append(input.u32())
        if not input.ok():
            return None
        var run = RunPoints(granularity_secs, run_ms, points^)
        if not run.valid():
            return None
        return Optional[Self](Self(ended_ms, run^))

    def __eq__(self, other: Self) -> Bool:
        return self.ended_ms == other.ended_ms and self.run == other.run

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def period_of(runs: List[EndedRun]) -> UInt16:
    """The smallest period, in seconds, at which `runs` fit `MAX_POINTS`
    points: the smallest power of two (at least 1) with `MAX_POINTS` periods
    covering the longest run (in whole seconds, rounded up), and never below the
    largest granularity among the runs. 1 for no run."""
    var longest = UInt64(1)
    var coarsest = UInt64(1)
    for i in range(len(runs)):
        longest = max64(longest, div_ceil(runs[i].run.run_ms, 1000))
        coarsest = max64(coarsest, UInt64(runs[i].run.granularity_secs))
    var period = max64(_next_power_of_two(div_ceil(longest, UInt64(MAX_POINTS))), coarsest)
    if period > 65535:
        return 65535
    return UInt16(period)


struct RunCurves(Copyable, Equatable, Movable):
    """The series of one resource's kept runs for a class: each run's end time
    and the series the agent sent for it, the oldest first, kept in step with
    the class's profile of that resource (learn a run here when, and only when,
    the profile learned it, with the same end time; the oldest run leaves at
    `MAX_RUNS` as the profile's does).

    The profile keeps the runs coarser, as 2 s slots and a tail; a run of the
    profile with no series here (a class a server kept before it kept series,
    or a run whose series a class cannot keep) is read from the profile's own
    record of it (`completed`)."""

    var runs: List[EndedRun]
    """Each kept run's end time and series, the oldest first."""

    def __init__(out self):
        """No run's series."""
        self.runs = List[EndedRun]()

    def learn(mut self, run: RunSeries, ended_ms: UInt64) -> Bool:
        """Learns the series of `run`, which the class's profile of this
        resource has just learned as ended at `ended_ms`; returns whether it
        was kept. A series a class cannot keep (no point, more than
        `MAX_POINTS`, a granularity that is not a power of two or is past
        `MAX_GRANULARITY_SECS`) is not, and the profile's record of the run
        stands in for it."""
        var points = RunPoints.of(run)
        if not points:
            return False
        if len(self.runs) == MAX_RUNS:
            _ = self.runs.pop(0)
        self.runs.append(EndedRun(ended_ms, points.take()))
        return True

    def len(self) -> Int:
        """Runs whose series are kept."""
        return len(self.runs)

    def is_empty(self) -> Bool:
        """Whether no run's series is kept."""
        return len(self.runs) == 0

    def period_secs(self) -> UInt16:
        """The period, in seconds, these series alone give: the smallest power
        of two with 128 periods covering the longest of them (rounded up to a
        second) and no less than the coarsest granularity among them; 1 with no
        run. This is the period `StoredRunCurves` stores and checks. A class's
        own is `ClassCurve.period_secs`, which also counts the runs of the
        profile that have no series here, converted, and so can be longer."""
        return period_of(self.runs)

    def heap_bytes(self) -> Int:
        """The bytes the series hold outside themselves: each run's entry and
        its points. At most `MAX_RUNS` runs of `MAX_POINTS` points each."""
        var points = 0
        for i in range(len(self.runs)):
            points += len(self.runs[i].run.points) * _POINT_BYTES
        return len(self.runs) * _ENTRY_BYTES + points

    def take(self, ended_ms: UInt64, mut used: List[Bool]) -> Optional[RunPoints]:
        """The series ended at `ended_ms` that `used` does not mark taken,
        marking it taken."""
        var most = len(self.runs)
        if len(used) < most:
            most = len(used)
        for at in range(most):
            if self.runs[at].ended_ms == ended_ms and not used[at]:
                used[at] = True
                return Optional[RunPoints](RunPoints(
                    self.runs[at].run.granularity_secs,
                    self.runs[at].run.run_ms,
                    self.runs[at].run.points.copy(),
                ))
        return None

    def write(self, mut out: RecordWriter):
        """Writes the stored form (`StoredRunCurves`) of one resource: its
        period, then each run's end time and series, the oldest first."""
        out.varint(UInt64(self.period_secs()))
        out.list_len(len(self.runs))
        for i in range(len(self.runs)):
            out.varint(self.runs[i].ended_ms)
            self.runs[i].run.write(out)

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads the series `RunCurves.write` wrote: at most `MAX_RUNS` runs,
        each a series a class keeps, and the period the runs give; None when
        the reader could not."""
        var period = input.varint()
        var count = input.list_len(MAX_RUNS)
        var out = Self()
        for _ in range(count):
            var run = EndedRun.read(input)
            if not run:
                return None
            out.runs.append(run.take())
        if not input.ok():
            return None
        if UInt64(out.period_secs()) != period:
            return None
        return Optional[Self](out^)

    def __eq__(self, other: Self) -> Bool:
        if len(self.runs) != len(other.runs):
            return False
        for i in range(len(self.runs)):
            if self.runs[i] != other.runs[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other
